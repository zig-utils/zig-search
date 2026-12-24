//! Zero-allocation, in-place multi-language stemmer for text analysis.
//!
//! Runs directly on folded, lowercase UTF-8/ASCII token buffers inside
//! `analysis.Tokenizer.next()` so index time and query time always produce
//! identical stems with zero heap allocations.
//!
//! Supported languages:
//! - `english` (`en`): Porter2 / Snowball English stemmer (Steps 1a–5 + irregulars)
//! - `french` (`fr`): Snowball-style French derivational & inflectional suffix rules
//! - `german` (`de`): Snowball-style German noun/verb/adjective suffix rules
//! - `spanish` (`es`): Snowball-style Spanish inflectional & derivational suffix rules
//! - `portuguese` (`pt`): Snowball-style Portuguese suffix rules
//! - `italian` (`it`): Snowball-style Italian suffix rules
//! - `dutch` (`nl`): Snowball-style Dutch suffix rules
const std = @import("std");

/// The number is kept in every segment and manifest, and says by which rules its words were
/// cut. Rules that change get a number of their own: an index goes on with the ones it was
/// built with, or its words would no longer be found.
pub const Language = enum(u8) {
    none = 0,
    english = 1,
    /// Until 0.1.1: `chevaux` was not cut to the same as `cheval`.
    french_1 = 2,
    german = 3,
    /// Until 0.1.1: `libros` was not cut to the same as `libro`.
    spanish_1 = 4,
    /// Until 0.1.1: `livros` was not cut to the same as `livro`.
    portuguese_1 = 5,
    italian = 6,
    dutch = 7,
    french = 8,
    spanish = 9,
    portuguese = 10,

    pub fn parse(raw: []const u8) ?Language {
        if (raw.len == 0 or eqIgnoreCase(raw, "none") or eqIgnoreCase(raw, "off")) return .none;
        // Strip optional BCP-47 region/script subtag (`en-US`, `fr_CA`, `pt-BR`, etc.).
        const base = if (std.mem.indexOfAny(u8, raw, "-_")) |sep| raw[0..sep] else raw;
        if (eqIgnoreCase(base, "en") or eqIgnoreCase(base, "english")) return .english;
        if (eqIgnoreCase(base, "fr") or eqIgnoreCase(base, "french")) return .french;
        if (eqIgnoreCase(base, "de") or eqIgnoreCase(base, "german")) return .german;
        if (eqIgnoreCase(base, "es") or eqIgnoreCase(base, "spanish")) return .spanish;
        if (eqIgnoreCase(base, "pt") or eqIgnoreCase(base, "portuguese")) return .portuguese;
        if (eqIgnoreCase(base, "it") or eqIgnoreCase(base, "italian")) return .italian;
        if (eqIgnoreCase(base, "nl") or eqIgnoreCase(base, "dutch")) return .dutch;
        return null;
    }

    pub fn code(self: Language) []const u8 {
        return switch (self) {
            .none => "none",
            .english => "en",
            .french, .french_1 => "fr",
            .german => "de",
            .spanish, .spanish_1 => "es",
            .portuguese, .portuguese_1 => "pt",
            .italian => "it",
            .dutch => "nl",
        };
    }
};

fn eqIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

/// Stems `buf[0..len]` in place and returns the new token length.
/// Tokens shorter than 3 bytes or containing digits are returned unchanged.
pub fn stemInPlace(lang: Language, buf: []u8, len: usize) usize {
    if (lang == .none or len < 3) return len;
    // Skip numeric tokens, SKU codes, and non-ASCII words that shouldn't be truncated by ASCII rules.
    for (buf[0..len]) |c| {
        if (c < 'a' or c > 'z') return len;
    }
    return switch (lang) {
        .none => len,
        .english => stemEnglish(buf, len),
        .french => stemFrench(buf, frenchSingular(buf, len)),
        .french_1 => stemFrench(buf, len),
        .german => stemGerman(buf, len),
        .spanish => stemSpanish(buf, len),
        .spanish_1 => stemSpanish1(buf, len),
        .portuguese => stemPortuguese(buf, len),
        .portuguese_1 => stemPortuguese1(buf, len),
        .italian => stemItalian(buf, len),
        .dutch => stemDutch(buf, len),
    };
}

