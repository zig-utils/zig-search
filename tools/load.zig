//! Asks a running server so many searches a second and says how long the answers took.
//!
//!     zig build load -- <port> <collection> <queries.txt> [--key <key>] [--rps 1000] [--seconds 20]
//!         [--connections 32] [--host 127.0.0.1] [--params "&limit=10"] [--namespace <name>]
//!
//! Every connection has its own thread and its own timetable, and a search is timed from when
//! it was due to be sent, not from when it was: a server that falls behind is charged for the
//! wait it caused, and cannot look fast by answering late.
const std = @import("std");
const http = @import("http");

const Shared = struct {
    address: http.Address,
    requests: []const []const u8,
    start_ns: u64,
    end_ns: u64,
    /// Nanoseconds between two searches on one connection.
    gap_ns: u64,
};

const Worker = struct {
    shared: *const Shared,
    index: usize,
    count: usize,
    took: []u64 = &.{},
    /// The same, from when each was in fact sent.
    after_sent: []u64 = &.{},
    done: usize = 0,
    failed: usize = 0,
    not_ok: usize = 0,
    from_cache: usize = 0,
    behind: usize = 0,
    connect_failed: bool = false,

    fn run(self: *Worker) void {
        const shared = self.shared;
        const stream = http.io.Stream.connect(shared.address) catch {
            self.connect_failed = true;
            return;
        };
        defer stream.close();
        var buf: [512 * 1024]u8 = undefined;
        // Connections start one after another, spread over one gap.
        var due = shared.start_ns + shared.gap_ns * self.index / self.count;
        var n: usize = self.index;
        while (due < shared.end_ns and self.done < self.took.len) : (due += shared.gap_ns) {
            const now = http.io.monotonicNs();
            if (now < due) {
                // Sleeps wake late by as much as a millisecond or more, so the last of the
                // wait is spent looking at the clock.
                const spin_ns = 1 * std.time.ns_per_ms;
                if (due - now > spin_ns) {
                    const sleep_ms = (due - now - spin_ns) / std.time.ns_per_ms;
                    if (sleep_ms > 0) http.io.sleepMs(@intCast(@min(sleep_ms, 999)));
                }
                while (http.io.monotonicNs() < due) std.atomic.spinLoopHint();
            } else if (now - due > shared.gap_ns) self.behind += 1;
            const request = shared.requests[n % shared.requests.len];
            n += self.count;
            const sent = http.io.monotonicNs();
            stream.writeAll(request) catch {
                self.failed += 1;
                return;
            };
            const answer = readAnswer(stream, &buf) catch {
                self.failed += 1;
                return;
            };
            const answered = http.io.monotonicNs();
            self.took[self.done] = answered - due;
            self.after_sent[self.done] = answered - sent;
            self.done += 1;
            if (!std.mem.startsWith(u8, answer, "HTTP/1.1 200")) self.not_ok += 1;
            const head_slice = answer[0..@min(answer.len, 512)];
            if (indexOfIgnoreCase(head_slice, "x-cache: hit") != null) self.from_cache += 1;
        }
    }
};

fn indexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or haystack.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn readAnswer(stream: http.io.Stream, buf: []u8) ![]const u8 {
    var len: usize = 0;
    while (true) {
        if (len == buf.len) return error.AnswerTooLarge;
        const n = try stream.read(buf[len..]);
        if (n == 0) return error.EndOfStream;
        len += n;
        const head_end = std.mem.indexOf(u8, buf[0..len], "\r\n\r\n") orelse continue;
        const at = indexOfIgnoreCase(buf[0..head_end], "content-length:") orelse return error.NoLength;
        const line_end = std.mem.indexOfScalarPos(u8, buf[0..head_end], at, '\r') orelse head_end;
        const val = std.mem.trim(u8, buf[at + 15 .. line_end], " \t");
        const length = try std.fmt.parseInt(usize, val, 10);
        const total = head_end + 4 + length;
        if (total > buf.len) return error.AnswerTooLarge;
        if (len >= total) return buf[0..total];
    }
}

