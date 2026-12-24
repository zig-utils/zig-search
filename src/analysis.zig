//! Text analysis: turns a field's text into the tokens that are indexed and searched.
//!
//! The same code runs at index time and at query time, so a document and a query always agree on
//! what a word is. A token is lower-cased and stripped of accents ("Straße" becomes "strasse",
//! "Élysée" becomes "elysee"), and input that is not valid UTF-8 never fails: the bad bytes split
//! tokens like any other separator.
//!
//! Nothing here allocates. The tokenizer writes each token into a buffer the caller owns.
const std = @import("std");
const stemmer = @import("stemmer.zig");

pub const StemLanguage = stemmer.Language;

/// Longest token kept, in bytes after folding. The rest of a longer word is read and dropped.
pub const max_token_len = 128;

pub const Split = enum(u1) {
    /// Every character that is not a letter or a digit ends a token: "o'brien" is "o", "brien".
    punctuation,
    /// Only whitespace (and `Config.separators`) ends a token; other punctuation is removed from
    /// inside it: "o'brien" is "obrien". This is how Typesense reads text.
    whitespace,
};

pub const Config = struct {
    split: Split = .punctuation,
    /// ASCII characters that end a token in `.whitespace` mode, besides whitespace itself.
    separators: []const u8 = "",
    /// ASCII characters kept as part of a token in either mode, such as "+#" for "c++" and "c#".
    index_symbols: []const u8 = "",
    /// Optional in-place morphological stemmer language (`.none` disables stemming).
    stem: StemLanguage = .none,
    /// When true, runs of 2+ consecutive CJK ideographs emit overlapping 2-character bigrams
    /// (e.g. "東京都" -> "東京", "京都") while isolated ideographs still emit as unigrams.
    cjk_bigrams: bool = false,
    /// Which characters are words, and which are read alike. An index keeps those it was made
    /// with: words in it are found only when a query is read the same way.
    rules: Rules = .second,

    /// The settings that are not text, as a segment and a manifest keep them.
    pub fn flags(self: Config) u8 {
        const split: u8 = @as(u8, @backingInt(self.split)) + 2 * @as(u8, @backingInt(self.rules));
        return split | @as(u8, @backingInt(self.stem)) << 2 | @as(u8, @intFromBool(self.cjk_bigrams)) << 7;
    }

    /// Null when no version that this one knows of has written `byte`.
    pub fn fromFlags(byte: u8, separators: []const u8, index_symbols: []const u8) ?Config {
        return .{
            .split = @fromBackingInt(@as(u1, @truncate(byte))),
            .rules = @fromBackingInt(@as(u1, @truncate(byte >> 1))),
            .stem = std.enums.fromInt(StemLanguage, (byte >> 2) & 0x1F) orelse return null,
            .cjk_bigrams = byte & 0x80 != 0,
            .separators = separators,
            .index_symbols = index_symbols,
        };
    }

    /// Whether both read a text the same way.
    pub fn same(a: Config, b: Config) bool {
        return a.flags() == b.flags() and std.mem.eql(u8, a.separators, b.separators) and
            std.mem.eql(u8, a.index_symbols, b.index_symbols);
    }
};

comptime {
    // A new language needs more room than `Config.flags` has.
    for (std.enums.values(StemLanguage)) |language| std.debug.assert(@backingInt(language) < 32);
}

pub const Rules = enum(u1) {
    first,
    /// Besides what the first do: Thai, Lao, Khmer and Burmese, which put no space between
    /// words, are read by the syllable, as Chinese is by the character. An emoji is a word. A
    /// letter and its marks are the same written as one character or as several. Arabic letters
    /// that are often written for one another are one, Greek loses its older accents too, and
    /// digits of other scripts are digits.
    second,
};

pub const Token = struct {
    /// The folded text: a slice of the buffer passed to `Tokenizer.next`.
    text: []const u8,
    /// The token's place in the field, counting from 0.
    position: u32,
    /// Where the token starts and ends in the input, in bytes, for highlighting.
    start: u32,
    end: u32,
};

/// 256-entry LUT for default `.punctuation` ASCII fast path:
/// 0 = ASCII separator, 1 = non-ASCII sentinel (>= 0x80), >= '0' = folded ASCII byte.
const punct_lut256: [256]u8 = blk: {
    var t: [256]u8 = @splat(1); // non-ASCII sentinel for 128..255
    for (0..128) |c| {
        if (c >= '0' and c <= '9') t[c] = @intCast(c) else if (c >= 'a' and c <= 'z') t[c] = @intCast(c) else if (c >= 'A' and c <= 'Z') t[c] = @intCast(c + 32) else t[c] = 0; // separator
    }
    break :blk t;
};

const ascii_punct_lut: [128]u8 = punct_lut256[0..128].*;

const ascii_ws_lut: [128]u8 = blk: {
    var t: [128]u8 = @splat(1); // ignored punctuation
    for (0..128) |c| {
        if (c >= '0' and c <= '9') t[c] = @intCast(c) else if (c >= 'a' and c <= 'z') t[c] = @intCast(c) else if (c >= 'A' and c <= 'Z') t[c] = @intCast(c + 32) else if (c < 0x20 or c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0B or c == 0x0C) t[c] = 0; // separator
    }
    break :blk t;
};

/// What a letter of U+0080..U+017F (two bytes of UTF-8, the first 0xC2..0xC5) becomes, so that
/// accented Latin text need not leave the fast path.
const Latin2 = struct {
    separator: bool = false,
    /// Bytes of the folded letter, or 0 to leave it to the general loop.
    len: u8 = 0,
    bytes: [2]u8 = .{ 0, 0 },

    /// The entry for the two bytes at `at`, or null when they are not such a letter.
    inline fn of(input: []const u8, at: usize) ?*const Latin2 {
        if (input[at] < 0xC2 or input[at] > 0xC5) return null;
        if (at + 1 >= input.len or input[at + 1] & 0xC0 != 0x80) return null;
        const entry = &latin2_lut[input[at] - 0xC2][input[at + 1] & 0x3F];
        return if (entry.len == 0) null else entry;
    }
};

const latin2_lut: [4][64]Latin2 = .{ latin2Row(0xC2), latin2Row(0xC3), latin2Row(0xC4), latin2Row(0xC5) };

/// The entries of one first byte, made with the same rules as the general loop.
fn latin2Row(comptime first: u21) [64]Latin2 {
    @setEvalBranchQuota(100_000);
    var row: [64]Latin2 = @splat(.{});
    for (&row, 0..) |*entry, i| {
        const cp = canonical((first & 0x1F) << 6 | i);
        if (cp == soft_hyphen) continue;
        const folded = fold(cp);
        var bytes: [8]u8 = @splat(0);
        var len: usize = 0;
        for (folded.slice()) |c| len += encode(c, bytes[len..]);
        if (len > 2) continue;
        entry.* = .{ .separator = isLatinSeparator(cp), .len = len, .bytes = bytes[0..2].* };
    }
    return row;
}