// ---------------------------------------------------------------------------
// Porter2 / Snowball English stemmer (in-place, zero allocations)
// ---------------------------------------------------------------------------

inline fn isVowel(c: u8) bool {
    return switch (c) {
        'a', 'e', 'i', 'o', 'u', 'y' => true,
        else => false,
    };
}

inline fn isDouble(w: []const u8) bool {
    if (w.len < 2) return false;
    const a = w[w.len - 2];
    const b = w[w.len - 1];
    if (a != b) return false;
    return switch (a) {
        'b', 'd', 'f', 'g', 'm', 'n', 'p', 'r', 't' => true,
        else => false,
    };
}

inline fn isLiEnding(c: u8) bool {
    return switch (c) {
        'c', 'd', 'e', 'g', 'h', 'k', 'm', 'n', 'r', 't' => true,
        else => false,
    };
}

fn containsVowel(w: []const u8) bool {
    for (w) |c| {
        if (isVowel(c)) return true;
    }
    return false;
}

/// Computes Porter2 R1 (start index after first vowel-then-consonant pair).
fn regionR1(w: []const u8) usize {
    // Porter2 special prefixes that start R1 immediately after the prefix.
    for ([_][]const u8{ "gener", "commun", "arsen" }) |prefix| {
        if (std.mem.startsWith(u8, w, prefix)) return prefix.len;
    }
    var i: usize = 0;
    while (i < w.len and !isVowel(w[i])) : (i += 1) {}
    while (i < w.len and isVowel(w[i])) : (i += 1) {}
    return if (i < w.len) i + 1 else w.len;
}

/// Computes Porter2 R2 (first vowel-then-consonant pair inside R1).
fn regionR2(w: []const u8, r1: usize) usize {
    var i = r1;
    while (i < w.len and !isVowel(w[i])) : (i += 1) {}
    while (i < w.len and isVowel(w[i])) : (i += 1) {}
    return if (i < w.len) i + 1 else w.len;
}

fn endsWithShortSyllable(w: []const u8) bool {
    if (w.len == 2) return isVowel(w[0]) and !isVowel(w[1]);
    if (w.len < 3) return false;
    const last = w[w.len - 1];
    const mid = w[w.len - 2];
    const prev = w[w.len - 3];
    return !isVowel(prev) and isVowel(mid) and !isVowel(last) and last != 'w' and last != 'x' and last != 'Y';
}

fn isShortWord(w: []const u8, r1: usize) bool {
    return r1 >= w.len and endsWithShortSyllable(w);
}

fn replaceSuffix(buf: []u8, len: usize, suffix_len: usize, replacement: []const u8) usize {
    const base = len - suffix_len;
    if (base + replacement.len > buf.len) return len;
    @memcpy(buf[base .. base + replacement.len], replacement);
    return base + replacement.len;
}