fn encode(arena: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.') {
            try out.append(arena, byte);
        } else {
            try out.print(arena, "%{X:0>2}", .{byte});
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var plain: [3][]const u8 = undefined;
    var plain_count: usize = 0;
    var key: []const u8 = init.environ_map.get("ZIG_SEARCH_ADMIN_KEY") orelse "";
    var namespace: ?[]const u8 = null;
    var params: []const u8 = "";
    var rps: u64 = 1000;
    var seconds: u64 = 20;
    var connections: usize = 32;
    var ip: [4]u8 = .{ 127, 0, 0, 1 };
    var at: usize = 1;
    while (at < args.len) : (at += 1) {
        var arg: []const u8 = args[at];
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (plain_count == plain.len) return error.Usage;
            plain[plain_count] = arg;
            plain_count += 1;
            continue;
        }
        var value: []const u8 = undefined;
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
            value = arg[eq + 1 ..];
            arg = arg[0..eq];
        } else {
            at += 1;
            if (at == args.len) return error.Usage;
            value = args[at];
        }
        if (std.mem.eql(u8, arg, "--key")) {
            key = value;
        } else if (std.mem.eql(u8, arg, "--namespace")) {
            namespace = value;
        } else if (std.mem.eql(u8, arg, "--params")) {
            params = value;
        } else if (std.mem.eql(u8, arg, "--rps")) {
            rps = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, arg, "--seconds")) {
            seconds = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, arg, "--connections")) {
            connections = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--host")) {
            if (std.ascii.eqlIgnoreCase(value, "localhost") or std.mem.eql(u8, value, "::1")) {
                ip = .{ 127, 0, 0, 1 };
            } else {
                var parts = std.mem.splitScalar(u8, value, '.');
                for (&ip) |*octet| octet.* = try std.fmt.parseInt(u8, parts.next() orelse return error.Usage, 10);
                if (parts.next() != null) return error.Usage;
            }
        } else return error.Usage;
    }
    if (plain_count != 3 or rps == 0 or connections == 0 or seconds == 0) {
        std.debug.print("usage: load <port> <collection> <queries.txt> [--key <key>] [--rps 1000] [--seconds 20] [--connections 32] [--host 127.0.0.1] [--params \"&limit=10\"] [--namespace <name>]\n", .{});
        std.process.exit(2);
    }
    const port = try std.fmt.parseInt(u16, plain[0], 10);
    const queries = try std.Io.Dir.cwd().readFileAlloc(init.io, plain[2], arena, .unlimited);

    var requests: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, queries, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var request: std.ArrayList(u8) = .empty;
        try request.print(arena, "GET /v1/collections/{s}/search?q=", .{plain[1]});
        try encode(arena, &request, line);
        try request.print(arena, "{s} HTTP/1.1\r\nHost: load\r\nAuthorization: Bearer {s}\r\n", .{ params, key });
        if (namespace) |name| try request.print(arena, "X-Namespace: {s}\r\n", .{name});
        try request.appendSlice(arena, "\r\n");
        try requests.append(arena, request.items);
    }
    if (requests.items.len == 0) return error.NoQueries;

    const start = http.io.monotonicNs() + 200 * std.time.ns_per_ms;
    const shared = Shared{
        .address = .{ .ip = ip, .port = port },
        .requests = requests.items,
        .start_ns = start,
        .end_ns = start + seconds * std.time.ns_per_s,
        .gap_ns = std.time.ns_per_s * connections / rps,
    };
    const workers = try arena.alloc(Worker, connections);
    const threads = try arena.alloc(std.Thread, connections);
    const each = seconds * rps / connections + 2;
    for (workers, 0..) |*worker, index| worker.* = .{ .shared = &shared, .index = index, .count = connections, .took = try arena.alloc(u64, each), .after_sent = try arena.alloc(u64, each) };
    for (workers, threads) |*worker, *thread| thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
    for (threads) |thread| thread.join();
    const elapsed = http.io.monotonicNs() - start;

    var all: std.ArrayList(u64) = .empty;
    var sent: std.ArrayList(u64) = .empty;
    var failed: usize = 0;
    var not_ok: usize = 0;
    var from_cache: usize = 0;
    var behind: usize = 0;
    var no_connection: usize = 0;
    for (workers) |*worker| {
        try all.appendSlice(arena, worker.took[0..worker.done]);
        try sent.appendSlice(arena, worker.after_sent[0..worker.done]);
        failed += worker.failed;
        not_ok += worker.not_ok;
        from_cache += worker.from_cache;
        behind += worker.behind;
        no_connection += @intFromBool(worker.connect_failed);
    }
    std.mem.sort(u64, all.items, {}, std.sort.asc(u64));
    std.mem.sort(u64, sent.items, {}, std.sort.asc(u64));
    const n = all.items.len;
    var buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    if (n == 0) {
        try out.print("no answers: {d} connections failed\n", .{no_connection});
        try out.flush();
        std.process.exit(1);
    }
    var sum: u64 = 0;
    for (all.items) |took| sum += took;
    const ms = struct {
        fn of(ns: u64) f64 {
            return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
        }
    }.of;
    try out.print("asked for {d} a second over {d} connections for {d} s\n", .{ rps, connections, seconds });
    try out.print("answered {d} ({d:.0} a second), {d} from what the server kept\n", .{ n, @as(f64, @floatFromInt(n)) * std.time.ns_per_s / @as(f64, @floatFromInt(elapsed)), from_cache });
    try out.print("not 200: {d}   broken connections: {d}   not connected: {d}   sent late: {d}\n", .{ not_ok, failed, no_connection, behind });
    try out.print("ms from when due: mean {d:.3}  p50 {d:.3}  p95 {d:.3}  p99 {d:.3}  p99.9 {d:.3}  max {d:.3}\n", .{
        ms(sum / n), ms(all.items[n / 2]), ms(all.items[n * 95 / 100]), ms(all.items[n * 99 / 100]), ms(all.items[@min(n - 1, n * 999 / 1000)]), ms(all.items[n - 1]),
    });
    // The same from when each was sent: this leaves out what a late send cost, so it flatters a
    // server that is behind, and says what the server took when it is not.
    try out.print("ms from when sent: p50 {d:.3}  p95 {d:.3}  p99 {d:.3}  p99.9 {d:.3}  max {d:.3}\n", .{
        ms(sent.items[n / 2]), ms(sent.items[n * 95 / 100]), ms(sent.items[n * 99 / 100]), ms(sent.items[@min(n - 1, n * 999 / 1000)]), ms(sent.items[n - 1]),
    });
    try out.flush();
    if (not_ok + failed + no_connection > 0) std.process.exit(1);
}
