//! Typo tolerance: an automaton that accepts every term within a few typos of a word.
//!
//! Handed to `fst.Fst.search`, it walks the term dictionary and visits only the branches that
//! can still end within the allowed distance, so the cost follows the number of near matches
//! and not the size of the dictionary.
//!
//! A typo is one character inserted, removed or replaced, or two neighbours swapped. Distance
//! is counted in characters, not bytes, so a wrong accented or Cyrillic letter is one typo.
//!
//! A term that does not start with the word's first character is charged one typo more. People
//! rarely get the first letter wrong, and holding on to it keeps the walk to a small corner of
//! the dictionary: with one typo allowed, only the terms under that letter are visited.
//!
//! In prefix mode the word is taken as the start of a term: a term matches when some prefix of
//! it is within the allowed distance, and its distance is the smallest over its prefixes.
const std = @import("std");

/// Longest word, in characters, that typo matching handles.
pub const max_word_len = 32;

pub const Automaton = struct {
    word: [max_word_len]u21 = undefined,
    len: u8 = 0,
    /// Typos allowed.
    max: u8,
    prefix: bool,

    const band_half: i32 = 2;
    const band_len: usize = 5;

    /// Diagonal-banded edit-distance state (24 bytes vs 80 bytes):
    /// `row[k]` holds DP column `read + k - 2`, and `before[k]` holds row `read - 1`
    /// at column `(read - 1) + k - 2` (exact alignment for Damerau-Levenshtein swaps).
    pub const State = struct {
        row: [band_len]u8,
        before: [band_len]u8,
        last: u21,
        partial: u21,
        need: u2,
        /// Characters read so far.
        read: u8,
        /// 1 when the first character read was not the word's first.
        penalty: u8,
        /// Prefix mode: the smallest distance of the whole word to any prefix read so far.
        best: u8,
        dead: bool,
    };

    /// Returns null when the word is too long or is not valid UTF-8.
    pub fn init(word: []const u8, max: u8, prefix: bool) ?Automaton {
        std.debug.assert(max <= 2);
        var self = Automaton{ .max = max, .prefix = prefix };
        const view = std.unicode.Utf8View.init(word) catch return null;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            if (self.len == max_word_len) return null;
            self.word[self.len] = cp;
            self.len += 1;
        }
        return self;
    }

    pub fn start(self: *const Automaton) State {
        const limit = self.max + 1;
        var row: [band_len]u8 = @splat(limit);
        // At read = 0, slot k represents col = k - 2 (cols 0, 1, 2 -> slots 2, 3, 4).
        row[2] = 0;
        if (self.len >= 1) row[3] = @min(@as(u8, 1), limit);
        if (self.len >= 2) row[4] = @min(@as(u8, 2), limit);
        return .{
            .row = row,
            .before = @splat(limit),
            .last = 0,
            .partial = 0,
            .need = 0,
            .read = 0,
            .penalty = 0,
            .best = @min(self.len, limit),
            .dead = false,
        };
    }

    /// True in prefix mode once every continuation in the FST subtree is guaranteed to match
    /// with distance 0 (so `stream.currentState()` remains exact for all fuzzy distances >= 1).
    pub inline fn matchesAll(self: *const Automaton, state: State) bool {
        return self.prefix and !state.dead and state.need == 0 and (state.read > 0 or self.len == 0) and state.best == 0 and state.penalty == 0;
    }

    pub fn accept(self: *const Automaton, state: State, byte: u8) State {
        if (state.dead) return state;
        if (state.need == 0 and byte < 0x80) {
            if (self.prefix and state.best == 0 and state.penalty == 0) return state;
            return self.step(&state, byte);
        }
        var next = state;
        if (state.need > 0) {
            if (byte & 0xC0 != 0x80) {
                next.dead = true;
                return next;
            }
            next.partial = (state.partial << 6) | (byte & 0x3F);
            next.need = state.need - 1;
            if (next.need > 0) return next;
            return self.step(&next, next.partial);
        }
        if (byte & 0xE0 == 0xC0) {
            next.partial = byte & 0x1F;
            next.need = 1;
        } else if (byte & 0xF0 == 0xE0) {
            next.partial = byte & 0x0F;
            next.need = 2;
        } else if (byte & 0xF8 == 0xF0) {
            next.partial = byte & 0x07;
            next.need = 3;
        } else {
            next.dead = true;
        }
        return next;
    }

    /// The bytes that can come next: any, or only these, in ascending order.
    pub const Allowed = struct {
        any: bool = false,
        len: u8 = 0,
        bytes: [4]u8 = undefined,

        /// Adds a character. False when the set cannot say it, so any byte has to be tried.
        fn add(self: *Allowed, cp: u21) bool {
            if (cp >= 0x80) return false;
            const byte: u8 = @intCast(cp);
            var at: usize = 0;
            while (at < self.len and self.bytes[at] < byte) at += 1;
            if (at < self.len and self.bytes[at] == byte) return true;
            if (self.len == self.bytes.len) return false;
            var end: usize = self.len;
            while (end > at) : (end -= 1) self.bytes[end] = self.bytes[end - 1];
            self.bytes[at] = byte;
            self.len += 1;
            return true;
        }
    };

    /// The bytes that can keep `state` alive once every allowed edit is spent: the letters of
    /// the word that come next in the alignments still within reach. `fst.Stream` then looks
    /// for those instead of trying every transition of a node.
    pub fn allowedBytes(self: *const Automaton, state: State) Allowed {
        const any = Allowed{ .any = true };
        if (state.dead) return .{};
        if (state.need != 0) return any;
        var allowed = Allowed{};
        if (state.read == 0 and self.max == 1 and self.len > 0) {
            // A wrong first letter costs more than one edit.
            return if (allowed.add(self.word[0])) allowed else any;
        }
        const budget = self.max -| state.penalty;
        if (self.prefix and state.best <= budget) return any;
        if (state.read == 0 and self.max > 0) return any;
        const len_i: i32 = self.len;
        const read_i: i32 = state.read;
        inline for (0..band_len) |k| {
            const col: i32 = read_i + @as(i32, @intCast(k)) - band_half;
            if (col >= 0 and col <= len_i) {
                const v = state.row[k];
                if (v < budget) return any; // an edit is left, so any letter will do
                if (v == budget) {
                    if (col < len_i) {
                        if (!allowed.add(self.word[@intCast(col)])) return any;
                    } else if (self.prefix) return any;
                }
            }
            // Two letters swapped: the first has been read, and only the other completes it.
            const prev_col: i32 = read_i - 1 + @as(i32, @intCast(k)) - band_half;
            if (prev_col >= 0 and prev_col + 2 <= len_i and state.before[k] < budget and
                self.word[@intCast(prev_col + 1)] == state.last)
            {
                if (!allowed.add(self.word[@intCast(prev_col)])) return any;
            }
        }
        return allowed;
    }

    fn step(self: *const Automaton, state: *const State, cp: u21) State {
        const limit = self.max + 1;
        var next: State = undefined;
        next.last = cp;
        next.partial = 0;
        next.need = 0;
        if (state.read == 255) {
            next.read = 255;
            next.penalty = state.penalty;
            next.before = @splat(limit);
            next.row = @splat(limit);
            next.best = state.best;
            next.dead = !(self.prefix and state.best + state.penalty <= self.max);
            return next;
        }
        next.read = state.read + 1;
        next.penalty = if (state.read == 0 and self.len > 0 and self.word[0] != cp) 1 else state.penalty;
        if (next.penalty > self.max) {
            next.dead = true;
            next.best = limit;
            next.row = @splat(limit);
            next.before = @splat(limit);
            return next;
        }
        const budget = self.max - next.penalty;
        const len_i: i32 = self.len;
        const read_i: i32 = next.read;

        next.before = state.row;
        next.best = state.best;
        var alive = false;

        inline for (0..band_len) |k| {
            const col: i32 = read_i + @as(i32, @intCast(k)) - band_half;
            if (col < 0 or col > len_i) {
                next.row[k] = limit;
            } else if (col == 0) {
                const up: u8 = if (k + 1 < band_len) state.row[k + 1] else limit;
                const clamped = @min(up +| 1, limit);
                next.row[k] = clamped;
                if (col == len_i) next.best = @min(next.best, clamped);
                if (clamped <= budget) alive = true;
            } else {
                const idx: usize = @intCast(col);
                const replace = state.row[k] + @intFromBool(self.word[idx - 1] != cp);
                const ins = (if (k + 1 < band_len) state.row[k + 1] else limit) +| 1;
                const del = (if (k > 0) next.row[k - 1] else limit) +| 1;
                var cell = @min(replace, @min(ins, del));
                if (idx > 1 and state.last != 0 and self.word[idx - 1] == state.last and self.word[idx - 2] == cp) {
                    cell = @min(cell, state.before[k] +| 1);
                }
                const clamped = @min(cell, limit);
                next.row[k] = clamped;
                if (col == len_i) next.best = @min(next.best, clamped);
                if (clamped <= budget) alive = true;
            }
        }
        // Or two letters swapped, of which this was the first.
        if (!alive) {
            inline for (0..band_len) |k| {
                const prev_col: i32 = read_i - 1 + @as(i32, @intCast(k)) - band_half;
                if (prev_col >= 0 and prev_col + 2 <= len_i and next.before[k] < budget and self.word[@intCast(prev_col + 1)] == cp) {
                    alive = true;
                }
            }
        }
        if (self.prefix and next.best <= budget) alive = true;
        next.dead = !alive;
        return next;
    }

    /// The distance of what was read so far, or more than `max` when it is too far.
    pub fn distance(self: *const Automaton, state: State) u8 {
        const limit = self.max + 1;
        if (state.dead or state.need > 0) return limit;
        const plain: u8 = if (self.prefix) state.best else blk: {
            const diff: i32 = @as(i32, self.len) - @as(i32, state.read) + band_half;
            if (diff < 0 or diff >= band_len) break :blk limit;
            break :blk state.row[@intCast(diff)];
        };
        return @min(plain + state.penalty, limit);
    }

    pub fn isMatch(self: *const Automaton, state: State) bool {
        return self.distance(state) <= self.max;
    }

    pub fn canMatch(_: *const Automaton, state: State) bool {
        return !state.dead;
    }

    /// The distance of a whole term.
    pub fn distanceOf(self: *const Automaton, term: []const u8) u8 {
        var state = self.start();
        for (term) |byte| state = self.accept(state, byte);
        return self.distance(state);
    }
};

