//! The zig-search command line.
//!
//!     zig-search version
//!     zig-search index <documents.jsonl> <segment> <field[,field...]> [column:kind[,...]]
//!     zig-search search <segment> <query> [limit] [typos] [options]
//!     zig-search bench <segment> <queries.txt> [limit] [typos] [--filter <filter>]
//!
//!     zig-search create <collection> <field[,field...]> [column:kind[,...]] [--id <key>]
//!         [--split punctuation|whitespace] [--separators <chars>] [--symbols <chars>]
//!     zig-search put <collection> <documents.jsonl> [--batch <n>] [--flush <n>] [--no-sync]
//!     zig-search serve <directory> [--port 8108] [--host 127.0.0.1] [--threads <n>]
//!     zig-search scope [--filter <filter>] [--collections <names>] [--expires-in <seconds>]
//!     zig-search delete <collection> <id>...
//!     zig-search get <collection> <id>
//!     zig-search optimize <collection>
//!     zig-search stats <collection>
//!
//! A segment is one file, written once. A collection is a directory that documents can be put
//! into and removed from while it is searched; `search` and `bench` take either.
//!
//! `index` reads one JSON object per line and writes a segment that indexes the named fields
//! as text. Documents are returned in the order they were read, so put the best ones first.
//! Columns are what filters, sorting, facets and grouping read: each is a key of the documents
//! and a kind, one of `int`, `float`, `keyword` and `geo` (an array of latitude and longitude).
const std = @import("std");
const builtin = @import("builtin");
const search = @import("search");
const cpu = search.cpu;
const http = @import("http");
const server = @import("server.zig");
const whence = @import("whence.zig");

/// Whether this system has a `serve`. The HTTP layer waits for sockets with epoll or kqueue as
/// Linux and macOS have them; on other systems every other command works.
const can_serve = builtin.os.tag == .linux or builtin.os.tag.isDarwin();

test {
    if (can_serve) _ = server;
    _ = whence;
}

const usage =
    \\usage:
    \\  zig-search version
    \\  zig-search index <documents.jsonl> <segment> <field[,field...]> [column:kind[,...]]
    \\  zig-search search <segment> <query> [limit] [typos] [options]
    \\  zig-search bench <segment> <queries.txt> [limit] [typos] [--filter <filter>]
    \\
    \\  zig-search create <collection> <field[,field...]> [column:kind[,...]] [--id <key>]
    \\      [--split punctuation|whitespace] [--separators <chars>] [--symbols <chars>] [--stem <lang>] [--cjk-bigrams]
    \\  zig-search put <collection> <documents.jsonl> [--batch <n>] [--flush <n>] [--no-sync]
    \\  zig-search serve <directory> [--port 8108] [--host 127.0.0.1] [--threads <n>] [--cache-mb 64]
    \\      [--timeout-ms 1000] [--cors-origins <origins>] [--slow-query-ms <ms>] [--no-sync] [--check]
    \\      [--admin-port <port>] [--admin-host 127.0.0.1] [--trusted-proxies <addresses>]
    \\      with an admin port, the other one no longer takes the admin key, nor answers what is about
    \\      the node or its keys: it can be given to a proxy. Of the proxies named, as addresses or
    \\      ranges with commas between, X-Forwarded-For is believed
    \\      env: ZIG_SEARCH_ADMIN_KEY (required), ZIG_SEARCH_PORT, ZIG_SEARCH_HOST, ZIG_SEARCH_THREADS,
    \\           ZIG_SEARCH_CACHE_MB, ZIG_SEARCH_TIMEOUT_MS, ZIG_SEARCH_CORS_ORIGINS, ZIG_SEARCH_SLOW_QUERY_MS,
    \\           ZIG_SEARCH_ADMIN_PORT, ZIG_SEARCH_ADMIN_HOST, ZIG_SEARCH_TRUSTED_PROXIES
    \\  zig-search scope [--filter <filter>] [--collections <names>] [--expires-in <seconds>]
    \\      a scoped key of the search key in ZIG_SEARCH_KEY, made without asking the node
    \\  zig-search delete <collection> [--no-sync] [--] <id>...
    \\  zig-search get <collection> <id>
    \\  zig-search optimize <collection> [--no-sync]
    \\  zig-search stats <collection>
    \\  zig-search inspect <collection>
    \\  zig-search verify <collection>
    \\  zig-search export <collection>
    \\  zig-search snapshot <collection> <dest>
    \\  zig-search restore <snapshot> <dest>
    \\
    \\search and bench take a segment file or a collection directory.
    \\
    \\kinds of column: int, float, keyword, geo
    \\
    \\options for create / index:
    \\  --vector <name:dims[:metric[:quant]]>  repeatable (e.g. emb:384:cosine:int8)
    \\  --id <key>            --split punctuation|whitespace  --stem <lang>  --cjk-bigrams
    \\  --memory-mb <n>       index only: what the segment may take in memory before it is built in
    \\                        parts and merged, 512 by default
    \\
    \\options for search:
    \\  --filter <filter>     country = dk AND rank >= 3, kind IN [a, b], postcode EXISTS,
    \\                        tags STARTS WITH eu, tags CONTAINS pro,
    \\                        geo_radius(column, lat, lng, metres), geo_box(...), geo_polygon(...)
    \\  --sort <sort[,...]>   relevance, a column, -column for largest first,
    \\                        or column@lat:lng for nearest first
    \\  --facet <column[,...]>
    \\  --group <column>      with --group-limit <n>, 1 by default
    \\  --offset <n>          --bm25  --explain  --json  --infix off|always|fallback  --repeat <n>
    \\
;