pub const Tokenizer = struct {
    input: []const u8,
    config: Config,
    offset: usize = 0,
    position: u32 = 0,

    pub fn init(input: []const u8, config: Config) Tokenizer {
        return .{ .input = input, .config = config };
    }

    /// The next token, or null at the end of the input.
    pub fn next(self: *Tokenizer, buf: *[max_token_len]u8) ?Token {
        var len: usize = 0;
        var started = false;
        var full = false;
        var start: usize = 0;
        var end: usize = 0;

        // Ultra-tight single-branch 256-LUT path for default `.punctuation` ASCII bytes.
        if (self.config.separators.len == 0 and self.config.index_symbols.len == 0) {
            const inp = self.input;
            var off = self.offset;
            if (self.config.split == .punctuation) {
                while (off < inp.len) {
                    const m0 = punct_lut256[inp[off]];
                    if (m0 == 0) {
                        off += 1;
                        continue;
                    }
                    if (m0 == 1) {
                        const letter = Latin2.of(inp, off) orelse break; // other non-ASCII
                        if (letter.separator) {
                            off += 2;
                            continue;
                        }
                        started = true;
                        start = off;
                        buf[0..2].* = letter.bytes;
                        len = letter.len;
                        off += 2;
                    } else {
                        started = true;
                        start = off;
                        buf[0] = m0;
                        len = 1;
                        off += 1;
                    }
                    while (off < inp.len) {
                        const m = punct_lut256[inp[off]];
                        if (m <= 1) {
                            if (m == 0) {
                                end = off;
                                self.offset = off + 1;
                                const out_len = if (self.config.stem != .none) stemmer.stemInPlace(self.config.stem, buf, len) else len;
                                const tok = Token{
                                    .text = buf[0..out_len],
                                    .position = self.position,
                                    .start = @intCast(start),
                                    .end = @intCast(end),
                                };
                                self.position += 1;
                                return tok;
                            }
                            if (Latin2.of(inp, off)) |letter| {
                                if (letter.separator) {
                                    end = off;
                                    self.offset = off + 2;
                                    const out_len = if (self.config.stem != .none) stemmer.stemInPlace(self.config.stem, buf, len) else len;
                                    const tok = Token{
                                        .text = buf[0..out_len],
                                        .position = self.position,
                                        .start = @intCast(start),
                                        .end = @intCast(end),
                                    };
                                    self.position += 1;
                                    return tok;
                                }
                                if (!full and len + letter.len <= buf.len) {
                                    @memcpy(buf[len..][0..letter.len], letter.bytes[0..letter.len]);
                                    len += letter.len;
                                } else {
                                    full = true;
                                }
                                off += 2;
                                continue;
                            }
                            // Hit other non-ASCII mid-token: fall through to Unicode loop.
                            end = off;
                            self.offset = off;
                            break;
                        }
                        if (!full and len < buf.len) {
                            buf[len] = m;
                            len += 1;
                        } else {
                            full = true;
                        }
                        off += 1;
                    }
                    if (off == inp.len) {
                        self.offset = off;
                        const out_len = if (self.config.stem != .none) stemmer.stemInPlace(self.config.stem, buf, len) else len;
                        const tok = Token{
                            .text = buf[0..out_len],
                            .position = self.position,
                            .start = @intCast(start),
                            .end = @intCast(off),
                        };
                        self.position += 1;
                        return tok;
                    }
                    break;
                }
                self.offset = off;
            } else {
                const lut = &ascii_ws_lut;
                while (off < inp.len) {
                    const b = inp[off];
                    if (b >= 0x80) break;
                    const mapped = lut[b];
                    if (mapped <= 1) {
                        off += 1;
                        continue;
                    }
                    started = true;
                    start = off;
                    while (off < inp.len) {
                        const c = inp[off];
                        if (c >= 0x80) break;
                        const m = lut[c];
                        if (m == 0) {
                            off += 1;
                            self.offset = off;
                            const out_len = if (self.config.stem != .none) stemmer.stemInPlace(self.config.stem, buf, len) else len;
                            const tok = Token{
                                .text = buf[0..out_len],
                                .position = self.position,
                                .start = @intCast(start),
                                .end = @intCast(end),
                            };
                            self.position += 1;
                            return tok;
                        }
                        off += 1;
                        if (m >= 0x20) {
                            end = off;
                            if (!full and len < buf.len) {
                                buf[len] = m;
                                len += 1;
                            } else {
                                full = true;
                            }
                        }
                    }
                    self.offset = off;
                    if (off == inp.len) {
                        const out_len = if (self.config.stem != .none) stemmer.stemInPlace(self.config.stem, buf, len) else len;
                        const tok = Token{
                            .text = buf[0..out_len],
                            .position = self.position,
                            .start = @intCast(start),
                            .end = @intCast(end),
                        };
                        self.position += 1;
                        return tok;
                    }
                    break;
                }
                self.offset = off;
            }
        }

        const fast_ascii = self.config.separators.len == 0 and self.config.index_symbols.len == 0;
        const ascii_lut = if (self.config.split == .punctuation) &ascii_punct_lut else &ascii_ws_lut;
        while (self.offset < self.input.len) {
            const at = self.offset;
            const first_byte = self.input[at];
            if (fast_ascii and first_byte < 0x80) {
                const m = ascii_lut[first_byte];
                self.offset = at + 1;
                if (m == 0) {
                    if (started) break;
                } else if (m == 1) {
                    // Ignored punctuation does not extend trailing token highlight span.
                } else {
                    if (!started) {
                        started = true;
                        start = at;
                    }
                    end = self.offset;
                    if (!full and len < buf.len) {
                        buf[len] = m;
                        len += 1;
                    } else {
                        full = true;
                    }
                }
                continue;
            }
            const decoded = self.char(at);
            const cp = decoded.cp;
            switch (self.classify(cp)) {
                .separator => {
                    self.offset += decoded.len;
                    if (started) break;
                },
                .ignored => {
                    self.offset += decoded.len;
                },
                .ideograph, .emoji => |class| {
                    // Each ideograph ends the word before it.
                    if (started) break;
                    const first = self.unit(at, buf[0 .. buf.len / 2]);
                    started = true;
                    start = at;
                    len = first.len;
                    self.offset = first.end;
                    end = first.end;
                    if (self.config.cjk_bigrams and class == .ideograph and self.ideographAt(first.end)) {
                        const second = self.unit(first.end, buf[len..]);
                        len += second.len;
                        end = second.end;
                        // Advance by one ideograph if a third follows (overlapping bigram);
                        // otherwise consume both so no stray trailing unigram is emitted.
                        if (!self.ideographAt(second.end)) self.offset = second.end;
                    }
                    break;
                },
                .letter => {
                    self.offset += decoded.len;
                    if (!started) {
                        started = true;
                        start = at;
                    }
                    end = self.offset;
                    const folded = if (self.config.rules == .second and cp >= 0x600) foldSecond(cp) else fold(cp);
                    // A folded character is written whole or not at all, so a cut token is
                    // still valid UTF-8.
                    var need: usize = 0;
                    for (folded.slice()) |c| need += encodedLen(c);
                    if (!full and len + need <= buf.len) {
                        for (folded.slice()) |c| len += encode(c, buf[len..]);
                    } else {
                        full = true; // the rest of the word is read and dropped
                    }
                },
            }
        }

        if (!started) return null;
        const out_len = if (self.config.stem != .none) stemmer.stemInPlace(self.config.stem, buf, len) else len;
        const token = Token{
            .text = buf[0..out_len],
            .position = self.position,
            .start = @intCast(start),
            .end = @intCast(end),
        };
        self.position += 1;
        return token;
    }

    /// The character at `at`, and how many bytes it takes: with the second rules those of a
    /// letter written as several characters.
    fn char(self: *const Tokenizer, at: usize) Decoded {
        const decoded = decode(self.input[at..]);
        var out = Decoded{ .cp = canonical(decoded.cp), .len = decoded.len };
        if (self.config.rules == .first or out.cp < 0x400) return out;
        out.cp = alike(out.cp);
        // Three at most: the letters of a Korean syllable.
        for (0..2) |_| {
            if (!composes(out.cp) or at + out.len >= self.input.len) break;
            const mark = decode(self.input[at + out.len ..]);
            out.cp = compose(out.cp, alike(mark.cp)) orelse break;
            out.len += mark.len;
        }
        return out;
    }

    const Unit = struct { end: usize, len: usize };

    /// What is read as a word at `at` though it is not written apart: an ideograph, an emoji, or
    /// a consonant with the vowels and marks around it. As much as fits goes to `out`.
    fn unit(self: *const Tokenizer, at: usize, out: []u8) Unit {
        const first = self.char(at);
        var end = at + first.len;
        var len = encode(first.cp, out);
        if (self.config.rules == .first) return .{ .end = end, .len = len };
        if (isRegional(first.cp)) {
            // Two of them are a flag.
            if (end < self.input.len) {
                const other = self.char(end);
                if (isRegional(other.cp)) return .{ .end = end + other.len, .len = len + encode(other.cp, out[len..]) };
            }
            return .{ .end = end, .len = len };
        }
        var wants_base = switch (syllabic(first.cp)) {
            .none => return .{ .end = end, .len = len },
            .before => true,
            .base, .after, .stacks => false,
        };
        while (end < self.input.len) {
            const next_char = self.char(end);
            switch (syllabic(next_char.cp)) {
                .after => {},
                .stacks => wants_base = true,
                .base => {
                    if (!wants_base) break;
                    wants_base = false;
                },
                .before, .none => break,
            }
            end += next_char.len;
            if (len + encodedLen(next_char.cp) <= out.len) len += encode(next_char.cp, out[len..]);
        }
        return .{ .end = end, .len = len };
    }

    fn ideographAt(self: *const Tokenizer, at: usize) bool {
        return at < self.input.len and self.classify(self.char(at).cp) == .ideograph;
    }

    const Class = enum { letter, separator, ignored, ideograph, emoji };

    fn classify(self: *const Tokenizer, cp: u21) Class {
        if (cp < 0x80) {
            const c: u8 = @intCast(cp);
            if (std.ascii.isAlphanumeric(c)) return .letter;
            if (std.mem.indexOfScalar(u8, self.config.index_symbols, c) != null) return .letter;
            return switch (self.config.split) {
                .punctuation => .separator,
                .whitespace => if (std.ascii.isWhitespace(c) or c < 0x20 or
                    std.mem.indexOfScalar(u8, self.config.separators, c) != null) .separator else .ignored,
            };
        }
        if (isCombiningMark(cp)) return .ignored;
        if (self.config.rules == .second and cp >= 0x400) {
            if (isWordBreak(cp)) return .separator;
            if (syllabic(cp) != .none or cp >= 0x3005 and cp <= 0x3007) return .ideograph;
            if (isEmojiPart(cp)) return .ignored;
            if (self.config.split == .punctuation and isEmoji(cp)) return .emoji;
        }
        if (isIdeograph(cp)) return .ideograph;
        if (isSeparator(cp)) return switch (self.config.split) {
            .punctuation => .separator,
            .whitespace => if (isSpace(cp)) .separator else .ignored,
        };
        return .letter;
    }
};

