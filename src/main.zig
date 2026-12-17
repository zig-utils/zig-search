//! The zig-search command line.
//!
//!     zig-search version
//!     zig-search index <documents.jsonl> <segment> <field[,field...]> [column:kind[,...]]
//!     zig-search search <segment> <query> [limit] [typos] [options]
//!     zig-search bench <segment> <queries.txt> [limit] [typos] [--filter <filter>]
//!
//! `index` reads one JSON object per line and writes a segment that indexes the named fields
//! as text. Documents are returned in the order they were read, so put the best ones first.
//! Columns are what filters, sorting, facets and grouping read: each is a key of the documents
//! and a kind, one of `int`, `float`, `keyword` and `geo` (an array of latitude and longitude).
const std = @import("std");
const search = @import("search");
const cpu = @import("cpu.zig");

const usage =
    \\usage:
    \\  zig-search version
    \\  zig-search index <documents.jsonl> <segment> <field[,field...]> [column:kind[,...]]
    \\  zig-search search <segment> <query> [limit] [typos] [options]
    \\  zig-search bench <segment> <queries.txt> [limit] [typos] [--filter <filter>]
    \\
    \\kinds of column: int, float, keyword, geo
    \\
    \\options for search:
    \\  --filter <filter>     country = dk AND rank >= 3, kind IN [a, b], postcode EXISTS,
    \\                        geo_radius(column, lat, lng, metres), geo_box(column, lat, lng, lat, lng)
    \\  --sort <sort[,...]>   relevance, a column, -column for largest first,
    \\                        or column@lat:lng for nearest first
    \\  --facet <column[,...]>
    \\  --group <column>      with --group-limit <n>, 1 by default
    \\  --offset <n>
    \\
;

/// What came after the command: the plain arguments in order, and the value of each option.
const Args = struct {
    plain: [4][]const u8 = undefined,
    count: usize = 0,
    filter: ?[]const u8 = null,
    sort: ?[]const u8 = null,
    facet: ?[]const u8 = null,
    group: ?[]const u8 = null,
    group_limit: usize = 1,
    offset: usize = 0,

    fn parse(args: []const []const u8) !Args {
        var self = Args{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (!std.mem.startsWith(u8, arg, "--")) {
                if (self.count == self.plain.len) return error.InvalidArguments;
                self.plain[self.count] = arg;
                self.count += 1;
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
            } else return error.InvalidArguments;
        }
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
        error.InvalidFilter, error.UnknownColumn, error.WrongType, error.TooComplex, error.InvalidSort, error.InvalidColumns => {
            try out.flush();
            std.debug.print("zig-search: {s}\n", .{switch (err) {
                error.InvalidFilter => "that is not a filter",
                error.UnknownColumn => "the segment has no such column",
                error.WrongType => "a value or a column is of the wrong kind for that",
                error.TooComplex => "the filter is too complex",
                error.InvalidSort => "that is not a sort",
                else => "columns are written name:kind, with a kind of int, float, keyword or geo",
            }});
            std.process.exit(1);
        },
        else => return err,
    };
    try out.flush();
}

fn run(init: std.process.Init, out: *std.Io.Writer, command: []const u8, rest: []const []const u8) !void {
    if (std.mem.eql(u8, command, "version")) {
        try out.print("zig-search {f}\ncpu: {s}\n", .{ search.version, @tagName(cpu.detect()) });
        return;
    }
    const args = try Args.parse(rest);
    if (std.mem.eql(u8, command, "index") and (args.count == 3 or args.count == 4)) {
        try index(init, out, args.plain[0], args.plain[1], args.plain[2], if (args.count == 4) args.plain[3] else "");
    } else if (std.mem.eql(u8, command, "search") and args.count >= 2) {
        try query(init, out, args);
    } else if (std.mem.eql(u8, command, "bench") and args.count >= 2) {
        try bench(init, out, args);
    } else return error.InvalidArguments;
}

fn milliseconds(start: std.Io.Timestamp, io: std.Io) f64 {
    const nanoseconds = start.untilNow(io, .awake).toNanoseconds();
    return @as(f64, @floatFromInt(nanoseconds)) / std.time.ns_per_ms;
}