fn stemEnglish(buf: []u8, init_len: usize) usize {
    var len = init_len;

    // Porter2 exceptions (invariant & irregular words), dispatched by length and final byte.
    if (len >= 3 and len <= 8) {
        const w = buf[0..len];
        switch (w[len - 1]) {
            'y' => {
                if (std.mem.eql(u8, w, "sky")) return len;
                if (std.mem.eql(u8, w, "idly")) return replaceSuffix(buf, len, len, "idl");
                if (std.mem.eql(u8, w, "gently")) return replaceSuffix(buf, len, len, "gentl");
                if (std.mem.eql(u8, w, "ugly")) return replaceSuffix(buf, len, len, "ugli");
                if (std.mem.eql(u8, w, "early")) return replaceSuffix(buf, len, len, "earli");
                if (std.mem.eql(u8, w, "only")) return replaceSuffix(buf, len, len, "onli");
                if (std.mem.eql(u8, w, "singly")) return replaceSuffix(buf, len, len, "singl");
            },
            's' => {
                if (std.mem.eql(u8, w, "news") or std.mem.eql(u8, w, "atlas") or std.mem.eql(u8, w, "cosmos") or std.mem.eql(u8, w, "bias") or std.mem.eql(u8, w, "andes")) return len;
                if (std.mem.eql(u8, w, "skis")) return replaceSuffix(buf, len, len, "ski");
                if (std.mem.eql(u8, w, "skies")) return replaceSuffix(buf, len, len, "sky");
            },
            'e' => {
                if (std.mem.eql(u8, w, "howe")) return len;
                if (std.mem.eql(u8, w, "mice")) return replaceSuffix(buf, len, len, "mous");
                if (std.mem.eql(u8, w, "geese")) return replaceSuffix(buf, len, len, "goos");
            },
            'g' => {
                if (std.mem.eql(u8, w, "dying")) return replaceSuffix(buf, len, len, "die");
                if (std.mem.eql(u8, w, "lying")) return replaceSuffix(buf, len, len, "lie");
                if (std.mem.eql(u8, w, "tying")) return replaceSuffix(buf, len, len, "tie");
                if (std.mem.eql(u8, w, "running")) return replaceSuffix(buf, len, len, "run");
            },
            'n' => {
                if (std.mem.eql(u8, w, "ran")) return replaceSuffix(buf, len, len, "run");
                if (std.mem.eql(u8, w, "children")) return replaceSuffix(buf, len, len, "child");
            },
            't' => {
                if (std.mem.eql(u8, w, "feet")) return replaceSuffix(buf, len, len, "foot");
            },
            'h' => {
                if (std.mem.eql(u8, w, "teeth")) return replaceSuffix(buf, len, len, "tooth");
            },
            else => {},
        }
    }

    // Porter2 Step 0: mark consonant 'y' (initial or after a vowel) as 'Y'.
    if (buf[0] == 'y') buf[0] = 'Y';
    for (1..len) |i| {
        if (buf[i] == 'y' and isVowel(buf[i - 1])) buf[i] = 'Y';
    }

    const r1 = regionR1(buf[0..len]);
    const r2 = regionR2(buf[0..len], r1);

    // Step 1a: Plurals.
    if (std.mem.endsWith(u8, buf[0..len], "sses")) {
        len -= 2; // sses -> ss
    } else if (std.mem.endsWith(u8, buf[0..len], "ied") or std.mem.endsWith(u8, buf[0..len], "ies")) {
        len = if (len > 4) replaceSuffix(buf, len, 3, "i") else replaceSuffix(buf, len, 3, "ie");
    } else if (std.mem.endsWith(u8, buf[0..len], "us") or std.mem.endsWith(u8, buf[0..len], "ss")) {
        // leave unchanged
    } else if (len > 3 and buf[len - 1] == 's') {
        // Delete 's' if the preceding word part contains a vowel not immediately before the 's'.
        if (containsVowel(buf[0 .. len - 2])) {
            len -= 1;
        }
    }

    // Porter2 post-Step-1a invariants (exception2): protects both singular and plural forms
    // (e.g. "proceed"/"proceeds", "inning"/"innings", "earring"/"earrings").
    if (len >= 6 and len <= 7) {
        const w = buf[0..len];
        switch (w[len - 1]) {
            'g' => if (std.mem.eql(u8, w, "inning") or std.mem.eql(u8, w, "outing") or std.mem.eql(u8, w, "canning") or std.mem.eql(u8, w, "herring") or std.mem.eql(u8, w, "earring")) {
                for (buf[0..len]) |*c| if (c.* == 'Y') {
                    c.* = 'y';
                };
                return len;
            },
            'd' => if (std.mem.eql(u8, w, "proceed") or std.mem.eql(u8, w, "exceed") or std.mem.eql(u8, w, "succeed")) {
                for (buf[0..len]) |*c| if (c.* == 'Y') {
                    c.* = 'y';
                };
                return len;
            },
            else => {},
        }
    }

    // Step 1b: -eed, -eedly, -ed, -edly, -ing, -ingly.
    if (len > 2 and (buf[len - 1] == 'y' or buf[len - 1] == 'd' or buf[len - 1] == 'g')) {
        const step1b_long = [_]struct { []const u8, bool }{
            .{ "eedly", true },
            .{ "ingly", false },
            .{ "edly", false },
            .{ "eed", true },
            .{ "ing", false },
            .{ "ed", false },
        };
        for (step1b_long) |rule| {
            const suf = rule[0];
            if (len > suf.len and std.mem.endsWith(u8, buf[0..len], suf)) {
                const stem_end = len - suf.len;
                if (rule[1]) {
                    if (stem_end >= r1) len = replaceSuffix(buf, len, suf.len, "ee");
                } else if (containsVowel(buf[0..stem_end])) {
                    len = stem_end;
                    if (std.mem.endsWith(u8, buf[0..len], "at") or
                        std.mem.endsWith(u8, buf[0..len], "bl") or
                        std.mem.endsWith(u8, buf[0..len], "iz"))
                    {
                        if (len < buf.len) {
                            buf[len] = 'e';
                            len += 1;
                        }
                    } else if (isDouble(buf[0..len])) {
                        len -= 1;
                    } else if (isShortWord(buf[0..len], r1)) {
                        if (len < buf.len) {
                            buf[len] = 'e';
                            len += 1;
                        }
                    }
                }
                break;
            }
        }
    }

    // Step 1c: Replace trailing y with i if preceded by non-vowel (not first letter).
    if (len > 2 and buf[len - 1] == 'y' and !isVowel(buf[len - 2])) {
        buf[len - 1] = 'i';
    }

    // Step 2: Derivational suffixes in R1 (longest match first, dispatched by final byte).
    if (len >= 3) {
        const Rule2 = struct { []const u8, []const u8 };
        const matched_rules: []const Rule2 = switch (buf[len - 1]) {
            'l' => &.{
                .{ "ational", "ate" },
                .{ "tional", "tion" },
            },
            'n' => &.{
                .{ "ization", "ize" },
                .{ "ation", "ate" },
            },
            's' => &.{
                .{ "iveness", "ive" },
                .{ "fulness", "ful" },
                .{ "ousness", "ous" },
            },
            'i' => &.{
                .{ "biliti", "ble" },
                .{ "lessli", "less" },
                .{ "entli", "ent" },
                .{ "aliti", "al" },
                .{ "ousli", "ous" },
                .{ "iviti", "ive" },
                .{ "fulli", "ful" },
                .{ "enci", "ence" },
                .{ "anci", "ance" },
                .{ "abli", "able" },
                .{ "alli", "al" },
                .{ "bli", "ble" },
            },
            'm' => &.{
                .{ "alism", "al" },
            },
            'r' => &.{
                .{ "izer", "ize" },
                .{ "ator", "ate" },
            },
            else => &.{},
        };
        var step2_matched = false;
        for (matched_rules) |rule| {
            if (len >= rule[0].len and std.mem.endsWith(u8, buf[0..len], rule[0])) {
                if (len - rule[0].len >= r1) {
                    len = replaceSuffix(buf, len, rule[0].len, rule[1]);
                }
                step2_matched = true;
                break;
            }
        }
        if (!step2_matched and buf[len - 1] == 'i') {
            if (len >= 4 and std.mem.endsWith(u8, buf[0..len], "ogi") and len - 3 >= r1 and buf[len - 4] == 'l') {
                len -= 1; // logi -> log
            } else if (std.mem.endsWith(u8, buf[0..len], "li") and len - 2 >= r1 and isLiEnding(buf[len - 3])) {
                len -= 2;
            }
        }
    }

    // Step 3: -ational, -tional, -alize, -icate, -iciti, -ical, -ful, -ness, -ative.
    if (len >= 3) {
        const Rule3 = struct { []const u8, []const u8, bool };
        const step3_rules: []const Rule3 = switch (buf[len - 1]) {
            'l' => &.{
                .{ "ational", "ate", false },
                .{ "tional", "tion", false },
                .{ "ical", "ic", false },
                .{ "ful", "", false },
            },
            'e' => &.{
                .{ "alize", "al", false },
                .{ "icate", "ic", false },
                .{ "ative", "", true }, // requires R2
            },
            'i' => &.{
                .{ "iciti", "ic", false },
            },
            's' => &.{
                .{ "ness", "", false },
            },
            else => &.{},
        };
        for (step3_rules) |rule| {
            if (len >= rule[0].len and std.mem.endsWith(u8, buf[0..len], rule[0])) {
                const need = if (rule[2]) r2 else r1;
                if (len - rule[0].len >= need) {
                    len = replaceSuffix(buf, len, rule[0].len, rule[1]);
                }
                break;
            }
        }
    }

    // Step 4: Remove residual suffixes in R2.
    if (len >= 2) {
        const step4_suffixes: []const []const u8 = switch (buf[len - 1]) {
            't' => &.{ "ement", "ment", "ant", "ent" },
            'e' => &.{ "ance", "ence", "able", "ible", "ate", "ive", "ize" },
            'm' => &.{"ism"},
            'i' => &.{"iti"},
            's' => &.{"ous"},
            'l' => &.{"al"},
            'r' => &.{"er"},
            'c' => &.{"ic"},
            else => &.{},
        };
        var step4_matched = false;
        for (step4_suffixes) |suf| {
            if (len >= suf.len and std.mem.endsWith(u8, buf[0..len], suf)) {
                if (len - suf.len >= r2) len -= suf.len;
                step4_matched = true;
                break;
            }
        }
        if (!step4_matched and buf[len - 1] == 'n' and len >= 4 and std.mem.endsWith(u8, buf[0..len], "ion") and len - 3 >= r2) {
            const prev = buf[len - 4];
            if (prev == 's' or prev == 't') len -= 3;
        }
    }

    // Step 5: Trailing 'e' and double 'l'.
    if (len > 2 and buf[len - 1] == 'e') {
        const stem_end = len - 1;
        if (stem_end >= r2 or (stem_end >= r1 and !endsWithShortSyllable(buf[0..stem_end]))) {
            len -= 1;
        }
    } else if (len > 2 and buf[len - 1] == 'l' and len - 1 >= r2 and buf[len - 2] == 'l') {
        len -= 1;
    }

    // Restore marked consonant 'Y' back to lowercase 'y'.
    for (buf[0..len]) |*c| {
        if (c.* == 'Y') c.* = 'y';
    }

    return len;
}