fn sequenceLen(first: u8) usize {
    if (first < 0x80) return 1;
    if (first >= 0xC2 and first <= 0xDF) return 2;
    if (first >= 0xE0 and first <= 0xEF) return 3;
    if (first >= 0xF0 and first <= 0xF4) return 4;
    return 0;
}

const Decoded = struct { cp: u21, len: u8 };

/// Reads one character. Bytes that are not valid UTF-8 come back one at a time as U+FFFD, which
/// is a separator.
fn decode(bytes: []const u8) Decoded {
    const bad = Decoded{ .cp = 0xFFFD, .len = 1 };
    const b0 = bytes[0];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const n = sequenceLen(b0);
    if (n == 0 or bytes.len < n) return bad;
    var cp: u21 = switch (n) {
        2 => b0 & 0x1F,
        3 => b0 & 0x0F,
        else => b0 & 0x07,
    };
    for (bytes[1..n]) |b| {
        if (b & 0xC0 != 0x80) return bad;
        cp = (cp << 6) | (b & 0x3F);
    }
    // Overlong forms, surrogates and values past the end of Unicode are not characters.
    const min: u21 = switch (n) {
        2 => 0x80,
        3 => 0x800,
        else => 0x10000,
    };
    if (cp < min or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return bad;
    return .{ .cp = cp, .len = @intCast(n) };
}

fn encodedLen(cp: u21) usize {
    if (cp < 0x80) return 1;
    if (cp < 0x800) return 2;
    if (cp < 0x10000) return 3;
    return 4;
}

fn encode(cp: u21, out: []u8) usize {
    if (cp < 0x80) {
        out[0] = @intCast(cp);
        return 1;
    }
    if (cp < 0x800) {
        out[0] = @intCast(0xC0 | (cp >> 6));
        out[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000) {
        out[0] = @intCast(0xE0 | (cp >> 12));
        out[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        out[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    }
    out[0] = @intCast(0xF0 | (cp >> 18));
    out[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
    out[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
    out[3] = @intCast(0x80 | (cp & 0x3F));
    return 4;
}

/// Maps look-alike forms onto the plain character before it is classified: full-width ASCII
/// ("ＡＢＣ") and the superscript digits of Latin-1.
fn canonical(cp: u21) u21 {
    return switch (cp) {
        0xFF01...0xFF5E => cp - 0xFEE0,
        0x3000 => ' ',
        0x00B2 => '2',
        0x00B3 => '3',
        0x00B9 => '1',
        else => cp,
    };
}

const soft_hyphen = 0x00AD;

// ---- The second rules ----

/// As `canonical`, for what the first rules leave as it is: digits of other scripts, small
/// digits, and the half-width letters of Japanese.
fn alike(cp: u21) u21 {
    return switch (cp) {
        0x0660...0x1819 => {
            for (digit_zeros) |zero| if (cp >= zero and cp < zero + 10) return '0' + (cp - zero);
            return cp;
        },
        0x2070, 0x2074...0x2079 => '0' + (cp - 0x2070),
        0x2080...0x2089 => '0' + (cp - 0x2080),
        0xFF66...0xFF9F => half_width[cp - 0xFF66],
        else => cp,
    };
}

/// The zero of each script that has digits of its own.
const digit_zeros = [_]u21{ 0x0660, 0x06F0, 0x07C0, 0x0966, 0x09E6, 0x0A66, 0x0AE6, 0x0B66, 0x0BE6, 0x0C66, 0x0CE6, 0x0D66, 0x0E50, 0x0ED0, 0x0F20, 0x1040, 0x1090, 0x17E0, 0x1810 };

/// U+FF66..U+FF9F, at their usual width.
const half_width = blk: {
    const wide = "ヲァィゥェォャュョッーアイウエオカキクケコサシスセソタチツテトナニヌネノハヒフヘホマミムメモヤユヨラリルレロワン\u{3099}\u{309A}";
    var out: [0xFF9F - 0xFF66 + 1]u21 = undefined;
    var view = std.unicode.Utf8View.initComptime(wide).iterator();
    @setEvalBranchQuota(10_000);
    for (&out) |*slot| slot.* = view.nextCodepoint().?;
    std.debug.assert(view.nextCodepoint() == null);
    break :blk out;
};

/// Whether another character may make one letter of `cp`.
fn composes(cp: u21) bool {
    return switch (cp) {
        0x0406, 0x0413, 0x0418, 0x041A, 0x0423, 0x0433, 0x0438, 0x043A, 0x0443, 0x0456 => true,
        0x1100...0x1112, 0x3046...0x307B, 0x30A6...0x30F2, 0xAC00...0xD7A3 => true,
        else => false,
    };
}

/// The one letter that a letter and the mark after it are.
fn compose(cp: u21, mark: u21) ?u21 {
    switch (mark) {
        0x0301 => return switch (cp) {
            0x0413, 0x0433 => 0x0453,
            0x041A, 0x043A => 0x045C,
            else => null,
        },
        0x0306 => return switch (cp) {
            0x0418, 0x0438 => 0x0439,
            0x0423, 0x0443 => 0x045E,
            else => null,
        },
        0x0308 => return switch (cp) {
            0x0406, 0x0456 => 0x0457,
            else => null,
        },
        0x3099, 0x309A => {
            // Katakana is as hiragana is, 0x60 on.
            const shift: u21 = if (cp >= 0x30A1) 0x60 else 0;
            const kana = cp - @min(shift, cp);
            if (kana >= 0x306F and kana <= 0x307B and kana % 3 == 0) return cp + (mark - 0x3098);
            if (mark == 0x309A) return null;
            return switch (kana) {
                0x3046 => 0x3094 + shift,
                0x304B...0x3062 => if (kana % 2 == 1) cp + 1 else null,
                0x3064, 0x3066, 0x3068 => cp + 1,
                0x308F...0x3092 => if (shift != 0) cp + 8 else null,
                else => null,
            };
        },
        // A Korean syllable is a consonant, a vowel and perhaps a consonant.
        0x1161...0x1175 => return if (cp >= 0x1100 and cp <= 0x1112) 0xAC00 + ((cp - 0x1100) * 21 + (mark - 0x1161)) * 28 else null,
        0x11A8...0x11C2 => return if (cp >= 0xAC00 and cp <= 0xD7A3 and (cp - 0xAC00) % 28 == 0) cp + (mark - 0x11A7) else null,
        else => return null,
    }
}

/// What a character of Thai, Lao, Khmer or Burmese is in its syllable.
const Syllabic = enum {
    none,
    base,
    /// A vowel that is written before the consonant it is said after.
    before,
    after,
    /// Puts the consonant after it under the one before.
    stacks,
};

fn syllabic(cp: u21) Syllabic {
    if (cp < 0x0E01 or cp > 0x17DD) return .none;
    return switch (cp) {
        0x0E40...0x0E44, 0x0EC0...0x0EC4 => .before,
        0x0E30...0x0E3A, 0x0E45, 0x0E47...0x0E4E => .after,
        0x0EB0...0x0EBC, 0x0EC8...0x0ECE => .after,
        0x0E01...0x0E2E, 0x0E81...0x0EAE, 0x0EBD, 0x0EDC...0x0EDF => .base,
        0x1039, 0x17D2 => .stacks,
        0x102B...0x1038, 0x103A...0x103E, 0x1056...0x1059, 0x105E...0x1060, 0x1062...0x1064 => .after,
        0x1067...0x106D, 0x1071...0x1074, 0x1082...0x108D, 0x108F, 0x109A...0x109D => .after,
        0x1000...0x102A, 0x103F, 0x1050...0x1055, 0x105A...0x105D, 0x1061, 0x1065, 0x1066 => .base,
        0x106E...0x1070, 0x1075...0x1081, 0x108E => .base,
        0x17B4...0x17D1, 0x17D3, 0x17DD => .after,
        0x1780...0x17B3, 0x17DC => .base,
        else => .none,
    };
}

/// What ends a word in scripts that the first rules took it for a letter in.
fn isWordBreak(cp: u21) bool {
    return switch (cp) {
        0x0EAF, 0x0EC6, 0x0F0B...0x0F14, 0x104A...0x104F, 0x1361...0x1368, 0x17D4...0x17DB => true,
        0x309B, 0x309C, 0x30A0, 0x30FB => true,
        else => false,
    };
}

fn isRegional(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

fn isEmoji(cp: u21) bool {
    return switch (cp) {
        // Not the plain stars, which are mostly there for looks.
        0x2600...0x2604, 0x2607...0x26FF, 0x2705, 0x2728, 0x274C, 0x2764, 0x2B50 => true,
        0x1F1E6...0x1F1FF, 0x1F300...0x1F3FA, 0x1F400...0x1FAFF => true,
        else => false,
    };
}

/// The colour of a skin, and what spells out the flag of a region.
fn isEmojiPart(cp: u21) bool {
    return cp >= 0x1F3FB and cp <= 0x1F3FF or cp >= 0xE0020 and cp <= 0xE007F;
}

/// As `fold`, with the letters it leaves as they are.
fn foldSecond(cp: u21) Folded {
    return switch (cp) {
        // Alef with and without its marks, and letters typed for one another in Arabic, Persian
        // and Urdu.
        0x0622, 0x0623, 0x0625, 0x0671 => Folded.one(0x0627),
        0x0624 => Folded.one(0x0648),
        0x0626, 0x0649, 0x06CC => Folded.one(0x064A),
        0x0629, 0x06C0, 0x06C1, 0x06C2, 0x06C3 => Folded.one(0x0647),
        0x06A9 => Folded.one(0x0643),
        // Georgian capitals.
        0x1C90...0x1CBA, 0x1CBD...0x1CBF => Folded.one(cp - 0x1C90 + 0x10D0),
        0x1F00...0x1FFF => Folded.one(greek_old[cp - 0x1F00]),
        0xFB00 => Folded.two('f', 'f'),
        0xFB01 => Folded.two('f', 'i'),
        0xFB02 => Folded.two('f', 'l'),
        0xFB03 => .{ .cps = .{ 'f', 'f', 'i' }, .len = 3 },
        0xFB04 => .{ .cps = .{ 'f', 'f', 'l' }, .len = 3 },
        0xFB05, 0xFB06 => Folded.two('s', 't'),
        else => fold(cp),
    };
}

/// U+1F00..U+1FFF, Greek with its older accents, without them.
const greek_old: [256]u21 = blk: {
    var out: [256]u21 = undefined;
    for (&out, 0x1F00..) |*slot, cp| slot.* = switch (cp) {
        0x1F00...0x1F0F, 0x1F70, 0x1F71, 0x1F80...0x1F8F, 0x1FB0...0x1FBC => 0x03B1,
        0x1F10...0x1F1F, 0x1F72, 0x1F73, 0x1FC8, 0x1FC9 => 0x03B5,
        0x1F20...0x1F2F, 0x1F74, 0x1F75, 0x1F90...0x1F9F, 0x1FC2...0x1FC7, 0x1FCA...0x1FCC => 0x03B7,
        0x1F30...0x1F3F, 0x1F76, 0x1F77, 0x1FBE, 0x1FD0...0x1FDB => 0x03B9,
        0x1F40...0x1F4F, 0x1F78, 0x1F79, 0x1FF8, 0x1FF9 => 0x03BF,
        0x1FE4, 0x1FE5, 0x1FEC => 0x03C1,
        0x1F50...0x1F5F, 0x1F7A, 0x1F7B, 0x1FE0...0x1FE3, 0x1FE6...0x1FEB => 0x03C5,
        0x1F60...0x1F6F, 0x1F7C, 0x1F7D, 0x1FA0...0x1FAF, 0x1FF2...0x1FF7, 0x1FFA...0x1FFC => 0x03C9,
        else => cp,
    };
    break :blk out;
};

fn isCombiningMark(cp: u21) bool {
    return switch (cp) {
        0x0300...0x036F, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x20D0...0x20FF, 0xFE20...0xFE2F => true,
        // Which way a character is drawn, as an emoji or as text: nothing of its own.
        0xFE00...0xFE0F, 0xE0100...0xE01EF => true,
        // Hebrew niqqud / cantillation marks and Arabic harakat / tatweel vowel marks.
        0x0591...0x05BD, 0x05BF, 0x05C1...0x05C2, 0x05C4...0x05C5, 0x05C7 => true,
        0x0640, 0x064B...0x065F, 0x0670 => true,
        // Zero-width joiners and the soft hyphen sit inside words without being part of them.
        soft_hyphen, 0x200B...0x200D, 0x2060, 0xFEFF => true,
        else => false,
    };
}

fn isIdeograph(cp: u21) bool {
    return switch (cp) {
        0x3040...0x30FF, // Hiragana, Katakana
        0x3400...0x4DBF, // CJK extension A
        0x4E00...0x9FFF, // CJK unified
        0xF900...0xFAFF, // CJK compatibility
        0x20000...0x2FA1F, // CJK extensions B and later
        => true,
        else => false,
    };
}

fn isSpace(cp: u21) bool {
    return switch (cp) {
        0x0085, 0x00A0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// Characters past ASCII that are punctuation, symbols or spaces. Everything else past ASCII is
/// taken to be a letter, so scripts this table does not know about are still searchable.
/// `isSeparator` for U+0080..U+017F.
fn isLatinSeparator(cp: u21) bool {
    return switch (cp) {
        0x0080...0x00A9, 0x00AB...0x00B4, 0x00B6...0x00B9, 0x00BB...0x00BF, 0x00D7, 0x00F7 => true,
        else => false,
    };
}

fn isSeparator(cp: u21) bool {
    if (cp < 0x180) return isLatinSeparator(cp);
    return switch (cp) {
        0x02B9...0x02FF => true, // spacing modifier letters
        0x037E, 0x0387 => true, // Greek question mark and ano teleia
        0x055A...0x055F, 0x0589, 0x058A => true, // Armenian punctuation
        0x05BE, 0x05C0, 0x05C3, 0x05C6, 0x05F3, 0x05F4 => true, // Hebrew punctuation
        0x060C, 0x060D, 0x061B, 0x061F, 0x066A...0x066D, 0x06D4 => true, // Arabic punctuation
        0x0964, 0x0965, 0x0970 => true, // Devanagari danda
        0x0E2F, 0x0E46, 0x0E4F, 0x0E5A, 0x0E5B => true, // Thai punctuation
        0x1680 => true,
        0x2000...0x206F => true, // general punctuation
        0x2070...0x20CF => true, // superscripts, subscripts, currency
        0x2100...0x2BFF => true, // letterlike symbols through miscellaneous symbols and arrows
        0x2E00...0x2E7F => true, // supplemental punctuation
        0x3000...0x303F => true, // CJK symbols and punctuation
        0xD800...0xDFFF => true,
        0xE000...0xF8FF => true, // private use
        0xFE10...0xFE1F, 0xFE30...0xFE6F => true, // vertical and small forms
        0xFF00, 0xFF5F...0xFF65, 0xFFE0...0xFFFF => true, // half- and full-width punctuation, specials
        0x1F000...0x1FAFF => true, // emoji and pictographs
        else => false,
    };
}

pub const Folded = struct {
    cps: [3]u21,
    len: u2,

    fn one(cp: u21) Folded {
        return .{ .cps = .{ cp, 0, 0 }, .len = 1 };
    }
    fn two(a: u8, b: u8) Folded {
        return .{ .cps = .{ a, b, 0 }, .len = 2 };
    }
    fn slice(self: *const Folded) []const u21 {
        return self.cps[0..self.len];
    }
};

// One base letter per code point. '*' marks a code point handled on its own (a ligature or a
// symbol), ' ' one that is left as it is.
const latin1 = "aaaaaa*ceeeeiiiidnooooo*ouuuuy**aaaaaa*ceeeeiiiidnooooo*ouuuuy*y"; // U+00C0..U+00FF
const latin_a = "aaaaaa" ++ "cccccccc" ++ "dddd" ++ "eeeeeeeeee" ++ "gggggggg" ++ "hhhh" ++ "iiiiiiiiii" ++
    "**" ++ "jj" ++ "kkk" ++ "llllllllll" ++ "nnnnnnnnn" ++ "oooooo" ++ "**" ++ "rrrrrr" ++ "ssssssss" ++
    "tttttt" ++ "uuuuuuuuuuuu" ++ "ww" ++ "yyy" ++ "zzzzzz" ++ "s"; // U+0100..U+017F
// U+01CD..U+01DC: caron vowels and the u-diaeresis family.
const latin_b_carons = "aaiioouuuuuuuuuu";
// U+01DE..U+01EF, two code points per letter.
const latin_b_1de = "aa*ggkoo ";
// U+01F4..U+01FF.
const latin_b_1f4 = "gg  nnaa**oo";
// U+0200..U+0233, mostly two code points per letter.
const latin_b_200 = "aaaaeeeeiiiioooorrrruuuusstt  hh      aaeeooooooooyy";
// U+1E00..U+1E95, two code points per letter.
const latin_add = "abbbcdddddeeeeefghhhhhiikkkllllmmmnnnnoooopprrrrsssssttttuuuuuvvwwwwwxxyzzz";

comptime {
    std.debug.assert(latin1.len == 64);
    std.debug.assert(latin_a.len == 128);
    std.debug.assert(latin_b_carons.len == 16);
    std.debug.assert(latin_b_1de.len * 2 == 0x1EF - 0x1DE + 1);
    std.debug.assert(latin_b_1f4.len == 12);
    std.debug.assert(latin_b_200.len == 0x233 - 0x200 + 1);
    std.debug.assert(latin_add.len == 75);
}

/// Lower-cases a letter and removes its accent. Most letters become one character; a few become
/// two ("ß" is "ss", "æ" is "ae").
pub fn fold(cp: u21) Folded {
    if (cp < 0x80) {
        const c: u8 = @intCast(cp);
        return Folded.one(std.ascii.toLower(c));
    }
    switch (cp) {
        0x00AA => return Folded.one('a'),
        0x00B5 => return Folded.one(0x03BC), // micro sign to Greek mu
        0x00BA => return Folded.one('o'),
        0x00C0...0x00FF => {
            const base = latin1[cp - 0xC0];
            if (base != '*') return Folded.one(base);
            return switch (cp) {
                0x00C6, 0x00E6 => Folded.two('a', 'e'),
                0x00DE, 0x00FE => Folded.two('t', 'h'),
                0x00DF => Folded.two('s', 's'),
                else => Folded.one(cp), // U+00D7 and U+00F7 are separators and never reach here
            };
        },
        0x0100...0x017F => {
            const base = latin_a[cp - 0x100];
            if (base != '*') return Folded.one(base);
            return switch (cp) {
                0x0132, 0x0133 => Folded.two('i', 'j'),
                else => Folded.two('o', 'e'), // U+0152, U+0153
            };
        },
        0x01A0, 0x01A1 => return Folded.one('o'), // Vietnamese O-horn
        0x01AF, 0x01B0 => return Folded.one('u'), // Vietnamese U-horn
        0x01CD...0x01DC => return Folded.one(latin_b_carons[cp - 0x1CD]),
        0x01DE...0x01EF => {
            const base = latin_b_1de[(cp - 0x1DE) / 2];
            if (base == '*') return Folded.two('a', 'e');
            if (base == ' ') return Folded.one(cp | 1);
            return Folded.one(base);
        },
        0x01F4...0x01FF => {
            const base = latin_b_1f4[cp - 0x1F4];
            if (base == '*') return Folded.two('a', 'e');
            if (base == ' ') return Folded.one(cp);
            return Folded.one(base);
        },
        0x0200...0x0233 => {
            const base = latin_b_200[cp - 0x200];
            if (cp == 0x220 or cp == 0x221) return Folded.one(cp);
            if (base == ' ') return Folded.one(cp | 1);
            return Folded.one(base);
        },
        0x1E00...0x1E95 => return Folded.one(latin_add[(cp - 0x1E00) / 2]),
        0x1E96 => return Folded.one('h'),
        0x1E97 => return Folded.one('t'),
        0x1E98 => return Folded.one('w'),
        0x1E99 => return Folded.one('y'),
        0x1E9A => return Folded.one('a'),
        0x1E9B => return Folded.one('s'),
        0x1E9E => return Folded.two('s', 's'),
        0x1EA0...0x1EB7 => return Folded.one('a'),
        0x1EB8...0x1EC7 => return Folded.one('e'),
        0x1EC8...0x1ECB => return Folded.one('i'),
        0x1ECC...0x1EE3 => return Folded.one('o'),
        0x1EE4...0x1EF1 => return Folded.one('u'),
        0x1EF2...0x1EF9 => return Folded.one('y'),

        // Greek: lower-case, drop the tonos and dialytika, and make the final sigma a sigma.
        0x0386, 0x03AC => return Folded.one(0x03B1),
        0x0388, 0x03AD => return Folded.one(0x03B5),
        0x0389, 0x03AE => return Folded.one(0x03B7),
        0x038A, 0x0390, 0x03AA, 0x03AF, 0x03CA => return Folded.one(0x03B9),
        0x038C, 0x03CC => return Folded.one(0x03BF),
        0x038E, 0x03AB, 0x03B0, 0x03CB, 0x03CD => return Folded.one(0x03C5),
        0x038F, 0x03CE => return Folded.one(0x03C9),
        0x03C2 => return Folded.one(0x03C3),
        0x0391...0x03A1, 0x03A3...0x03A9 => return Folded.one(cp + 0x20),

        // Cyrillic: lower-case, and read "ё" as "е" the way Russian text is searched.
        0x0401, 0x0451 => return Folded.one(0x0435),
        0x0400, 0x0402...0x040F => return Folded.one(cp + 0x50),
        0x0410...0x042F => return Folded.one(cp + 0x20),
        0x0460...0x0481, 0x048A...0x04BF, 0x04D0...0x052F => return Folded.one(cp | 1),
        0x04C0 => return Folded.one(0x04CF),
        0x04C1...0x04CE => return Folded.one(if ((cp & 1) == 1) cp + 1 else cp),

        // Armenian.
        0x0531...0x0556 => return Folded.one(cp + 0x30),

        else => return Folded.one(cp),
    }
}

/// Folds a whole string into `out` and returns the folded slice, without splitting it into
/// tokens. Used for values that are matched whole, such as a facet value.
pub fn foldInto(input: []const u8, out: []u8) []const u8 {
    var len: usize = 0;
    var offset: usize = 0;
    const upper_a: @Vector(16, u8) = @splat('A');
    const upper_z: @Vector(16, u8) = @splat('Z');
    const to_lower: @Vector(16, u8) = @splat(32);
    const zero_v: @Vector(16, u8) = @splat(0);
    const high_v: @Vector(16, u8) = @splat(0x80);
    while (offset < input.len and len < out.len) {
        // ASCII sixteen bytes at a time, and accented Latin letters by table.
        while (offset + 16 <= input.len and len + 16 <= out.len) {
            const chunk: @Vector(16, u8) = input[offset..][0..16].*;
            const is_upper = (chunk >= upper_a) & (chunk <= upper_z);
            out[len..][0..16].* = chunk + @select(u8, is_upper, to_lower, zero_v);
            const high_mask: u16 = @bitCast(chunk >= high_v);
            if (high_mask == 0) {
                offset += 16;
                len += 16;
                continue;
            }
            const ascii_run: usize = @ctz(high_mask);
            offset += ascii_run;
            len += ascii_run;
            const letter = Latin2.of(input, offset) orelse break;
            if (len + letter.len > out.len) return out[0..len];
            @memcpy(out[len..][0..letter.len], letter.bytes[0..letter.len]);
            offset += 2;
            len += letter.len;
        }
        while (offset < input.len and len < out.len) {
            const b = input[offset];
            if (b >= 0x80) break;
            out[len] = if (b >= 'A' and b <= 'Z') b + 32 else b;
            offset += 1;
            len += 1;
        }
        if (offset >= input.len or len >= out.len) break;
        if (Latin2.of(input, offset)) |letter| {
            if (len + letter.len > out.len) break;
            @memcpy(out[len..][0..letter.len], letter.bytes[0..letter.len]);
            offset += 2;
            len += letter.len;
            continue;
        }
        const decoded = decode(input[offset..]);
        offset += decoded.len;
        const cp = canonical(decoded.cp);
        if (isCombiningMark(cp)) continue;
        const folded = fold(cp);
        var need: usize = 0;
        for (folded.slice()) |c| need += encodedLen(c);
        if (len + need > out.len) break;
        for (folded.slice()) |c| len += encode(c, out[len..]);
    }
    return out[0..len];
}

fn expectTokens(input: []const u8, config: Config, expected: []const []const u8) !void {
    var tokenizer = Tokenizer.init(input, config);
    var buf: [max_token_len]u8 = undefined;
    var i: usize = 0;
    while (tokenizer.next(&buf)) |token| : (i += 1) {
        if (i >= expected.len) {
            std.debug.print("extra token \"{s}\"\n", .{token.text});
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqualStrings(expected[i], token.text);
        try std.testing.expectEqual(@as(u32, @intCast(i)), token.position);
    }
    try std.testing.expectEqual(expected.len, i);
}

test "splits on punctuation and lower-cases" {
    try expectTokens("Hello, World! 42nd-Street", .{}, &.{ "hello", "world", "42nd", "street" });
    try expectTokens("  ", .{}, &.{});
    try expectTokens("", .{}, &.{});
    try expectTokens("o'brien", .{}, &.{ "o", "brien" });
}

test "whitespace mode removes punctuation inside a word" {
    const config = Config{ .split = .whitespace };
    try expectTokens("O'Brien's well-known", config, &.{ "obriens", "wellknown" });
    try expectTokens("well-known", .{ .split = .whitespace, .separators = "-" }, &.{ "well", "known" });
    try expectTokens("a\tb\nc", config, &.{ "a", "b", "c" });
}

test "symbols can be kept" {
    try expectTokens("C++ and C#", .{ .index_symbols = "+#" }, &.{ "c++", "and", "c#" });
}

test "accents are removed" {
    try expectTokens("Élysée Straße Ærø Łódź Çeşme Þór", .{}, &.{ "elysee", "strasse", "aero", "lodz", "cesme", "thor" });
    try expectTokens("Ştefan ţară Șoseaua Țării", .{}, &.{ "stefan", "tara", "soseaua", "tarii" });
    try expectTokens("Việt Nam Ḫattuša", .{}, &.{ "viet", "nam", "hattusa" });
    // The same word written with combining marks folds to the same token.
    try expectTokens("e\u{0301}lyse\u{0301}e", .{}, &.{"elysee"});
    try expectTokens("ĲSSEL Œuvre", .{}, &.{ "ijssel", "oeuvre" });
}

test "Greek, Cyrillic and Armenian are lower-cased" {
    try expectTokens("ΑΘΉΝΑ Οδός", .{}, &.{ "αθηνα", "οδοσ" });
    try expectTokens("Москва Ёлка", .{}, &.{ "москва", "елка" });
    try expectTokens("ԵՐԵՎԱՆ", .{}, &.{"երեվան"});
}

test "ideographs are one token each" {
    try expectTokens("東京都 tokyo", .{}, &.{ "東", "京", "都", "tokyo" });
    try expectTokens("abc東def", .{}, &.{ "abc", "東", "def" });
}

test "cjk_bigrams emits overlapping bigrams and keeps isolated unigrams" {
    const cfg = Config{ .cjk_bigrams = true };
    try expectTokens("東京都 tokyo", cfg, &.{ "東京", "京都", "tokyo" });
    try expectTokens("東京", cfg, &.{"東京"});
    try expectTokens("abc東def", cfg, &.{ "abc", "東", "def" });
    try expectTokens("東京都渋谷区", cfg, &.{ "東京", "京都", "都渋", "渋谷", "谷区" });
}

test "full-width forms read as ASCII" {
    try expectTokens("ＡＢＣ　１２３", .{}, &.{ "abc", "123" });
}

test "offsets point back into the input" {
    const input = "La Élysée, Paris";
    var tokenizer = Tokenizer.init(input, .{});
    var buf: [max_token_len]u8 = undefined;
    _ = tokenizer.next(&buf).?;
    const second = tokenizer.next(&buf).?;
    try std.testing.expectEqualStrings("Élysée", input[second.start..second.end]);
    const third = tokenizer.next(&buf).?;
    try std.testing.expectEqualStrings("Paris", input[third.start..third.end]);
    try std.testing.expectEqual(@as(u32, 2), third.position);
}

test "invalid UTF-8 splits tokens and never fails" {
    try expectTokens("ab\xFFcd", .{}, &.{ "ab", "cd" });
    try expectTokens("ab\xC3", .{}, &.{"ab"});
    try expectTokens("\xED\xA0\x80x", .{}, &.{"x"}); // a surrogate
    try expectTokens("\xC0\xAFx", .{}, &.{"x"}); // an overlong slash
}

test "a very long word is cut at a character boundary" {
    var input: [400]u8 = undefined;
    // "é" is two bytes in and one byte out; 200 of them fold to 200 bytes, more than fits.
    for (0..200) |i| {
        input[i * 2] = 0xC3;
        input[i * 2 + 1] = 0xA9;
    }
    var tokenizer = Tokenizer.init(&input, .{});
    var buf: [max_token_len]u8 = undefined;
    const token = tokenizer.next(&buf).?;
    try std.testing.expectEqual(@as(usize, max_token_len), token.text.len);
    try std.testing.expectEqual(@as(u32, 400), token.end);
    try std.testing.expect(tokenizer.next(&buf) == null);

    // Three-byte letters do not divide the buffer evenly: the token ends on a boundary.
    var georgian: [300]u8 = undefined;
    for (0..100) |i| @memcpy(georgian[i * 3 ..][0..3], "\u{10D0}");
    var wide = Tokenizer.init(&georgian, .{});
    const cut = wide.next(&buf).?;
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut.text));
    try std.testing.expectEqual(@as(usize, max_token_len - max_token_len % 3), cut.text.len);
    try std.testing.expect(wide.next(&buf) == null);
}

test "foldInto folds without splitting" {
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("new york, ny", foldInto("New York, NY", &out));
    try std.testing.expectEqualStrings("strasse", foldInto("STRAßE", &out));
    // Vietnamese O-horn and U-horn fold cleanly to ASCII o/u.
    try std.testing.expectEqualStrings("pho", foldInto("Phở", &out));
    try std.testing.expectEqualStrings("o u o u", foldInto("Ơ Ư ơ ư", &out));
}

test "whitespace split token end excludes trailing ignored punctuation" {
    const input = "hello, world!";
    var tokenizer = Tokenizer.init(input, .{ .split = .whitespace });
    var buf: [max_token_len]u8 = undefined;
    const first = tokenizer.next(&buf).?;
    try std.testing.expectEqualStrings("hello", first.text);
    try std.testing.expectEqualStrings("hello", input[first.start..first.end]);
    const second = tokenizer.next(&buf).?;
    try std.testing.expectEqualStrings("world", second.text);
    try std.testing.expectEqualStrings("world", input[second.start..second.end]);
}

test "accented Latin letters read the same by table as by the general rules" {
    // The general loop is what a tokenizer with a symbol of its own to keep uses.
    const table = Config{};
    const general = Config{ .index_symbols = "\x01" };
    var prng = std.Random.DefaultPrng.init(11);
    const random = prng.random();
    var text: [96]u8 = undefined;
    for (0..20_000) |round| {
        var len: usize = 0;
        if (round < 256) {
            len = encode(@intCast(0x80 + round), &text);
        } else while (len + 4 <= text.len and random.uintLessThan(u8, 40) != 0) {
            len += switch (random.uintLessThan(u8, 8)) {
                0...3 => encode(random.intRangeAtMost(u21, 0x80, 0x17F), text[len..]),
                4 => encode(random.intRangeAtMost(u21, 0x180, 0x30FF), text[len..]),
                5 => blk: {
                    text[len] = random.intRangeAtMost(u8, 0x80, 0xFF); // most likely not UTF-8
                    break :blk 1;
                },
                else => blk: {
                    text[len] = random.intRangeAtMost(u8, ' ', '~');
                    break :blk 1;
                },
            };
        }
        const input = text[0..len];
        var a = Tokenizer.init(input, table);
        var b = Tokenizer.init(input, general);
        var a_buf: [max_token_len]u8 = undefined;
        var b_buf: [max_token_len]u8 = undefined;
        while (true) {
            const x = a.next(&a_buf);
            const y = b.next(&b_buf) orelse {
                try std.testing.expect(x == null);
                break;
            };
            try std.testing.expectEqualStrings(y.text, x.?.text);
            try std.testing.expectEqual(y.start, x.?.start);
            try std.testing.expectEqual(y.end, x.?.end);
            try std.testing.expectEqual(y.position, x.?.position);
        }

        // `foldInto`, against the rules applied one character at a time.
        var want: [256]u8 = undefined;
        var want_len: usize = 0;
        var at: usize = 0;
        while (at < input.len) {
            const decoded = decode(input[at..]);
            at += decoded.len;
            const cp = canonical(decoded.cp);
            if (isCombiningMark(cp)) continue;
            for (fold(cp).slice()) |c| want_len += encode(c, want[want_len..]);
        }
        var got: [256]u8 = undefined;
        try std.testing.expectEqualStrings(want[0..want_len], foldInto(input, &got));
    }
}

test "a long word of accented letters is cut whole" {
    const letters: [100][2]u8 = @splat("\u{F0}".*);
    const input: []const u8 = @ptrCast(&letters);
    var a = Tokenizer.init(input, .{});
    var b = Tokenizer.init(input, .{ .index_symbols = "\x01" });
    var a_buf: [max_token_len]u8 = undefined;
    var b_buf: [max_token_len]u8 = undefined;
    const x = a.next(&a_buf).?;
    const y = b.next(&b_buf).?;
    try std.testing.expectEqualStrings(y.text, x.text);
    try std.testing.expectEqual(input.len, x.end);
}

test "scripts without spaces are read by the syllable" {
    try expectTokens("ภาษาไทย ดีมาก", .{}, &.{ "ภา", "ษา", "ไท", "ย", "ดี", "มา", "ก" });
    try expectTokens("กรุงเทพฯ ๒๕๖๗", .{}, &.{ "ก", "รุ", "ง", "เท", "พ", "2567" });
    try expectTokens("ພາສາລາວ", .{}, &.{ "ພາ", "ສາ", "ລາ", "ວ" });
    try expectTokens("ភាសាខ្មែរ។", .{}, &.{ "ភា", "សា", "ខ្មែ", "រ" });
    try expectTokens("မြန်မာ၊ ၁၂", .{}, &.{ "မြ", "န်", "မာ", "12" });
    // Where the writer has put a break nobody sees, no pair goes across it.
    const pairs = Config{ .cjk_bigrams = true };
    try expectTokens("ภาษาไทย", pairs, &.{ "ภาษา", "ษาไท", "ไทย" });
    try expectTokens("ภาษา\u{200B}ไทย", pairs, &.{ "ภาษา", "ไทย" });
    // An index made before keeps to what it was made with.
    try expectTokens("ภาษาไทย", .{ .rules = .first }, &.{"ภาษาไทย"});
}

test "a letter is the same written as one character or as several" {
    try expectTokens("и\u{306}од їжак у\u{306}", .{}, &.{ "йод", "їжак", "ў" });
    try expectTokens("і\u{308}жак", .{}, &.{"їжак"});
    try expectTokens("\u{1112}\u{1161}\u{11AB}\u{1100}\u{1173}\u{11AF} 한글", .{}, &.{ "한글", "한글" });
    try expectTokens("か\u{3099}は\u{309A}ウ\u{3099}", .{}, &.{ "が", "ぱ", "ヴ" });
    try expectTokens("ｶﾞﾊﾟｰ", .{}, &.{ "ガ", "パ", "ー" });
    try expectTokens("人々・東京", .{}, &.{ "人", "々", "東", "京" });
}

test "Arabic letters written for one another, older Greek, ligatures and small digits" {
    try expectTokens("أحمد احمد إلى الي مدرسة مدرسه", .{}, &.{ "احمد", "احمد", "الي", "الي", "مدرسه", "مدرسه" });
    try expectTokens("ا\u{654}حمد کتاب كتاب", .{}, &.{ "احمد", "كتاب", "كتاب" });
    try expectTokens("ᾍδης ἄνθρωπος ῥήτωρ", .{}, &.{ "αδησ", "ανθρωποσ", "ρητωρ" });
    try expectTokens("ﬁne oﬃce H₂O x²", .{}, &.{ "fine", "office", "h2o", "x2" });
}

test "an emoji is a word, and none where punctuation is left out of words" {
    try expectTokens("Party 🎉🎊 now", .{}, &.{ "party", "🎉", "🎊", "now" });
    try expectTokens("👍🏽 ❤️ 🇫🇷🇩🇪", .{}, &.{ "👍", "❤", "🇫🇷", "🇩🇪" });
    try expectTokens("★ Sony ★", .{}, &.{"sony"});
    try expectTokens("Party🎉 now", .{ .split = .whitespace }, &.{ "party", "now" });
    try expectTokens("Party 🎉 now", .{ .rules = .first }, &.{ "party", "now" });
}

test "the settings of an index are kept in a byte" {
    for ([_]Split{ .punctuation, .whitespace }) |split| for ([_]Rules{ .first, .second }) |rules| {
        const config = Config{ .split = split, .rules = rules, .stem = .english, .cjk_bigrams = rules == .first };
        try std.testing.expect(Config.fromFlags(config.flags(), "", "").?.same(config));
    };
    // As versions before the second rules wrote it.
    const old = Config.fromFlags(0x01 | 0x80, "", "").?;
    try std.testing.expect(old.split == .whitespace and old.rules == .first and old.cjk_bigrams and old.stem == .none);
    try std.testing.expect(Config.fromFlags(0x7C, "", "") == null);
}