/// What came after the command: the plain arguments in order, and the value of each option.
const Args = struct {
    plain: []const []const u8 = &.{},
    count: usize = 0,
    filter: ?[]const u8 = null,
    sort: ?[]const u8 = null,
    facet: ?[]const u8 = null,
    group: ?[]const u8 = null,
    group_limit: usize = 1,
    offset: usize = 0,
    repeat: usize = 1,
    bm25: bool = false,
    json_out: bool = false,
    explain: bool = false,
    infix: search.segment.Infix = .off,
    vectors: []const search.vector.Spec = &.{},
    id: []const u8 = "id",
    text: search.analysis.Config = .{},
    batch: usize = 1000,
    sync: bool = true,
    background: bool = true,
    flush: usize = (search.collection.Options{}).flush_docs,
    memory: usize = (search.bulk.Options{}).memory,

    fn parse(arena: std.mem.Allocator, args: []const []const u8) !Args {
        var self = Args{};
        var plain_list: std.ArrayList([]const u8) = .empty;
        var vec_list: std.ArrayList(search.vector.Spec) = .empty;
        var positional_only = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (!positional_only and std.mem.eql(u8, arg, "--")) {
                positional_only = true;
                continue;
            }
            if (positional_only or !std.mem.startsWith(u8, arg, "--")) {
                try plain_list.append(arena, arg);
                continue;
            }
            if (std.mem.eql(u8, arg, "--no-sync")) {
                self.sync = false;
                continue;
            }
            if (std.mem.eql(u8, arg, "--no-background")) {
                self.background = false;
                continue;
            }
            if (std.mem.eql(u8, arg, "--cjk-bigrams")) {
                self.text.cjk_bigrams = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--bm25")) {
                self.bm25 = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--json")) {
                self.json_out = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "--explain")) {
                self.explain = true;
                continue;
            }
            // Either `--name value` or `--name=value`.
            var name = arg;
            var value: []const u8 = undefined;
            if (std.mem.indexOfScalar(u8, arg, '=')) |equals| {
                name = arg[0..equals];
                value = arg[equals + 1 ..];
            } else {
                i += 1;
                if (i == args.len) return error.InvalidArguments;
                value = args[i];
            }
            if (std.mem.eql(u8, name, "--filter")) {
                self.filter = value;
            } else if (std.mem.eql(u8, name, "--sort")) {
                self.sort = value;
            } else if (std.mem.eql(u8, name, "--facet")) {
                self.facet = value;
            } else if (std.mem.eql(u8, name, "--group")) {
                self.group = value;
            } else if (std.mem.eql(u8, name, "--group-limit")) {
                self.group_limit = std.fmt.parseInt(usize, value, 10) catch return error.InvalidArguments;
            } else if (std.mem.eql(u8, name, "--offset")) {
                self.offset = std.fmt.parseInt(usize, value, 10) catch return error.InvalidArguments;
            } else if (std.mem.eql(u8, name, "--repeat")) {
                self.repeat = @max(1, std.fmt.parseInt(usize, value, 10) catch return error.InvalidArguments);
            } else if (std.mem.eql(u8, name, "--infix")) {
                self.infix = std.meta.stringToEnum(search.segment.Infix, value) orelse return error.InvalidArguments;
            } else if (std.mem.eql(u8, name, "--vector")) {
                var it = std.mem.splitScalar(u8, value, ':');
                const vname = it.next() orelse return error.InvalidArguments;
                const dims_str = it.next() orelse return error.InvalidArguments;
                const dims = std.fmt.parseInt(u16, dims_str, 10) catch return error.InvalidArguments;
                const metric = if (it.next()) |ms| std.meta.stringToEnum(search.vector.Metric, ms) orelse return error.InvalidArguments else .cosine;
                const quant = if (it.next()) |qs| std.meta.stringToEnum(search.vector.Quantization, qs) orelse return error.InvalidArguments else .int8;
                const spec = search.vector.Spec{ .name = vname, .dims = dims, .metric = metric, .quantization = quant };
                spec.validate() catch return error.InvalidArguments;
                try vec_list.append(arena, spec);
            } else if (std.mem.eql(u8, name, "--batch")) {
                self.batch = std.fmt.parseInt(usize, value, 10) catch return error.InvalidArguments;
                if (self.batch == 0) return error.InvalidArguments;
            } else if (std.mem.eql(u8, name, "--flush")) {
                self.flush = std.fmt.parseInt(usize, value, 10) catch return error.InvalidArguments;
                if (self.flush == 0) return error.InvalidArguments;
            } else if (std.mem.eql(u8, name, "--memory-mb")) {
                const mb = std.fmt.parseInt(usize, value, 10) catch return error.InvalidArguments;
                if (mb == 0) return error.InvalidArguments;
                self.memory = std.math.mul(usize, mb, 1024 * 1024) catch return error.InvalidArguments;
            } else if (std.mem.eql(u8, name, "--id")) {
                self.id = value;
            } else if (std.mem.eql(u8, name, "--split")) {
                self.text.split = std.meta.stringToEnum(search.analysis.Split, value) orelse return error.InvalidArguments;
            } else if (std.mem.eql(u8, name, "--separators")) {
                self.text.separators = value;
            } else if (std.mem.eql(u8, name, "--symbols")) {
                self.text.index_symbols = value;
            } else if (std.mem.eql(u8, name, "--stem")) {
                self.text.stem = search.stemmer.Language.parse(value) orelse return error.InvalidArguments;
            } else return error.InvalidArguments;
        }
        self.plain = plain_list.items;
        self.count = plain_list.items.len;
        self.vectors = vec_list.items;
        return self;
    }

    fn number(self: *const Args, comptime T: type, at: usize, default: T) !T {
        if (at >= self.count) return default;
        return std.fmt.parseInt(T, self.plain[at], 10) catch error.InvalidArguments;
    }
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var buffer: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;

    const all = try init.minimal.args.toSlice(init.arena.allocator());
    const command: []const u8 = if (all.len > 1) all[1] else "version";
    run(init, out, command, if (all.len > 2) all[2..] else &.{}) catch |err| switch (err) {
        error.InvalidArguments => {
            try out.writeAll(usage);
            try out.flush();
            std.process.exit(2);
        },
        // Mistakes in what was asked, not in the program: said plainly, with no stack trace.
        error.InvalidFilter, error.UnknownColumn, error.WrongType, error.TooComplex, error.InvalidSort, error.InvalidColumns, error.NoFields, error.NoCollection, error.CollectionExists, error.CollectionInUse, error.DestinationNotEmpty => {
            try out.flush();
            std.debug.print("zig-search: {s}\n", .{switch (err) {
                error.InvalidFilter => "that is not a filter",
                error.UnknownColumn => "the segment has no such column",
                error.WrongType => "a value or a column is of the wrong kind for that",
                error.TooComplex => "the filter is too complex",
                error.InvalidSort => "that is not a sort",
                error.NoFields => "name at least one field to search",
                error.NoCollection => "there is no collection there",
                error.CollectionExists => "there is a collection there already",
                error.CollectionInUse => "the collection is open in another process, such as a server: stop that, or ask it over HTTP",
                error.DestinationNotEmpty => "the destination holds something that is not a collection's: nothing was changed",
                else => "columns are written name:kind, with a kind of int, float, keyword or geo",
            }});
            std.process.exit(1);
        },
        else => return err,
    };
    try out.flush();
}

