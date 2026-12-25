//! Where a request came from, and where a key may be used from: the addresses and the web
//! origins a key is limited to, and which of the addresses a request names is to be believed.
const std = @import("std");

/// An address. One of IPv4 is kept as the IPv6 address that stands for it, `::ffff:a.b.c.d`,
/// so that both ways of writing it are one.
pub const Ip = struct {
    bytes: [16]u8,

    const v4_prefix = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };

    pub fn v4(octets: [4]u8) Ip {
        return .{ .bytes = v4_prefix ++ octets };
    }

    fn isV4(self: Ip) bool {
        return std.mem.eql(u8, self.bytes[0..12], &v4_prefix);
    }

    pub fn parse(text: []const u8) ?Ip {
        if (std.mem.indexOfScalar(u8, text, ':') == null) {
            const found = std.Io.net.Ip4Address.parse(text, 0) catch return null;
            return v4(found.bytes);
        }
        // Names an interface of this machine and not a place requests come from.
        if (std.mem.indexOfScalar(u8, text, '%') != null) return null;
        const found = std.Io.net.Ip6Address.parse(text, 0) catch return null;
        return .{ .bytes = found.bytes };
    }

    /// As proxies write it, some with the port: `1.2.3.4:5678`, `[2001:db8::1]:5678`.
    fn parseHop(text: []const u8) ?Ip {
        if (text.len > 0 and text[0] == '[') {
            const end = std.mem.indexOfScalar(u8, text, ']') orelse return null;
            return parse(text[1..end]);
        }
        if (std.mem.count(u8, text, ":") == 1) return parse(text[0..std.mem.indexOfScalar(u8, text, ':').?]);
        return parse(text);
    }

    pub fn format(self: Ip, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.isV4()) return w.print("{d}.{d}.{d}.{d}", .{ self.bytes[12], self.bytes[13], self.bytes[14], self.bytes[15] });
        for (0..8) |at| {
            if (at > 0) try w.writeByte(':');
            try w.print("{x}", .{std.mem.readInt(u16, self.bytes[at * 2 ..][0..2], .big)});
        }
    }
};

/// Whether an address is in one of the ranges, written `10.0.0.0/8, 2001:db8::/32, 192.0.2.7`.
pub fn inRanges(ranges: []const u8, ip: Ip) bool {
    var parts = std.mem.tokenizeAny(u8, ranges, ", ");
    while (parts.next()) |part| {
        const range = Range.parse(part) orelse continue;
        if (range.holds(ip)) return true;
    }
    return false;
}

pub const Range = struct {
    base: Ip,
    /// How many of its first bits an address has to have.
    bits: u8,

    pub fn parse(text: []const u8) ?Range {
        const slash = std.mem.indexOfScalar(u8, text, '/') orelse return .{ .base = Ip.parse(text) orelse return null, .bits = 128 };
        const base = Ip.parse(text[0..slash]) orelse return null;
        const digits = text[slash + 1 ..];
        for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
        const bits = std.fmt.parseInt(u8, digits, 10) catch return null;
        const short = std.mem.indexOfScalar(u8, text[0..slash], ':') == null;
        if (bits > @as(u8, if (short) 32 else 128)) return null;
        return .{ .base = base, .bits = if (short) bits + 96 else bits };
    }

    fn holds(self: Range, ip: Ip) bool {
        const whole = self.bits / 8;
        if (!std.mem.eql(u8, self.base.bytes[0..whole], ip.bytes[0..whole])) return false;
        const left: u3 = @intCast(self.bits % 8);
        if (left == 0) return true;
        const mask = ~(@as(u8, 0xff) >> left);
        return (self.base.bytes[whole] ^ ip.bytes[whole]) & mask == 0;
    }
};