// ---------------------------------------------------------------------------
// European Snowball-style lightweight suffix stemmers (zero allocation)
// ---------------------------------------------------------------------------

fn stripLongestInRegion(buf: []u8, len: usize, min_stem: usize, suffixes: []const []const u8) usize {
    for (suffixes) |suf| {
        if (len >= suf.len + min_stem and std.mem.endsWith(u8, buf[0..len], suf)) {
            return len - suf.len;
        }
    }
    return len;
}

fn stemFrench(buf: []u8, init_len: usize) usize {
    var len = init_len;
    const r1 = @max(@as(usize, 3), regionR1(buf[0..len]));
    const stage1 = [_][]const u8{
        "issements", "issement", "eusement", "ications", "ication", "ements",
        "ations",    "atrice",   "ateurs",   "euses",    "iques",   "ement",
        "ation",     "ateur",    "aient",    "erait",    "irait",   "euse",
        "ique",      "ment",     "ants",     "ents",     "ions",    "ons",
        "ez",        "er",       "ir",       "es",       "e",       "s",
    };
    const after1 = stripLongestInRegion(buf, len, r1, &stage1);
    len = after1;
    if (len < init_len and len > r1) {
        const stage2 = [_][]const u8{ "isation", "ation", "ement", "ique", "euse", "al", "if", "is" };
        len = stripLongestInRegion(buf, len, r1, &stage2);
    }
    return len;
}