fn run(init: std.process.Init, out: *std.Io.Writer, command: []const u8, rest: []const []const u8) !void {
    if (std.mem.eql(u8, command, "-h") or std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "help")) {
        try out.writeAll(usage);
        return;
    }
    for (rest) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try out.writeAll(usage);
            return;
        }
    }
    if (std.mem.eql(u8, command, "version")) {
        try out.print("zig-search {f}\ncpu: {s}\n", .{ search.version, @tagName(cpu.detect()) });
        return;
    }
    if (std.mem.eql(u8, command, "serve")) return serve(init, out, rest);
    if (std.mem.eql(u8, command, "scope")) return scope(init, out, rest);
    const args = try Args.parse(init.arena.allocator(), rest);
    if (std.mem.eql(u8, command, "index") and (args.count == 3 or args.count == 4)) {
        try index(init, out, args);
    } else if (std.mem.eql(u8, command, "search") and args.count >= 2) {
        if (isDirectory(init.io, args.plain[0])) try queryCollection(init, out, args) else try query(init, out, args);
    } else if (std.mem.eql(u8, command, "bench") and args.count >= 2) {
        try bench(init, out, args);
    } else if (std.mem.eql(u8, command, "create") and (args.count == 2 or args.count == 3)) {
        var schema = try search.document.Schema.parse(init.arena.allocator(), args.id, args.plain[1], if (args.count == 3) args.plain[2] else "");
        schema.text = args.text;
        schema.vectors = args.vectors;
        var collection = try Collection.create(init.gpa, init.io, std.Io.Dir.cwd(), args.plain[0], schema, .{ .sync = args.sync });
        collection.close();
    } else if (std.mem.eql(u8, command, "put") and args.count == 2) {
        try put(init, out, args);
    } else if (std.mem.eql(u8, command, "delete") and args.count >= 2) {
        var collection = try Collection.open(init.gpa, init.io, std.Io.Dir.cwd(), args.plain[0], .{ .sync = args.sync });
        defer collection.close();
        var removed: usize = 0;
        for (args.plain[1..args.count]) |id| removed += @intFromBool(try collection.delete(id));
        try collection.commit();
        try out.print("removed {d} of {d}\n", .{ removed, args.count - 1 });
    } else if (std.mem.eql(u8, command, "get") and args.count == 2) {
        var collection = try Collection.openReadOnly(init.gpa, init.io, std.Io.Dir.cwd(), args.plain[0], .{});
        defer collection.close();
        if (try collection.get(init.arena.allocator(), args.plain[1])) |json| try out.print("{s}\n", .{json}) else {
            try out.flush();
            std.process.exit(1);
        }
    } else if (std.mem.eql(u8, command, "optimize") and args.count == 1) {
        var collection = try Collection.open(init.gpa, init.io, std.Io.Dir.cwd(), args.plain[0], .{ .sync = args.sync });
        defer collection.close();
        const start = std.Io.Timestamp.now(init.io, .awake);
        try collection.optimize();
        try out.print("{d} documents in {d} segments, in {d:.0} ms\n", .{ collection.stats().documents, collection.stats().segments, milliseconds(start, init.io) });
    } else if (std.mem.eql(u8, command, "stats") and args.count == 1) {
        var collection = try Collection.openReadOnly(init.gpa, init.io, std.Io.Dir.cwd(), args.plain[0], .{});
        defer collection.close();
        const stats = collection.stats();
        try out.print("{d} documents: {d} segments, {d} not yet in one, {d} removed and not yet dropped\n", .{ stats.documents, stats.segments, stats.fresh, stats.removed });
    } else if (std.mem.eql(u8, command, "inspect") and args.count == 1) {
        var collection = try Collection.openReadOnly(init.gpa, init.io, std.Io.Dir.cwd(), args.plain[0], .{});
        defer collection.close();
        const s = collection.schema;
        const st = collection.stats();
        try out.print("id: {s}\ndocuments: {d} (segments: {d}, fresh: {d}, removed: {d})\nfields:", .{ s.id, st.documents, st.segments, st.fresh, st.removed });
        for (s.fields) |f| try out.print(" {s}", .{f});
        try out.writeAll("\ncolumns:");
        for (s.columns) |c| try out.print(" {s}:{s}", .{ c.name, @tagName(c.kind) });
        try out.writeAll("\nvectors:");
        for (s.vectors) |v| try out.print(" {s}:{d}:{s}:{s}", .{ v.name, v.dims, @tagName(v.metric), @tagName(v.quantization) });
        try out.print("\ntext: split={s} stem={s} cjk_bigrams={}\n", .{ @tagName(s.text.split), @tagName(s.text.stem), s.text.cjk_bigrams });
    } else if (std.mem.eql(u8, command, "verify") and args.count == 1) {
        var collection = try Collection.openReadOnly(init.gpa, init.io, std.Io.Dir.cwd(), args.plain[0], .{});
        defer collection.close();
        try collection.refresh();
        const st = collection.stats();
        var cursor: ?search.collection.Cursor = null;
        var verified: u64 = 0;
        var scratch = std.heap.ArenaAllocator.init(init.gpa);
        defer scratch.deinit();
        while (true) {
            _ = scratch.reset(.retain_capacity);
            const pg = try collection.page(scratch.allocator(), cursor, 256, 16 * 1024 * 1024);
            verified += pg.documents.len;
            cursor = pg.next;
            if (cursor == null) break;
        }
        const unknown = try collection.check();
        if (collection.log_damage > 0) {
            try out.print("damaged: {d} bytes of the log cannot be read, and the changes in them are lost; {d} documents can be read\n", .{ collection.log_damage, verified });
            try out.flush();
            return error.CorruptLog;
        }
        try out.print("verified ok: {d} readable documents across {d} segments\n", .{ verified, st.segments + @intFromBool(st.fresh > 0) });
        if (unknown > 0) try out.print("{d} of the segments were written by an older version, which kept nothing to check them by: `optimize` writes them again\n", .{unknown});
    } else if (std.mem.eql(u8, command, "export") and args.count == 1) {
        var collection = try Collection.openReadOnly(init.gpa, init.io, std.Io.Dir.cwd(), args.plain[0], .{});
        defer collection.close();
        try collection.refresh();
        var cursor: ?search.collection.Cursor = null;
        var scratch = std.heap.ArenaAllocator.init(init.gpa);
        defer scratch.deinit();
        while (true) {
            _ = scratch.reset(.retain_capacity);
            const pg = try collection.page(scratch.allocator(), cursor, 256, 16 * 1024 * 1024);
            for (pg.documents) |doc| {
                try out.writeAll(doc);
                try out.writeAll("\n");
            }
            cursor = pg.next;
            if (cursor == null) break;
        }
    } else if (std.mem.eql(u8, command, "snapshot") and args.count == 2) {
        var collection = try Collection.open(init.gpa, init.io, std.Io.Dir.cwd(), args.plain[0], .{ .sync = args.sync });
        defer collection.close();
        const info = try search.snapshot.create(init.arena.allocator(), init.io, &collection, std.Io.Dir.cwd(), args.plain[1]);
        var total_bytes: u64 = 0;
        for (info.files) |f| total_bytes += f.size;
        try out.print("snapshot written to {s} ({d} files, {d} bytes)\n", .{ args.plain[1], info.files.len, total_bytes });
    } else if (std.mem.eql(u8, command, "restore") and args.count == 2) {
        try search.snapshot.restore(init.io, std.Io.Dir.cwd(), args.plain[0], std.Io.Dir.cwd(), args.plain[1]);
        try out.print("restored {s} -> {s}\n", .{ args.plain[0], args.plain[1] });
    } else if (std.mem.eql(u8, command, "lag") and args.count == 2) {
        try lag(init, out, args);
    } else if (std.mem.eql(u8, command, "stress") and args.count == 3) {
        try stress(init, out, args);
    } else if (std.mem.eql(u8, command, "stress-check") and args.count == 3) {
        try stressCheck(init, out, args);
    } else return error.InvalidArguments;
}