/// The address a request came from. `peer` is who opened the connection, and is it unless it
/// is one of `proxies`, the ranges the operator says are its own: then it is who that proxy
/// says it had the request from, in `X-Forwarded-For`, and so on for as long as that is a
/// proxy too. What anyone else says of it is not listened to, so what a client writes in the
/// header itself is worth nothing. Null when a proxy says something that is no address.
pub fn client(peer: Ip, proxies: []const u8, headers: anytype) ?Ip {
    var at = peer;
    var left = headers.len;
    while (left > 0) {
        left -= 1;
        if (!std.ascii.eqlIgnoreCase(headers[left].name, "X-Forwarded-For")) continue;
        // The last is what the nearest proxy added.
        var hops = std.mem.splitBackwardsScalar(u8, headers[left].value, ',');
        while (hops.next()) |raw| {
            if (!inRanges(proxies, at)) return at;
            const hop = std.mem.trim(u8, raw, " \t");
            if (hop.len == 0) continue;
            at = Ip.parseHop(hop) orelse return null;
        }
    }
    return at;
}

/// Whether text is an origin a key can be limited to: `https://app.example.com`, with a port
/// if it is not the usual one, or `https://*.example.com` for all that is under a domain.
pub fn validOrigin(text: []const u8) bool {
    if (text.len > 255) return false;
    const start = for ([_][]const u8{ "https://", "http://" }) |scheme| {
        if (std.ascii.startsWithIgnoreCase(text, scheme)) break scheme.len;
    } else return false;
    var host = text[start..];
    if (std.mem.startsWith(u8, host, "*.")) {
        host = host[2..];
        if (std.mem.indexOfScalar(u8, host, '.') == null) return false;
    }
    if (host.len == 0 or host[0] == '.' or host[0] == ':') return false;
    for (host) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "-._:[]", byte) == null) return false;
    return true;
}

/// Whether the origin a browser says a page is of is one of those listed.
pub fn inOrigins(origins: []const u8, origin: []const u8) bool {
    var parts = std.mem.tokenizeScalar(u8, origins, ',');
    while (parts.next()) |part| {
        const star = std.mem.indexOf(u8, part, "://*.") orelse {
            if (std.ascii.eqlIgnoreCase(part, origin)) return true;
            continue;
        };
        const scheme = part[0 .. star + 3];
        const under = part[star + 4 ..];
        if (origin.len <= scheme.len + under.len) continue;
        if (!std.ascii.startsWithIgnoreCase(origin, scheme) or !std.ascii.endsWithIgnoreCase(origin, under)) continue;
        const label = origin[scheme.len .. origin.len - under.len];
        if (std.mem.indexOfAny(u8, label, "/@:?#") == null) return true;
    }
    return false;
}

/// Where a key may be used from, both with commas between. With none it is anywhere.
pub const Limits = struct {
    origins: []const u8 = "",
    ips: []const u8 = "",

    /// What a request for a key asks for; null when something in it is no origin or range.
    pub fn of(arena: std.mem.Allocator, origins: []const []const u8, ips: []const []const u8) error{OutOfMemory}!?Limits {
        if (origins.len > most or ips.len > most) return null;
        for (origins) |one| if (!validOrigin(one)) return null;
        for (ips) |one| if (Range.parse(one) == null) return null;
        return .{ .origins = try std.mem.join(arena, ",", origins), .ips = try std.mem.join(arena, ",", ips) };
    }

    const most = 100;

    pub fn dupe(self: Limits, arena: std.mem.Allocator) !Limits {
        return .{ .origins = try arena.dupe(u8, self.origins), .ips = try arena.dupe(u8, self.ips) };
    }

    /// Whether a key so limited may make, see or change one that is limited as `other` is:
    /// only of its own limits, or anyone who has it could make one that has none.
    pub fn covers(self: Limits, other: Limits) bool {
        return (self.origins.len == 0 or std.mem.eql(u8, self.origins, other.origins)) and
            (self.ips.len == 0 or std.mem.eql(u8, self.ips, other.ips));
    }

    /// The limits of a key made by one so limited: its own, where the new one has none.
    pub fn given(self: Limits, other: Limits) Limits {
        return .{
            .origins = if (other.origins.len > 0) other.origins else self.origins,
            .ips = if (other.ips.len > 0) other.ips else self.ips,
        };
    }
};

