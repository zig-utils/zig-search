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

    /// One row of the edit-distance table for the characters read so far, the row before it
    /// (a swap looks two rows back), and a character that is still arriving byte by byte.
    pub const State = struct {
        row: [max_word_len + 1]u8,
        before: [max_word_len + 1]u8,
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
        var state = State{
            .row = undefined,
            .before = @splat(self.max + 1),
            .last = 0,
            .partial = 0,
            .need = 0,
            .read = 0,
            .penalty = 0,
            .best = @min(self.len, self.max + 1),
            .dead = false,
        };
        for (state.row[0 .. self.len + 1], 0..) |*cell, i| cell.* = @intCast(@min(i, self.max + 1));
        return state;
    }

    pub fn accept(self: *const Automaton, state: State, byte: u8) State {
        if (state.dead) return state;
        if (state.need == 0 and byte < 0x80) {
            // Once prefix mode has already reached distance 0, every continuation matches at 0.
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

    /// With max == 1, a wrong first ASCII character incurs both penalty=1 and edit>=1 (total >= 2),
    /// so at read == 0 only the exact first byte can lead to a match.
    pub fn requiredByte(self: *const Automaton, state: State) ?u8 {
        if (state.read == 0 and state.need == 0 and !state.dead and self.max == 1 and self.len > 0 and self.word[0] < 0x80) {
            return @intCast(self.word[0]);
        }
        return null;
    }

    fn step(self: *const Automaton, state: *const State, cp: u21) State {
        const limit = self.max + 1;
        var next: State = undefined;
        next.last = cp;
        next.partial = 0;
        next.need = 0;
        next.read = state.read +| 1;
        next.penalty = if (state.read == 0 and self.len > 0 and self.word[0] != cp) 1 else state.penalty;
        if (next.penalty > self.max) {
            next.dead = true;
            next.best = limit;
            return next;
        }
        const budget = self.max - next.penalty;
        const len: usize = self.len;
        const read: usize = next.read;

        // Only copy the active window of `row` into `before` (cells outside stay over `limit`).
        const prev_first = if (state.read > self.max) @as(usize, state.read) - self.max else 0;
        const prev_last = @min(len, @as(usize, state.read) + self.max);
        next.before = @splat(limit);
        next.row = @splat(limit);
        if (prev_first <= prev_last) {
            @memcpy(next.before[prev_first .. prev_last + 1], state.row[prev_first .. prev_last + 1]);
        }

        next.row[0] = @min(state.row[0] + 1, limit);
        const first = if (read > self.max) read - self.max else 1;
        const last = @min(len, read + self.max);
        var alive = (first == 1 and (next.row[0] <= budget or next.before[0] < budget));
        var i: usize = first;
        while (i <= last) : (i += 1) {
            const replace = state.row[i - 1] + @intFromBool(self.word[i - 1] != cp);
            var cell = @min(replace, @min(state.row[i], next.row[i - 1]) + 1);
            if (i > 1 and state.last != 0 and self.word[i - 1] == state.last and self.word[i - 2] == cp) {
                cell = @min(cell, state.before[i - 2] + 1);
            }
            const clamped = @min(cell, limit);
            next.row[i] = clamped;
            if (clamped <= budget or next.before[i] < budget) alive = true;
        }
        // Check one cell before `first` in `before` for a pending swap reach.
        if (!alive and first > 1 and first - 1 <= len and next.before[first - 1] < budget) alive = true;

        next.best = @min(state.best, next.row[len]);
        if (self.prefix and next.best <= budget) alive = true;
        next.dead = !alive;
        return next;
    }

    /// The distance of what was read so far, or more than `max` when it is too far.
    pub fn distance(self: *const Automaton, state: State) u8 {
        if (state.dead or state.need > 0) return self.max + 1;
        const plain = if (self.prefix) state.best else state.row[self.len];
        return @min(plain + state.penalty, self.max + 1);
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