fn expectDistance(expected: u8, word: []const u8, term: []const u8, prefix: bool) !void {
    const automaton = Automaton.init(word, 2, prefix).?;
    try std.testing.expectEqual(expected, automaton.distanceOf(term));
}

test "distance counts inserted, removed, replaced and swapped characters" {
    try expectDistance(0, "street", "street", false);
    try expectDistance(1, "street", "stret", false);
    try expectDistance(1, "street", "streeet", false);
    try expectDistance(1, "street", "strewt", false);
    try expectDistance(1, "street", "steret", false); // swap
    try expectDistance(2, "street", "sterte", false); // two swaps
    try expectDistance(2, "street", "stre", false);
    try expectDistance(3, "street", "str", false); // too far: reported as max + 1
    try expectDistance(3, "street", "avenue", false);
    try expectDistance(2, "", "ab", false);
    // The wrong first letter costs one more.
    try expectDistance(2, "street", "ztreet", false);
    try expectDistance(2, "street", "treet", false);
    try expectDistance(3, "street", "ztreat", false);
    try expectDistance(0, "", "", false);
}

test "characters are counted, not bytes" {
    try expectDistance(2, "straße", "strasse", false); // ß replaced by s, and an s inserted
    try expectDistance(1, "straße", "strase", false);
    try expectDistance(1, "мир", "мор", false);
    try expectDistance(1, "мир", "мри", false);
    try expectDistance(1, "tōkyō", "tokyō", false);
}