const Collection = search.collection.Collection;

fn usageExit(out: *std.Io.Writer) noreturn {
    out.writeAll(usage) catch {};
    out.flush() catch {};
    std.process.exit(2);
}

fn parseHost(value: []const u8) ?[4]u8 {
    if (std.ascii.eqlIgnoreCase(value, "localhost") or std.mem.eql(u8, value, "::1") or std.mem.eql(u8, value, "[::1]")) {
        return .{ 127, 0, 0, 1 };
    }
    if (std.mem.eql(u8, value, "::") or std.mem.eql(u8, value, "[::]")) {
        return .{ 0, 0, 0, 0 };
    }
    var ip: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, value, '.');
    for (&ip) |*octet| octet.* = std.fmt.parseInt(u8, parts.next() orelse return null, 10) catch return null;
    if (parts.next() != null) return null;
    return ip;
}

/// Serves the collections kept under a directory over HTTP until it is told to stop.
fn scope(init: std.process.Init, out: *std.Io.Writer, rest: []const []const u8) !void {
    const arena = init.arena.allocator();
    const key = init.environ_map.get("ZIG_SEARCH_KEY") orelse "";
    if (key.len == 0) {
        std.debug.print("zig-search: set ZIG_SEARCH_KEY to the search key the scoped key is made of\n", .{});
        return usageExit(out);
    }
    var narrowed = server.Scope{};
    var at: usize = 0;
    while (at < rest.len) : (at += 1) {
        const raw = rest[at];
        var arg = raw;
        var value: []const u8 = undefined;
        if (std.mem.indexOfScalar(u8, raw, '=')) |eq| {
            arg = raw[0..eq];
            value = raw[eq + 1 ..];
        } else {
            at += 1;
            if (at == rest.len) return usageExit(out);
            value = rest[at];
        }
        if (std.mem.eql(u8, arg, "--filter")) {
            narrowed.filter = value;
        } else if (std.mem.eql(u8, arg, "--collections")) {
            narrowed.collections = value;
        } else if (std.mem.eql(u8, arg, "--expires-in")) {
            const seconds = std.fmt.parseInt(i64, value, 10) catch return usageExit(out);
            narrowed.expires = std.Io.Timestamp.now(init.io, .real).toSeconds() + seconds;
        } else return usageExit(out);
    }
    const json = try std.json.Stringify.valueAlloc(arena, narrowed, .{});
    try out.print("{s}\n", .{try server.scopedKey(arena, key, json)});
}