const testing = std.testing;

test "addresses and the ranges they are in" {
    const in = struct {
        fn in(ranges: []const u8, ip: []const u8) !bool {
            return inRanges(ranges, Ip.parse(ip) orelse return error.NoAddress);
        }
    }.in;
    try testing.expect(try in("10.0.0.0/8", "10.255.0.1") and !try in("10.0.0.0/8", "11.0.0.1"));
    try testing.expect(try in("192.0.2.7", "192.0.2.7") and !try in("192.0.2.7", "192.0.2.8"));
    try testing.expect(try in("192.0.2.4/30", "192.0.2.7") and !try in("192.0.2.4/30", "192.0.2.8"));
    try testing.expect(try in("0.0.0.0/0", "1.2.3.4") and !try in("0.0.0.0/0", "2001:db8::1"));
    try testing.expect(try in("2001:db8::/33", "2001:db8:7fff::1") and !try in("2001:db8::/33", "2001:db8:8000::1"));
    try testing.expect(try in("1.1.1.1, 2001:db8::1", "2001:0db8:0:0::1"));
    // One address, whichever way it is written.
    try testing.expect(try in("192.0.2.0/24", "::ffff:192.0.2.9") and try in("::ffff:192.0.2.0/120", "192.0.2.9"));
    try testing.expect(!try in("", "1.2.3.4"));
    for ([_][]const u8{ "", "1.2.3", "1.2.3.4/33", "1.2.3.4/", "1.2.3.4/+8", "1.2.3.4/-1", "::1/129", "a.example", "1.2.3.4/8/8", "fe80::1%en0", "1.2.3.4 " }) |text| {
        try testing.expect(Range.parse(text) == null);
    }
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("192.0.2.9", try std.fmt.bufPrint(&buf, "{f}", .{Ip.parse("::ffff:192.0.2.9").?}));
    try testing.expectEqualStrings("2001:db8:0:0:0:0:0:1", try std.fmt.bufPrint(&buf, "{f}", .{Ip.parse("2001:db8::1").?}));
}