fn index(init: std.process.Init, out: *std.Io.Writer, input_path: []const u8, segment_path: []const u8, field_list: []const u8, column_list: []const u8) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const start = std.Io.Timestamp.now(io, .awake);

    var names: std.ArrayList([]const u8) = .empty;
    var name_parts = std.mem.tokenizeScalar(u8, field_list, ',');
    while (name_parts.next()) |name| try names.append(arena, name);
    if (names.items.len == 0) return error.NoFields;
    const values = try arena.alloc([]const u8, names.items.len);

    var specs: std.ArrayList(search.columns.Spec) = .empty;
    var column_parts = std.mem.tokenizeScalar(u8, column_list, ',');
    while (column_parts.next()) |part| {
        const colon = std.mem.lastIndexOfScalar(u8, part, ':') orelse return error.InvalidColumns;
        const kind = std.meta.stringToEnum(search.columns.Kind, part[colon + 1 ..]) orelse return error.InvalidColumns;
        if (colon == 0) return error.InvalidColumns;
        try specs.append(arena, .{ .name = part[0..colon], .kind = kind });
    }
    const column_values = try arena.alloc(search.columns.Value, specs.items.len);
    // Values that were not of their column's kind, and so were left out.
    var mistyped: usize = 0;

    // Documents are read a line at a time and the segment is written as it is built, so
    // neither the input nor the output is ever in memory whole.
    const input = try std.Io.Dir.cwd().openFile(io, input_path, .{});
    defer input.close(io);
    const line_buffer = try gpa.alloc(u8, max_line);
    defer gpa.free(line_buffer);
    var input_reader = input.reader(io, line_buffer);
    const in = &input_reader.interface;

    const output = try std.Io.Dir.cwd().createFile(io, segment_path, .{});
    defer output.close(io);
    const output_buffer = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(output_buffer);
    var output_writer = output.writer(io, output_buffer);
    const segment = &output_writer.interface;

    var builder = try search.segment.Builder.initTo(gpa, names.items, .{}, segment);
    defer builder.deinit();
    builder.setColumns(specs.items) catch |err| switch (err) {
        error.DuplicateColumn => return error.InvalidColumns,
        else => return err,
    };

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
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, line, .{}) catch {
            skipped += 1;
            continue;
        };
        if (parsed != .object) {
            skipped += 1;
            continue;
        }
        for (names.items, values) |name, *value| value.* = try textOf(scratch, parsed.object.get(name));
        for (specs.items, column_values) |spec, *value| {
            value.* = try columnValue(scratch, spec.kind, parsed.object.get(spec.name), &mistyped);
        }
        _ = try builder.addWith(line, values, column_values);
    }

    const documents = builder.count();
    const size = try builder.finishTo();
    try segment.flush();

    try out.print("indexed {d} documents ({d} lines skipped) from {d} bytes into a {d}-byte segment in {d:.0} ms\n", .{
        documents, skipped, read, size, milliseconds(start, io),
    });
    if (mistyped > 0) try out.print("{d} values were not of their column's kind and were left out\n", .{mistyped});
}

/// What a document has in a column, from its JSON. A value of the wrong kind counts as none
/// and is added to `mistyped`.
fn columnValue(scratch: std.mem.Allocator, kind: search.columns.Kind, maybe_value: ?std.json.Value, mistyped: *usize) !search.columns.Value {
    const value = maybe_value orelse return .none;
    if (value == .null) return .none;
    switch (kind) {
        .int => switch (value) {
            .integer => |number| return .{ .int = number },
            .bool => |yes| return .{ .int = @intFromBool(yes) },
            else => {},
        },
        .float => switch (value) {
            .integer => |number| return .{ .float = @floatFromInt(number) },
            .float => |number| return .{ .float = number },
            else => {},
        },
        .keyword => switch (value) {
            .string => |text| return .{ .keyword = text },
            .integer => |number| return .{ .keyword = try std.fmt.allocPrint(scratch, "{d}", .{number}) },
            .array => |items| {
                var texts: std.ArrayList([]const u8) = .empty;
                for (items.items) |item| {
                    if (item == .string) try texts.append(scratch, item.string) else mistyped.* += 1;
                }
                return if (texts.items.len == 0) .none else .{ .keywords = texts.items };
            },
            else => {},
        },
        .geo => if (value == .array and value.array.items.len == 2) {
            const lat = numberOf(value.array.items[0]);
            const lng = numberOf(value.array.items[1]);
            if (lat != null and lng != null and @abs(lat.?) <= 90 and @abs(lng.?) <= 180) return .{ .geo = .{ lat.?, lng.? } };
        },
    }
    mistyped.* += 1;
    return .none;
}

fn numberOf(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        else => null,
    };
}

/// The longest line of input that can be read: one document.
const max_line = 16 * 1024 * 1024;

/// The text to index for a JSON value: a string as it is, a number as written, the strings of
/// an array one per line. Anything else has no text.
fn textOf(scratch: std.mem.Allocator, maybe_value: ?std.json.Value) ![]const u8 {
    const value = maybe_value orelse return "";
    return switch (value) {
        .string => |text| text,
        .number_string => |text| text,
        .integer => |number| try std.fmt.allocPrint(scratch, "{d}", .{number}),
        .float => |number| try std.fmt.allocPrint(scratch, "{d}", .{number}),
        .array => |items| joined: {
            var text: std.ArrayList(u8) = .empty;
            for (items.items) |item| {
                if (item != .string) continue;
                try text.appendSlice(scratch, item.string);
                try text.append(scratch, '\n');
            }
            break :joined text.items;
        },
        else => "",
    };
}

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
        .search = .{ .typos = try args.number(u8, 3, 2) },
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

    // Run the search a few times and report the fastest, so the number is the search and not
    // the first touch of the file.
    var best: f64 = std.math.inf(f64);
    var result: search.query.Result = undefined;
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();
    for (0..5) |_| {
        _ = scratch.reset(.retain_capacity);
        const start = std.Io.Timestamp.now(io, .awake);
        result = try search.query.run(scratch.allocator(), segment, args.plain[1], options);
        best = @min(best, milliseconds(start, io));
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
    }
    for (result.facets) |facet| {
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
    if (options.group_by != null) try out.print("{d} groups, ", .{result.found_groups});
    try out.print("{d}{s} of {d} documents in {d:.3} ms\n", .{
        result.found, if (result.found_exact) "" else "+", segment.doc_count, best,
    });
}

/// Runs every line of a file as a query and prints, for each: the fastest of three runs in
/// milliseconds, how many documents came back, the query, and the best document.
fn bench(init: std.process.Init, out: *std.Io.Writer, args: Args) !void {
    const io = init.io;
    var opened = try Opened.init(init, args.plain[0]);
    defer opened.deinit(init);
    const segment = &opened.segment;
    const options = try optionsOf(init.arena.allocator(), args);

    const queries = try std.Io.Dir.cwd().readFileAlloc(io, args.plain[1], init.gpa, .unlimited);
    defer init.gpa.free(queries);
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();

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