/// `maisons` to `maison`, `chevaux` to `cheval`, `bateaux` to `bateau`. The `s` goes first:
/// the endings of verbs would take `ons` off `maisons`, and leave `maison` as it is.
fn frenchSingular(buf: []u8, len: usize) usize {
    const word = buf[0..len];
    if (len >= 5 and word[len - 1] == 's' and word[len - 2] != 's') return len - 1;
    if (len >= 5 and std.mem.endsWith(u8, word, "eaux")) return len - 1;
    if (len >= 6 and std.mem.endsWith(u8, word, "aux")) return replaceSuffix(buf, len, 3, "al");
    return len;
}

/// Where the endings of a Spanish or Portuguese word may start: the region Snowball calls RV.
fn regionRV(w: []const u8) usize {
    const vowel = struct {
        fn at(word: []const u8, i: usize) bool {
            return isVowel(word[i]) and word[i] != 'y';
        }
    }.at;
    if (w.len < 3) return w.len;
    // After the next vowel, the next consonant, or the third letter.
    const wanted = !vowel(w, 1);
    if (!wanted and !vowel(w, 0)) return 3;
    var i: usize = 2;
    while (i < w.len and vowel(w, i) != wanted) : (i += 1) {}
    return @min(i + 1, w.len);
}

/// Takes off what says the number and the gender, so that `libro` and `libros` are one word,
/// and so are `ciudad` and `ciudades`.
fn withoutNumber(buf: []u8, len: usize) usize {
    const rv = @max(@as(usize, 3), regionRV(buf[0..len]));
    return stripLongestInRegion(buf, len, rv, &.{ "os", "as", "es", "o", "a", "e" });
}