fn serve(init: std.process.Init, out: *std.Io.Writer, rest: []const []const u8) !void {
    if (comptime !can_serve) {
        std.debug.print("zig-search: serve is for Linux and macOS\n", .{});
        std.process.exit(1);
    }
    var data: ?[]const u8 = null;
    var port: u16 = 8108;
    var ip: [4]u8 = .{ 127, 0, 0, 1 };
    var admin_port: ?u16 = null;
    var admin_ip: [4]u8 = .{ 127, 0, 0, 1 };
    var threads: usize = 0;
    var options = server.Options{ .admin_key = init.environ_map.get("ZIG_SEARCH_ADMIN_KEY") orelse "" };

    // Environment variable defaults (CLI flags override these).
    if (init.environ_map.get("ZIG_SEARCH_PORT")) |v| {
        port = std.fmt.parseInt(u16, v, 10) catch return usageExit(out);
    }
    if (init.environ_map.get("ZIG_SEARCH_HOST")) |v| {
        ip = parseHost(v) orelse return usageExit(out);
    }
    if (init.environ_map.get("ZIG_SEARCH_ADMIN_PORT")) |v| {
        admin_port = std.fmt.parseInt(u16, v, 10) catch return usageExit(out);
    }
    if (init.environ_map.get("ZIG_SEARCH_ADMIN_HOST")) |v| {
        admin_ip = parseHost(v) orelse return usageExit(out);
    }
    if (init.environ_map.get("ZIG_SEARCH_THREADS")) |v| {
        threads = std.fmt.parseInt(usize, v, 10) catch return usageExit(out);
    }
    if (init.environ_map.get("ZIG_SEARCH_CACHE_MB")) |v| {
        const mb = std.fmt.parseInt(usize, v, 10) catch return usageExit(out);
        options.cache_bytes = std.math.mul(usize, mb, 1024 * 1024) catch return usageExit(out);
    }
    if (init.environ_map.get("ZIG_SEARCH_TIMEOUT_MS")) |v| {
        options.search_timeout_ms = std.fmt.parseInt(u64, v, 10) catch return usageExit(out);
    }
    if (init.environ_map.get("ZIG_SEARCH_CORS_ORIGINS")) |v| {
        options.cors_origins = v;
    }
    if (init.environ_map.get("ZIG_SEARCH_TRUSTED_PROXIES")) |v| {
        options.trusted_proxies = v;
    }
    if (init.environ_map.get("ZIG_SEARCH_SLOW_QUERY_MS")) |v| {
        options.slow_query_ms = std.fmt.parseInt(u64, v, 10) catch return usageExit(out);
    }
    if (init.environ_map.get("ZIG_SEARCH_NO_SYNC")) |v| {
        if (std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true")) options.sync = false;
    }

    var at: usize = 0;
    while (at < rest.len) : (at += 1) {
        const raw = rest[at];
        if (std.mem.eql(u8, raw, "--no-sync")) {
            options.sync = false;
            continue;
        }
        if (std.mem.eql(u8, raw, "--check")) {
            options.check = true;
            continue;
        }
        if (!std.mem.startsWith(u8, raw, "--")) {
            if (data != null) return usageExit(out);
            data = raw;
            continue;
        }
        var arg = raw;
        var value: []const u8 = undefined;
        if (std.mem.indexOfScalar(u8, raw, '=')) |eq| {
            arg = raw[0..eq];
            value = raw[eq + 1 ..];
        } else {
            at += 1;
            if (at == rest.len) return usageExit(out);
            value = rest[at];
        }
        if (std.mem.eql(u8, arg, "--port")) {
            port = std.fmt.parseInt(u16, value, 10) catch return usageExit(out);
        } else if (std.mem.eql(u8, arg, "--host")) {
            ip = parseHost(value) orelse return usageExit(out);
        } else if (std.mem.eql(u8, arg, "--admin-port")) {
            admin_port = std.fmt.parseInt(u16, value, 10) catch return usageExit(out);
        } else if (std.mem.eql(u8, arg, "--admin-host")) {
            admin_ip = parseHost(value) orelse return usageExit(out);
        } else if (std.mem.eql(u8, arg, "--threads")) {
            threads = std.fmt.parseInt(usize, value, 10) catch return usageExit(out);
        } else if (std.mem.eql(u8, arg, "--cache-mb")) {
            const mb = std.fmt.parseInt(usize, value, 10) catch return usageExit(out);
            options.cache_bytes = std.math.mul(usize, mb, 1024 * 1024) catch return usageExit(out);
        } else if (std.mem.eql(u8, arg, "--timeout-ms")) {
            options.search_timeout_ms = std.fmt.parseInt(u64, value, 10) catch return usageExit(out);
        } else if (std.mem.eql(u8, arg, "--cors-origins")) {
            options.cors_origins = value;
        } else if (std.mem.eql(u8, arg, "--trusted-proxies")) {
            options.trusted_proxies = value;
        } else if (std.mem.eql(u8, arg, "--slow-query-ms")) {
            options.slow_query_ms = std.fmt.parseInt(u64, value, 10) catch return usageExit(out);
        } else if (std.mem.eql(u8, arg, "--raft-node-id")) {
            options.raft.node_id = std.fmt.parseInt(u64, value, 10) catch return usageExit(out);
        } else if (std.mem.eql(u8, arg, "--raft-peers")) {
            options.raft.peers = search.raft.parsePeers(init.arena.allocator(), value) catch return usageExit(out);
        } else return usageExit(out);
    }
    if (options.admin_key.len == 0) {
        std.debug.print("zig-search: set ZIG_SEARCH_ADMIN_KEY to the key that may do anything on this node\n", .{});
        return usageExit(out);
    }
    if (options.raft.node_id != 0 and !options.sync) {
        std.debug.print("zig-search: a node of a cluster syncs its writes: without that a power cut would leave it behind the others, and it would not know\n", .{});
        std.process.exit(1);
    }
    if (options.raft.node_id == 0 and options.raft.peers.len > 0) {
        std.debug.print("zig-search: --raft-peers needs --raft-node-id, which of them this node is\n", .{});
        return usageExit(out);
    }
    var proxies = std.mem.tokenizeAny(u8, options.trusted_proxies, ", ");
    while (proxies.next()) |one| if (whence.Range.parse(one) == null) {
        std.debug.print("zig-search: --trusted-proxies: {s} is no address or range of them\n", .{one});
        return usageExit(out);
    };
    // Two may listen on one port, and the system would then deal the requests out between them.
    if (admin_port) |its| if (its == port and its != 0) {
        std.debug.print("zig-search: --admin-port is to be another port than --port\n", .{});
        return usageExit(out);
    };
    const path = data orelse return usageExit(out);
    const node = server.Node.open(init.gpa, init.io, std.Io.Dir.cwd(), path, options) catch |err| {
        const why = switch (err) {
            error.ClusterNode => "it is of a node of a cluster: start it with --raft-node-id and --raft-peers. To use what is in it by itself, remove its raft.* and raft-*.log files; it can then not go back",
            error.NotEmptyForCluster => "it has data the other nodes know nothing of. Start a cluster on empty directories, and write the data to it",
            error.OtherRaftNode => "it is of a node with another --raft-node-id",
            error.CorruptRaftState => "what it keeps of the cluster is damaged. If the other nodes are well, take this one out with remove-peer, empty the directory, and add it again with add-peer",
            else => return err,
        };
        std.debug.print("zig-search: {s}: {s}\n", .{ path, why });
        std.process.exit(1);
    };
    defer node.close();
    const config = http.server.Config{
        .address = .{ .ip = ip, .port = port },
        .threads = threads,
        .max_body_bytes = search.raft.max_entry_bytes + 64 * 1024,
        .request_timeout_ms = 30_000,
    };
    var admin_config = config;
    admin_config.address = .{ .ip = admin_ip, .port = admin_port orelse 0 };
    var admin = http.Server.init(init.gpa, admin_config, node.handler());
    if (admin_port != null) try admin.start();
    defer if (admin_port != null) admin.stop();
    var listening = http.Server.init(init.gpa, config, if (admin_port != null) node.outsideHandler() else node.handler());
    try listening.start();
    defer listening.stop();
    http.io.installTerminationHandler();
    if (admin_port != null) try out.print("zig-search admin on {d}.{d}.{d}.{d}:{d}\n", .{ admin_ip[0], admin_ip[1], admin_ip[2], admin_ip[3], admin.port });
    try out.print("zig-search {f} on {d}.{d}.{d}.{d}:{d}\n", .{ search.version, ip[0], ip[1], ip[2], ip[3], listening.port });
    try out.flush();
    while (!http.io.termination_requested.load(.acquire)) http.io.sleepMs(50);
    node.draining.store(true, .release);
}

fn isDirectory(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

fn milliseconds(start: std.Io.Timestamp, io: std.Io) f64 {
    const nanoseconds = start.untilNow(io, .awake).toNanoseconds();
    return @as(f64, @floatFromInt(nanoseconds)) / std.time.ns_per_ms;
}

fn index(init: std.process.Init, out: *std.Io.Writer, args: Args) !void {
    const input_path = args.plain[0];
    const segment_path = args.plain[1];
    const field_list = args.plain[2];
    const column_list = if (args.count == 4) args.plain[3] else "";
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const start = std.Io.Timestamp.now(io, .awake);

    var schema = try search.document.Schema.parse(arena, args.id, field_list, column_list);
    schema.text = args.text;
    schema.vectors = args.vectors;
    // Values that were not of their column's kind, and so were left out.
    var mistyped: usize = 0;

    // Documents are read a line at a time and the segment is written as it is built, in parts
    // when there is more to it than `--memory-mb`, so nothing is ever in memory whole.
    const input = try std.Io.Dir.cwd().openFile(io, input_path, .{});
    defer input.close(io);
    const line_buffer = try gpa.alloc(u8, max_line);
    defer gpa.free(line_buffer);
    var input_reader = input.reader(io, line_buffer);
    const in = &input_reader.interface;

    var builder: search.bulk.Bulk = undefined;
    try builder.init(gpa, io, std.Io.Dir.cwd(), segment_path, schema, .{ .memory = args.memory });
    defer builder.deinit();

    var line_arena = std.heap.ArenaAllocator.init(gpa);
    defer line_arena.deinit();
    var skipped: usize = 0;
    var read: u64 = 0;
    while (try in.takeDelimiter('\n')) |raw| {
        read += raw.len + 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        _ = line_arena.reset(.retain_capacity);
        const scratch = line_arena.allocator();
        const document = search.document.read(scratch, schema, line) catch |err| switch (err) {
            error.NotAnObject => {
                skipped += 1;
                continue;
            },
            else => return err,
        };
        mistyped += document.mistyped;
        try builder.add(line, document);
    }

    const documents = builder.docs;
    const size = try builder.finish();

    try out.print("indexed {d} documents ({d} lines skipped) from {d} bytes into a {d}-byte segment in {d:.0} ms\n", .{
        documents, skipped, read, size, milliseconds(start, io),
    });
    if (mistyped > 0) try out.print("{d} values were not of their column's kind and were left out\n", .{mistyped});
}

/// The longest line of input that can be read: one document.
const max_line = 16 * 1024 * 1024;

/// A segment file, mapped into memory.
const Opened = struct {
    file: std.Io.File,
    map: std.Io.File.MemoryMap,
    segment: search.segment.Segment,

    fn init(init_: std.process.Init, path: []const u8) !Opened {
        const io = init_.io;
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        errdefer file.close(io);
        var map = try file.createMemoryMap(io, .{
            .len = @intCast(try file.length(io)),
            .protection = .{ .read = true },
            .populate = false,
        });
        errdefer map.destroy(io);
        return .{ .file = file, .map = map, .segment = try search.segment.Segment.init(init_.gpa, map.memory) };
    }

    fn deinit(self: *Opened, init_: std.process.Init) void {
        self.segment.deinit(init_.gpa);
        self.map.destroy(init_.io);
        self.file.close(init_.io);
    }
};

/// The sorts in `relevance,-rank,place@55.6:12.5`.
fn sortsOf(arena: std.mem.Allocator, list: []const u8) ![]search.query.SortBy {
    var sorts: std.ArrayList(search.query.SortBy) = .empty;
    var parts = std.mem.tokenizeScalar(u8, list, ',');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "relevance")) {
            try sorts.append(arena, .relevance);
        } else if (std.mem.indexOfScalar(u8, part, '@')) |at| {
            const colon = std.mem.indexOfScalarPos(u8, part, at, ':') orelse return error.InvalidSort;
            const lat = std.fmt.parseFloat(f64, part[at + 1 .. colon]) catch return error.InvalidSort;
            const lng = std.fmt.parseFloat(f64, part[colon + 1 ..]) catch return error.InvalidSort;
            const descending = part[0] == '-';
            try sorts.append(arena, .{ .distance = .{ .column = part[@intFromBool(descending)..at], .from = .{ lat, lng }, .descending = descending } });
        } else {
            const descending = part[0] == '-';
            try sorts.append(arena, .{ .column = .{ .name = part[@intFromBool(descending)..], .descending = descending } });
        }
    }
    return sorts.items;
}