test "prefix mode takes the best prefix of the term" {
    try expectDistance(0, "main", "mainzer", true);
    try expectDistance(1, "main", "maynard", true);
    try expectDistance(2, "main", "amin", true); // a swap, and the wrong first letter
    try expectDistance(2, "main", "ma", true);
    try expectDistance(0, "", "anything", true);
    try expectDistance(3, "main", "street", true);
}

test "words that are too long or not text are refused" {
    try std.testing.expect(Automaton.init("abcdefghijklmnopqrstuvwxyzabcdef", 1, false) != null);
    try std.testing.expect(Automaton.init("abcdefghijklmnopqrstuvwxyzabcdefg", 1, false) == null);
    try std.testing.expect(Automaton.init("\xff", 1, false) == null);
}

test "searching a dictionary finds exactly the terms within reach" {
    const fst = @import("fst.zig");
    const allocator = std.testing.allocator;
    const terms = [_][]const u8{ "main", "maine", "mainz", "man", "mann", "marin", "min", "rain", "street", "train", "мир", "мор" };
    var builder = try fst.Builder.init(allocator, .{});
    defer builder.deinit();
    for (terms, 0..) |term, i| try builder.insert(term, i);
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    const dictionary = try fst.Fst.init(bytes);

    for ([_][]const u8{ "main", "mian", "tran", "мир", "x", "" }) |word| {
        for ([_]u8{ 0, 1, 2 }) |max| {
            for ([_]bool{ false, true }) |prefix| {
                const automaton = Automaton.init(word, max, prefix).?;
                var found: usize = 0;
                var stream = dictionary.search(&automaton);
                while (stream.next()) |entry| {
                    try std.testing.expect(automaton.distanceOf(entry.key) <= max);
                    try std.testing.expectEqualStrings(terms[@intCast(entry.value)], entry.key);
                    found += 1;
                }
                var expected: usize = 0;
                for (terms) |term| {
                    if (automaton.distanceOf(term) <= max) expected += 1;
                }
                try std.testing.expectEqual(expected, found);
            }
        }
    }
}