fn stemSpanish(buf: []u8, init_len: usize) usize {
    var len = withoutNumber(buf, init_len);
    // `luz` and `luces`.
    if (len >= 3 and buf[len - 1] == 'z') buf[len - 1] = 'c';
    const region = @max(@as(usize, 3), regionR1(buf[0..len]));
    // As they are without their last vowel: the plural and the singular have the same now.
    len = stripLongestInRegion(buf, len, region, &.{ "amient", "imient", "ament", "acion", "iend", "idad", "ment", "ador", "aron", "and", "ant", "abl", "ibl" });
    return len;
}

fn stemPortuguese(buf: []u8, init_len: usize) usize {
    var len = init_len;
    // Plurals that change more than their end: `nacoes`, `animais`, `hoteis`, `homens`.
    if (len >= 5) {
        const word = buf[0..len];
        if (std.mem.endsWith(u8, word, "oes") or std.mem.endsWith(u8, word, "aes")) {
            len = replaceSuffix(buf, len, 3, "ao");
        } else if (std.mem.endsWith(u8, word, "ais")) {
            len = replaceSuffix(buf, len, 3, "al");
        } else if (std.mem.endsWith(u8, word, "eis")) {
            len = replaceSuffix(buf, len, 3, "el");
        } else if (std.mem.endsWith(u8, word, "ens") or std.mem.endsWith(u8, word, "ins") or std.mem.endsWith(u8, word, "ons")) {
            len = replaceSuffix(buf, len, 2, "m");
        }
    }
    len = withoutNumber(buf, len);
    const region = @max(@as(usize, 3), regionR1(buf[0..len]));
    // `nacao` is `naca` by now.
    for (0..2) |_| {
        const cut = stripLongestInRegion(buf, len, region, &.{ "ament", "iment", "idad", "ment", "aca", "and", "end", "ind", "avel", "ivel", "al" });
        if (cut == len) break;
        len = cut;
    }
    return len;
}

fn stemGerman(buf: []u8, init_len: usize) usize {
    var len = init_len;
    const r1 = @max(@as(usize, 3), regionR1(buf[0..len]));
    const stage1 = [_][]const u8{ "keiten", "heiten", "lichen", "ungen", "isch", "lich", "heit", "keit", "ung", "end", "ern", "est", "em", "en", "er", "es", "st", "e", "s" };
    const after1 = stripLongestInRegion(buf, len, r1, &stage1);
    len = after1;
    if (len < init_len and len > r1) {
        const stage2 = [_][]const u8{ "lich", "isch", "heit", "keit", "ung", "ig", "ik" };
        len = stripLongestInRegion(buf, len, r1, &stage2);
    }
    return len;
}

fn stemSpanish1(buf: []u8, init_len: usize) usize {
    var len = init_len;
    const r1 = @max(@as(usize, 3), regionR1(buf[0..len]));
    const stage1 = [_][]const u8{
        "amientos", "imientos", "amiento", "imiento", "aciones", "adores",
        "acion",    "mente",    "idades",  "idad",    "iendo",   "ando",
        "aron",     "ante",     "able",    "ible",    "es",      "os",
        "as",       "s",
    };
    const after1 = stripLongestInRegion(buf, len, r1, &stage1);
    len = after1;
    if (len < init_len and len > r1) {
        const stage2 = [_][]const u8{ "acion", "idad", "ador", "able", "ible", "ante", "al", "a" };
        len = stripLongestInRegion(buf, len, r1, &stage2);
    }
    return len;
}

fn stemPortuguese1(buf: []u8, init_len: usize) usize {
    var len = init_len;
    const r1 = @max(@as(usize, 3), regionR1(buf[0..len]));
    const stage1 = [_][]const u8{
        "amentos", "imentos", "amento", "imento", "acoes", "mente", "idades",
        "idade",   "acao",    "ando",   "endo",   "indo",  "es",    "os",
        "as",      "s",
    };
    const after1 = stripLongestInRegion(buf, len, r1, &stage1);
    len = after1;
    if (len < init_len and len > r1) {
        const stage2 = [_][]const u8{ "acao", "idade", "avel", "ivel", "al", "a" };
        len = stripLongestInRegion(buf, len, r1, &stage2);
    }
    return len;
}