fn optionsOf(arena: std.mem.Allocator, args: Args) !search.query.Options {
    var options = search.query.Options{
        .search = .{
            .typos = try args.number(u8, 3, 2),
            .bm25 = args.bm25,
            .infix = args.infix,
        },
        .limit = try args.number(usize, 2, 10),
        .offset = args.offset,
        .group_by = args.group,
        .group_limit = args.group_limit,
    };
    if (args.filter) |text| {
        var failed_at: usize = 0;
        options.filter = search.filter.parse(arena, text, &failed_at) catch |err| {
            if (err == error.InvalidFilter) std.debug.print("zig-search: the filter stops making sense here: {s}\n", .{text[failed_at..]});
            return err;
        };
    }
    if (args.sort) |list| options.sort = try sortsOf(arena, list);
    if (args.facet) |list| {
        var facets: std.ArrayList(search.query.FacetRequest) = .empty;
        var parts = std.mem.tokenizeScalar(u8, list, ',');
        while (parts.next()) |name| try facets.append(arena, .{ .column = name });
        options.facets = facets.items;
    }
    return options;
}

fn query(init: std.process.Init, out: *std.Io.Writer, args: Args) !void {
    const io = init.io;
    var opened = try Opened.init(init, args.plain[0]);
    defer opened.deinit(init);
    const segment = &opened.segment;
    const options = try optionsOf(init.arena.allocator(), args);

    var best: f64 = std.math.inf(f64);
    var result: search.query.Result = undefined;
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();
    for (0..args.repeat) |_| {
        _ = scratch.reset(.retain_capacity);
        const start = std.Io.Timestamp.now(io, .awake);
        result = try search.query.run(scratch.allocator(), segment, args.plain[1], options);
        best = @min(best, milliseconds(start, io));
    }

    if (args.json_out) {
        try out.print("{{\"found\":{d},\"found_exact\":{},\"time_ms\":{d:.3},\"hits\":[", .{ result.found, result.found_exact, best });
        for (result.docs, 0..) |doc, i| {
            if (i > 0) try out.writeAll(",");
            try out.writeAll(try segment.document(init.arena.allocator(), doc));
        }
        try out.writeAll("]}\n");
        return;
    }

    var group: usize = 0;
    for (result.docs, result.scores, 0..) |doc, score, place| {
        if (group < result.groups.len and result.groups[group].first == place) {
            try out.print("group {d}\n", .{options.offset + group + 1});
            group += 1;
        }
        try out.print("{d}\ttypos {d} proximity {d} attribute {d} inexact {d}\t{s}\n", .{
            doc, score.typos, score.proximity, score.attribute, score.inexact, try segment.document(init.arena.allocator(), doc),
        });
        if (args.explain) {
            if (try segment.explain(init.arena.allocator(), args.plain[1], doc, options.search)) |exp| {
                try out.print("  explain: key={d} bm25={d:.4}", .{ exp.score_key, exp.bm25_total });
                for (exp.words) |w| try out.print(" [{s}@{s} tf={d} df={d} idf={d:.3}]", .{ w.word, w.field, w.tf, w.df, w.idf });
                try out.writeAll("\n");
            }
        }
    }
    try printFacets(out, result.facets);
    if (options.group_by != null) try out.print("{d} groups, ", .{result.found_groups});
    try out.print("{d}{s} of {d} documents in {d:.3} ms\n", .{
        result.found, if (result.found_exact) "" else "+", segment.doc_count, best,
    });
}

/// Runs every line of a file as a query and prints, for each: the fastest of three runs in
/// milliseconds, how many documents came back, the query, and the best document.
fn bench(init: std.process.Init, out: *std.Io.Writer, args: Args) !void {
    const io = init.io;
    const options = try optionsOf(init.arena.allocator(), args);
    const queries = try std.Io.Dir.cwd().readFileAlloc(io, args.plain[1], init.gpa, .unlimited);
    defer init.gpa.free(queries);
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();

    if (isDirectory(io, args.plain[0])) {
        var collection = try Collection.openReadOnly(init.gpa, io, std.Io.Dir.cwd(), args.plain[0], .{});
        defer collection.close();
        var lines = std.mem.splitScalar(u8, queries, '\n');
        while (lines.next()) |raw| {
            const text = std.mem.trim(u8, raw, " \t\r");
            if (text.len == 0) continue;
            var best: f64 = std.math.inf(f64);
            var result: search.collection.Result = undefined;
            for (0..3) |_| {
                _ = scratch.reset(.retain_capacity);
                const start = std.Io.Timestamp.now(io, .awake);
                result = try collection.search(scratch.allocator(), text, options);
                best = @min(best, milliseconds(start, io));
            }
            try out.print("{d:.4}\t{d}\t{s}\t{s}\n", .{ best, result.hits.len, text, if (result.hits.len > 0) result.hits[0].document else "" });
        }
        return;
    }
    var opened = try Opened.init(init, args.plain[0]);
    defer opened.deinit(init);
    const segment = &opened.segment;

    var lines = std.mem.splitScalar(u8, queries, '\n');
    while (lines.next()) |raw| {
        const text = std.mem.trim(u8, raw, " \t\r");
        if (text.len == 0) continue;
        var best: f64 = std.math.inf(f64);
        var result: search.query.Result = undefined;
        for (0..3) |_| {
            _ = scratch.reset(.retain_capacity);
            const start = std.Io.Timestamp.now(io, .awake);
            result = try search.query.run(scratch.allocator(), segment, text, options);
            best = @min(best, milliseconds(start, io));
        }
        const top = if (result.docs.len > 0) try segment.document(scratch.allocator(), result.docs[0]) else "";
        try out.print("{d:.4}\t{d}\t{s}\t{s}\n", .{ best, result.docs.len, text, top });
    }
}