test "who sent a request is who the operator's own proxies say, and nobody else" {
    const Header = struct { name: []const u8, value: []const u8 };
    const Case = struct { peer: []const u8, proxies: []const u8, headers: []const Header, want: ?[]const u8 };
    const ff = "X-Forwarded-For";
    for ([_]Case{
        // No proxy is named, or it is not one of them: the header is the client's own.
        .{ .peer = "127.0.0.1", .proxies = "", .headers = &.{.{ .name = ff, .value = "1.1.1.1" }}, .want = "127.0.0.1" },
        .{ .peer = "9.9.9.9", .proxies = "127.0.0.1", .headers = &.{.{ .name = ff, .value = "1.1.1.1" }}, .want = "9.9.9.9" },
        .{ .peer = "127.0.0.1", .proxies = "127.0.0.1", .headers = &.{.{ .name = "x-forwarded-for", .value = "1.1.1.1" }}, .want = "1.1.1.1" },
        // What the client had put there before the proxy added to it.
        .{ .peer = "127.0.0.1", .proxies = "127.0.0.1", .headers = &.{.{ .name = ff, .value = "1.1.1.1, 2.2.2.2" }}, .want = "2.2.2.2" },
        .{ .peer = "127.0.0.1", .proxies = "127.0.0.1", .headers = &.{ .{ .name = ff, .value = "1.1.1.1" }, .{ .name = "Host", .value = "3.3.3.3" }, .{ .name = ff, .value = "2.2.2.2" } }, .want = "2.2.2.2" },
        .{ .peer = "127.0.0.1", .proxies = "127.0.0.1", .headers = &.{.{ .name = ff, .value = "nonsense, 2.2.2.2" }}, .want = "2.2.2.2" },
        // Through two of them.
        .{ .peer = "127.0.0.1", .proxies = "127.0.0.1,10.0.0.0/8", .headers = &.{.{ .name = ff, .value = "1.1.1.1, 2.2.2.2, 10.1.2.3" }}, .want = "2.2.2.2" },
        .{ .peer = "127.0.0.1", .proxies = "127.0.0.1,10.0.0.0/8", .headers = &.{ .{ .name = ff, .value = "2.2.2.2" }, .{ .name = ff, .value = "10.1.2.3" } }, .want = "2.2.2.2" },
        // With a port, and of IPv6.
        .{ .peer = "127.0.0.1", .proxies = "127.0.0.1", .headers = &.{.{ .name = ff, .value = "2.2.2.2:8080" }}, .want = "2.2.2.2" },
        .{ .peer = "127.0.0.1", .proxies = "127.0.0.1", .headers = &.{.{ .name = ff, .value = "[2001:db8::1]:8080" }}, .want = "2001:db8::1" },
        .{ .peer = "127.0.0.1", .proxies = "127.0.0.1", .headers = &.{.{ .name = ff, .value = "2001:db8::1" }}, .want = "2001:db8::1" },
        // A proxy that does not know, and one that adds nothing.
        .{ .peer = "127.0.0.1", .proxies = "127.0.0.1", .headers = &.{.{ .name = ff, .value = "1.1.1.1, unknown" }}, .want = null },
        .{ .peer = "127.0.0.1", .proxies = "127.0.0.1", .headers = &.{.{ .name = "X-Real-IP", .value = "1.1.1.1" }}, .want = "127.0.0.1" },
    }) |case| {
        const got = client(Ip.parse(case.peer).?, case.proxies, case.headers);
        try testing.expectEqual(if (case.want) |want| Ip.parse(want) else null, got);
    }
}

test "origins" {
    const list = "https://app.example.com,https://*.shop.example,http://localhost:3000";
    for ([_][]const u8{ "https://app.example.com", "HTTPS://App.example.com", "https://a.shop.example", "https://a.b.shop.example", "http://localhost:3000" }) |one| {
        try testing.expect(inOrigins(list, one));
    }
    for ([_][]const u8{ "", "null", "http://app.example.com", "https://app.example.com:8443", "https://app.example.com.evil.example", "https://shop.example", "https://.shop.example", "https://evilshop.example", "https://evil.example/.shop.example", "https://evil.example:1.shop.example", "http://localhost" }) |one| {
        try testing.expect(!inOrigins(list, one));
    }
    for ([_][]const u8{ "https://app.example.com", "http://127.0.0.1:80", "https://*.example.com", "http://[::1]:3000" }) |one| try testing.expect(validOrigin(one));
    for ([_][]const u8{ "", "*", "null", "https://", "https://*", "https://*.com", "https://a.*.com", "https://a.com/", "https://a.com,https://b.com", "ftp://a.com", "https://u@a.com", "https://a b.com", "app.example.com" }) |one| {
        try testing.expect(!validOrigin(one));
    }
}

test "a key's limits, and those of the keys it makes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expect(try Limits.of(a, &.{"https://a.example/x"}, &.{}) == null);
    try testing.expect(try Limits.of(a, &.{}, &.{ "1.2.3.4", "here" }) == null);
    const own = (try Limits.of(a, &.{}, &.{ "1.2.3.4", "10.0.0.0/8" })).?;
    try testing.expectEqualStrings("1.2.3.4,10.0.0.0/8", own.ips);
    const none = Limits{};
    try testing.expect(none.covers(own) and own.covers(own) and !own.covers(none));
    try testing.expect(own.covers(own.given(none)) and !own.covers(own.given(.{ .ips = "0.0.0.0/0" })));
    try testing.expect(own.covers(own.given(.{ .origins = "https://a.example" })));
}