fn stemItalian(buf: []u8, init_len: usize) usize {
    var len = init_len;
    const r1 = @max(@as(usize, 3), regionR1(buf[0..len]));
    const stage1 = [_][]const u8{
        "amenti", "imenti", "amento", "imento", "azioni", "azione", "mente",
        "ando",   "endo",   "are",    "ere",    "ire",    "i",      "e",
        "o",      "a",
    };
    const after1 = stripLongestInRegion(buf, len, r1, &stage1);
    len = after1;
    if (len < init_len and len > r1) {
        const stage2 = [_][]const u8{ "azion", "abil", "ibil", "izz", "al", "e" };
        len = stripLongestInRegion(buf, len, r1, &stage2);
    }
    return len;
}

fn stemDutch(buf: []u8, init_len: usize) usize {
    var len = init_len;
    const r1 = @max(@as(usize, 3), regionR1(buf[0..len]));
    const stage1 = [_][]const u8{ "heden", "elijk", "heid", "lijk", "baar", "ing", "en", "se", "s" };
    const after1 = stripLongestInRegion(buf, len, r1, &stage1);
    len = after1;
    if (len < init_len and len > r1) {
        const stage2 = [_][]const u8{ "elijk", "lijk", "heid", "baar", "ing", "ig" };
        len = stripLongestInRegion(buf, len, r1, &stage2);
    }
    return len;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn stemAlloc(lang: Language, word: []const u8, buf: *[128]u8) []const u8 {
    @memcpy(buf[0..word.len], word);
    const n = stemInPlace(lang, buf, word.len);
    return buf[0..n];
}

test "english Porter2 stemming collapses inflections and derivations" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("run", stemAlloc(.english, "running", &buf));
    try std.testing.expectEqualStrings("run", stemAlloc(.english, "ran", &buf));
    try std.testing.expectEqualStrings("cat", stemAlloc(.english, "cats", &buf));
    try std.testing.expectEqualStrings("shoe", stemAlloc(.english, "shoes", &buf));
    try std.testing.expectEqualStrings("shoe", stemAlloc(.english, "shoe", &buf));
    try std.testing.expectEqualStrings("connect", stemAlloc(.english, "connected", &buf));
    try std.testing.expectEqualStrings("connect", stemAlloc(.english, "connecting", &buf));
    try std.testing.expectEqualStrings("connect", stemAlloc(.english, "connection", &buf));
    try std.testing.expectEqualStrings("studi", stemAlloc(.english, "studies", &buf));
    try std.testing.expectEqualStrings("studi", stemAlloc(.english, "studying", &buf));
    try std.testing.expectEqualStrings("sky", stemAlloc(.english, "skies", &buf));
    try std.testing.expectEqualStrings("news", stemAlloc(.english, "news", &buf));
    // Numbers / SKU tokens pass through unchanged.
    try std.testing.expectEqualStrings("sku42", stemAlloc(.english, "sku42", &buf));
    // Porter2 exception2 words must stay invariant after Step 1a plural stripping.
    try std.testing.expectEqualStrings("proceed", stemAlloc(.english, "proceeds", &buf));
    try std.testing.expectEqualStrings("exceed", stemAlloc(.english, "exceeds", &buf));
    try std.testing.expectEqualStrings("succeed", stemAlloc(.english, "succeeds", &buf));
    try std.testing.expectEqualStrings("inning", stemAlloc(.english, "innings", &buf));
    try std.testing.expectEqualStrings("earring", stemAlloc(.english, "earrings", &buf));
}