fn printFacets(out: *std.Io.Writer, facets: []const search.query.Facet) !void {
    for (facets) |facet| {
        try out.print("{s}: {d} values", .{ facet.column, facet.distinct });
        if (facet.stats) |stats| {
            if (stats.count > 0) try out.print(", from {d} to {d}, sum {d}", .{ stats.min, stats.max, stats.sum });
        }
        try out.writeAll("\n");
        for (facet.values) |value| {
            switch (value.value) {
                .keyword => |text| try out.print("  {d}\t{s}\n", .{ value.count, text }),
                .int => |number| try out.print("  {d}\t{d}\n", .{ value.count, number }),
                .float => |number| try out.print("  {d}\t{d}\n", .{ value.count, number }),
            }
        }
    }
}

fn queryCollection(init: std.process.Init, out: *std.Io.Writer, args: Args) !void {
    const io = init.io;
    var collection = try Collection.openReadOnly(init.gpa, io, std.Io.Dir.cwd(), args.plain[0], .{});
    defer collection.close();
    const options = try optionsOf(init.arena.allocator(), args);

    var best: f64 = std.math.inf(f64);
    var result: search.collection.Result = undefined;
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();
    for (0..args.repeat) |_| {
        _ = scratch.reset(.retain_capacity);
        const start = std.Io.Timestamp.now(io, .awake);
        result = try collection.search(scratch.allocator(), args.plain[1], options);
        best = @min(best, milliseconds(start, io));
    }

    if (args.json_out) {
        try out.print("{{\"found\":{d},\"found_exact\":{},\"time_ms\":{d:.3},\"hits\":[", .{ result.found, result.found_exact, best });
        for (result.hits, 0..) |hit, i| {
            if (i > 0) try out.writeAll(",");
            try out.writeAll(hit.document);
        }
        try out.writeAll("]}\n");
        return;
    }

    var group: usize = 0;
    for (result.hits, 0..) |hit, place| {
        if (group < result.groups.len and result.groups[group].first == place) {
            try out.print("group {d}\n", .{options.offset + group + 1});
            group += 1;
        }
        try out.print("typos {d} proximity {d} attribute {d} inexact {d}\t{s}\n", .{ hit.score.typos, hit.score.proximity, hit.score.attribute, hit.score.inexact, hit.document });
        if (args.explain) {
            if (try search.document.idOf(init.arena.allocator(), collection.schema, hit.document)) |doc_id| {
                if (try collection.explain(init.arena.allocator(), args.plain[1], doc_id, options.search)) |exp| {
                    try out.print("  explain: key={d} bm25={d:.4}", .{ exp.score_key, exp.bm25_total });
                    for (exp.words) |w| try out.print(" [{s}@{s} tf={d} df={d} idf={d:.3}]", .{ w.word, w.field, w.tf, w.df, w.idf });
                    try out.writeAll("\n");
                }
            }
        }
    }
    try printFacets(out, result.facets);
    if (options.group_by != null) try out.print("{d} groups, ", .{result.found_groups});
    const stats = collection.stats();
    try out.print("{d}{s} of {d} documents in {d} segments in {d:.3} ms\n", .{
        result.found, if (result.found_exact) "" else "+", stats.documents, stats.segments + @intFromBool(stats.fresh > 0), best,
    });
}

/// Puts every line of a file into a collection, committing after each `--batch` of them.
fn put(init: std.process.Init, out: *std.Io.Writer, args: Args) !void {
    const io = init.io;
    const gpa = init.gpa;
    var collection = try Collection.open(gpa, io, std.Io.Dir.cwd(), args.plain[0], .{ .sync = args.sync, .flush_docs = args.flush, .flush_bytes = std.math.maxInt(usize), .background = args.background });
    defer collection.close();
    const start = std.Io.Timestamp.now(io, .awake);

    const input = try std.Io.Dir.cwd().openFile(io, args.plain[1], .{});
    defer input.close(io);
    const line_buffer = try gpa.alloc(u8, max_line);
    defer gpa.free(line_buffer);
    var input_reader = input.reader(io, line_buffer);
    const in = &input_reader.interface;

    var done: usize = 0;
    var skipped: usize = 0;
    var slowest: f64 = 0;
    var batch = collection.beginBatch();
    defer batch.end();
    while (try in.takeDelimiter('\n')) |raw| {
        if (std.mem.trim(u8, raw, " \t\r").len == 0) continue;
        batch.put(raw) catch |err| switch (err) {
            error.NotAnObject, error.NoId => {
                skipped += 1;
                continue;
            },
            else => return err,
        };
        done += 1;
        if (done % args.batch == 0) {
            batch.end();
            const before = std.Io.Timestamp.now(io, .awake);
            try collection.commit();
            slowest = @max(slowest, milliseconds(before, io));
            batch = collection.beginBatch();
        }
    }
    batch.end();
    try collection.commit();
    const put_ms = milliseconds(start, io);
    try collection.settle();
    const stats = collection.stats();
    try out.print("put {d} documents ({d} lines skipped) in {d:.0} ms, and {d:.0} ms more for merges to finish: {d} documents in {d} segments, {d} not yet in one; the slowest commit took {d:.0} ms\n", .{
        done, skipped, put_ms, milliseconds(start, io) - put_ms, stats.documents, stats.segments, stats.fresh, slowest,
    });
}

// ---- A test of what a killed process leaves behind ----
//
// `stress` writes an endless, repeatable run of puts and deletes, and says after each commit how
// far it has got. `stress-check` opens what is left after the writer was killed and finds how
// far the collection got: every change the writer said was done must be there, and what is
// there must be the run up to some point, with nothing after it. See tools/crash_loop.py.

const stress_ids = 300;
const stress_options = search.collection.Options{ .flush_docs = 64, .merge_factor = 3, .max_merged_docs = 2000 };