test "a dictionary search and measuring every term agree, on words that are all alike" {
    const fst = @import("fst.zig");
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(5);
    const random = prng.random();
    // Every word of up to six letters from three, one of them two bytes long.
    const letters = [_][]const u8{ "a", "b", "\u{E6}" };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var words: std.ArrayList([]const u8) = .empty;
    try words.append(arena, "");
    var from: usize = 0;
    for (0..6) |_| {
        const until = words.items.len;
        while (from < until) : (from += 1) {
            for (letters) |letter| try words.append(arena, try std.mem.concat(arena, u8, &.{ words.items[from], letter }));
        }
    }
    std.mem.sort([]const u8, words.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    var builder = try fst.Builder.init(allocator, .{});
    defer builder.deinit();
    for (words.items, 0..) |word, i| try builder.insert(word, i);
    const bytes = try builder.finish();
    defer allocator.free(bytes);
    const dictionary = try fst.Fst.init(bytes);

    for (0..400) |_| {
        const word = words.items[random.uintLessThan(usize, words.items.len)];
        for (0..3) |max| for ([_]bool{ false, true }) |prefix| {
            const automaton = Automaton.init(word, @intCast(max), prefix) orelse continue;
            var stream = dictionary.search(&automaton);
            for (words.items, 0..) |term, i| {
                const typos = automaton.distanceOf(term);
                if (typos > max) continue;
                const entry = stream.next() orelse return error.TestExpectedMore;
                try std.testing.expectEqualStrings(term, entry.key);
                try std.testing.expectEqual(@as(u64, i), entry.value);
                try std.testing.expectEqual(typos, automaton.distance(stream.currentState()));
            }
            try std.testing.expect(stream.next() == null);
        };
    }
}