test "the plural of a word is cut to the same as the word" {
    const pairs = [_]struct { Language, []const u8, []const u8 }{
        .{ .spanish, "libro", "libros" },     .{ .spanish, "casa", "casas" },          .{ .spanish, "ciudad", "ciudades" },
        .{ .spanish, "luz", "luces" },        .{ .spanish, "clase", "clases" },        .{ .spanish, "hombre", "hombres" },
        .{ .spanish, "posible", "posibles" }, .{ .spanish, "autobus", "autobuses" },   .{ .spanish, "ingles", "ingleses" },
        .{ .spanish, "final", "finales" },    .{ .spanish, "nacion", "naciones" },     .{ .spanish, "pais", "paises" },
        .{ .spanish, "mes", "meses" },        .{ .spanish, "estacion", "estaciones" }, .{ .portuguese, "livro", "livros" },
        .{ .portuguese, "casa", "casas" },    .{ .portuguese, "nacao", "nacoes" },     .{ .portuguese, "animal", "animais" },
        .{ .portuguese, "hotel", "hoteis" },  .{ .portuguese, "homem", "homens" },     .{ .portuguese, "flor", "flores" },
        .{ .portuguese, "luz", "luzes" },     .{ .portuguese, "cidade", "cidades" },   .{ .french, "cheval", "chevaux" },
        .{ .french, "bateau", "bateaux" },    .{ .french, "journal", "journaux" },     .{ .french, "maison", "maisons" },
        .{ .italian, "libro", "libri" },      .{ .italian, "casa", "case" },           .{ .german, "haus", "hauser" },
    };
    for (pairs) |pair| {
        var one: [128]u8 = undefined;
        var many: [128]u8 = undefined;
        try std.testing.expectEqualStrings(stemAlloc(pair[0], pair[1], &one), stemAlloc(pair[0], pair[2], &many));
    }
    // Words that only look alike stay apart, and indexes from before keep their rules.
    var one: [128]u8 = undefined;
    var other: [128]u8 = undefined;
    try std.testing.expect(!std.mem.eql(u8, stemAlloc(.portuguese, "mais", &one), stemAlloc(.portuguese, "mal", &other)));
    try std.testing.expectEqualStrings("libro", stemAlloc(.spanish_1, "libro", &one));
    try std.testing.expectEqualStrings("libr", stemAlloc(.spanish_1, "libros", &one));
    try std.testing.expectEqual(4, @backingInt(Language.spanish_1));
    try std.testing.expectEqual(Language.spanish, Language.parse("es-MX").?);
}

test "european languages stem common inflections and parse ISO codes" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqual(Language.english, Language.parse("en").?);
    try std.testing.expectEqual(Language.french, Language.parse("FR").?);
    try std.testing.expectEqual(Language.german, Language.parse("german").?);
    try std.testing.expectEqual(Language.none, Language.parse("").?);

    try std.testing.expectEqualStrings("cherch", stemAlloc(.french, "chercher", &buf));
    try std.testing.expectEqualStrings("cherch", stemAlloc(.french, "cherchez", &buf));
    try std.testing.expectEqualStrings("cherch", stemAlloc(.french_1, "cherchons", &buf));
    // `ons` ends more nouns than verbs in what is searched: as Snowball has it, the `s` goes.
    try std.testing.expectEqualStrings("cherchon", stemAlloc(.french, "cherchons", &buf));
    try std.testing.expectEqualStrings("lauf", stemAlloc(.german, "laufen", &buf));
    try std.testing.expectEqualStrings("lauf", stemAlloc(.german, "laufend", &buf));
    try std.testing.expectEqualStrings("busc", stemAlloc(.spanish, "buscando", &buf));
    try std.testing.expectEqualStrings("livr", stemAlloc(.portuguese, "livros", &buf));
    try std.testing.expectEqualStrings("parl", stemAlloc(.italian, "parlando", &buf));
    try std.testing.expectEqualStrings("werk", stemAlloc(.dutch, "werking", &buf));

    // Multi-pass compound derivational + inflectional suffixes collapse cleanly.
    try std.testing.expectEqualStrings("freund", stemAlloc(.german, "freundlichkeiten", &buf));
    try std.testing.expectEqualStrings("freund", stemAlloc(.german, "freundlichkeit", &buf));
    try std.testing.expectEqualStrings("freund", stemAlloc(.german, "freundlich", &buf));
    try std.testing.expectEqualStrings("vriend", stemAlloc(.dutch, "vriendelijkheden", &buf));
    try std.testing.expectEqualStrings("vriend", stemAlloc(.dutch, "vriendelijkheid", &buf));
    try std.testing.expectEqualStrings("national", stemAlloc(.french, "nationalisations", &buf));
    try std.testing.expectEqualStrings("rapid", stemAlloc(.spanish, "rapidamente", &buf));
    try std.testing.expectEqualStrings("nacion", stemAlloc(.portuguese, "nacionalidades", &buf));
    try std.testing.expectEqualStrings("veloc", stemAlloc(.italian, "velocemente", &buf));
}