const StressOp = struct {
    id_buf: [16]u8 = undefined,
    id_len: usize = 0,
    json_buf: [96]u8 = undefined,
    /// Zero for a delete.
    json_len: usize = 0,
    /// Whether to commit after it.
    commit: bool,

    fn at(seed: u64, n: u64) StressOp {
        var prng = std.Random.DefaultPrng.init(seed ^ (n *% 0x9e3779b97f4a7c15));
        const random = prng.random();
        var op = StressOp{ .commit = random.uintLessThan(u8, 8) == 0 };
        op.id_len = (std.fmt.bufPrint(&op.id_buf, "k{d}", .{random.uintLessThan(u32, stress_ids)}) catch unreachable).len;
        if (random.uintLessThan(u8, 4) != 0) {
            op.json_len = (std.fmt.bufPrint(&op.json_buf, "{{\"id\":\"{s}\",\"name\":\"common w{d} v{d}\",\"seq\":{d}}}", .{
                op.id_buf[0..op.id_len], random.uintLessThan(u8, 50), n, n,
            }) catch unreachable).len;
        }
        return op;
    }

    fn id(self: *const StressOp) []const u8 {
        return self.id_buf[0..self.id_len];
    }
};

/// How long the first search after a write takes: it is the one that indexes what was
/// written. Puts documents of a file again, in batches of growing size, and times a search
/// after each; then one document and one search, over and over.
fn lag(init: std.process.Init, out: *std.Io.Writer, args: Args) !void {
    const io = init.io;
    const gpa = init.gpa;
    var collection = try Collection.open(gpa, io, std.Io.Dir.cwd(), args.plain[0], .{ .sync = args.sync, .flush_docs = args.flush, .flush_bytes = std.math.maxInt(usize), .background = args.background });
    defer collection.close();
    const file = try std.Io.Dir.cwd().openFile(io, args.plain[1], .{});
    defer file.close(io);
    const buffer = try gpa.alloc(u8, 4 * 1024 * 1024);
    defer gpa.free(buffer);
    var reader = file.reader(io, buffer);
    const in = &reader.interface;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();

    {
        _ = scratch.reset(.retain_capacity);
        const start = std.Io.Timestamp.now(io, .awake);
        _ = try collection.search(scratch.allocator(), "a", .{ .limit = 10 });
        try out.print("with nothing written: {d:.3} ms\n", .{milliseconds(start, io)});
    }
    for ([_]usize{ 1, 10, 100, 1000, 4000, 8000 }) |size| {
        for (0..size) |_| try collection.put((try in.takeDelimiter('\n')) orelse return error.EndOfStream);
        try collection.commit();
        _ = scratch.reset(.retain_capacity);
        const start = std.Io.Timestamp.now(io, .awake);
        _ = try collection.search(scratch.allocator(), "a", .{ .limit = 10 });
        const first = milliseconds(start, io);
        _ = scratch.reset(.retain_capacity);
        const again = std.Io.Timestamp.now(io, .awake);
        _ = try collection.search(scratch.allocator(), "a", .{ .limit = 10 });
        try out.print("after {d} more documents ({d} not yet in a segment): {d:.3} ms, and the next {d:.3} ms\n", .{ size, collection.stats().fresh, first, milliseconds(again, io) });
    }
    const rounds = 2000;
    const times = try gpa.alloc(f64, rounds);
    defer gpa.free(times);
    for (times) |*slot| {
        try collection.put((try in.takeDelimiter('\n')) orelse return error.EndOfStream);
        try collection.commit();
        _ = scratch.reset(.retain_capacity);
        const start = std.Io.Timestamp.now(io, .awake);
        _ = try collection.search(scratch.allocator(), "a", .{ .limit = 10 });
        slot.* = milliseconds(start, io);
    }
    std.sort.pdq(f64, times, {}, std.sort.asc(f64));
    try out.print("one document then one search, {d} times: median {d:.3} ms, 95th percentile {d:.3} ms, slowest {d:.3} ms\n", .{ rounds, times[rounds / 2], times[rounds * 95 / 100], times[rounds - 1] });
}

fn stress(init: std.process.Init, out: *std.Io.Writer, args: Args) !void {
    const seed = std.fmt.parseInt(u64, args.plain[1], 10) catch return error.InvalidArguments;
    var n = std.fmt.parseInt(u64, args.plain[2], 10) catch return error.InvalidArguments;
    var options = stress_options;
    options.sync = args.sync;
    var collection = Collection.open(init.gpa, init.io, std.Io.Dir.cwd(), args.plain[0], options) catch |err| switch (err) {
        error.FileNotFound, error.NoCollection => try Collection.create(init.gpa, init.io, std.Io.Dir.cwd(), args.plain[0], .{ .fields = &.{"name"}, .columns = &.{.{ .name = "seq", .kind = .int }} }, options),
        else => return err,
    };
    defer collection.close();
    while (true) : (n += 1) {
        const op = StressOp.at(seed, n);
        if (op.json_len > 0) try collection.put(op.json_buf[0..op.json_len]) else _ = try collection.delete(op.id());
        if (!op.commit) continue;
        try collection.commit();
        try out.print("acked {d}\n", .{n + 1});
        try out.flush();
    }
}

fn stressCheck(init: std.process.Init, out: *std.Io.Writer, args: Args) !void {
    const seed = std.fmt.parseInt(u64, args.plain[1], 10) catch return error.InvalidArguments;
    const acked = std.fmt.parseInt(u64, args.plain[2], 10) catch return error.InvalidArguments;
    const arena = init.arena.allocator();
    var collection = Collection.open(init.gpa, init.io, std.Io.Dir.cwd(), args.plain[0], stress_options) catch |err| switch (err) {
        // The writer was killed before there was a collection at all.
        error.FileNotFound, error.NoCollection => if (acked == 0) return out.writeAll("state 0\n") else return err,
        else => return err,
    };
    defer collection.close();

    // What each id should hold after the first `n` changes: the change that last put it.
    const model = try arena.alloc(?u64, stress_ids);
    @memset(model, null);
    var n: u64 = 0;
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();
    // The writer may have got a little further than it had time to say.
    while (n <= acked + 4096) : (n += 1) {
        if (n >= acked) same: {
            var live: u64 = 0;
            for (model, 0..) |last, slot| {
                _ = scratch.reset(.retain_capacity);
                var id_buf: [16]u8 = undefined;
                const got = try collection.get(scratch.allocator(), try std.fmt.bufPrint(&id_buf, "k{d}", .{slot}));
                if ((got == null) != (last == null)) break :same;
                const put_by = last orelse continue;
                live += 1;
                const op = StressOp.at(seed, put_by);
                if (!std.mem.eql(u8, got.?, op.json_buf[0..op.json_len])) break :same;
            }
            // Searching agrees with reading by id.
            _ = scratch.reset(.retain_capacity);
            const found = try collection.search(scratch.allocator(), "common", .{ .count = true, .limit = 1 });
            if (collection.stats().documents != live or found.found != live or !found.found_exact) {
                std.debug.print("zig-search: {d} documents by id, {d} counted, {d} found by search\n", .{ live, collection.stats().documents, found.found });
                std.process.exit(1);
            }
            try out.print("state {d}\n", .{n});
            return;
        }
        const op = StressOp.at(seed, n);
        const slot = std.fmt.parseInt(usize, op.id()[1..], 10) catch unreachable;
        model[slot] = if (op.json_len > 0) n else null;
    }
    std.debug.print("zig-search: the collection is not the run of changes up to any point from {d} on\n", .{acked});
    std.process.exit(1);
}
