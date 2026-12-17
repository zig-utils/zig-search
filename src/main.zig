//! The zig-search command line.
//!
//!     zig-search version
//!     zig-search index <documents.jsonl> <segment> <field[,field...]>
//!     zig-search search <segment> <query> [limit] [typos]
//!
//! `index` reads one JSON object per line and writes a segment that indexes the named fields.
//! Documents are returned in the order they were read, so put the best ones first.
const std = @import("std");
const search = @import("search");
const cpu = @import("cpu.zig");

const usage =
    \\usage:
    \\  zig-search version
    \\  zig-search index <documents.jsonl> <segment> <field[,field...]>
    \\  zig-search search <segment> <query> [limit] [typos]
    \\  zig-search bench <segment> <queries.txt> [limit] [typos]
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var buffer: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const command: []const u8 = if (args.len > 1) args[1] else "version";

    if (std.mem.eql(u8, command, "version")) {
        try out.print("zig-search {f}\ncpu: {s}\n", .{ search.version, @tagName(cpu.detect()) });
    } else if (std.mem.eql(u8, command, "index") and args.len == 5) {
        try index(init, out, args[2], args[3], args[4]);
    } else if (std.mem.eql(u8, command, "search") and args.len >= 4 and args.len <= 6) {
        const limit = if (args.len > 4) try std.fmt.parseInt(usize, args[4], 10) else 10;
        const typos = if (args.len > 5) try std.fmt.parseInt(u8, args[5], 10) else 2;
        try query(init, out, args[2], args[3], limit, typos);
    } else if (std.mem.eql(u8, command, "bench") and args.len >= 4 and args.len <= 6) {
        const limit = if (args.len > 4) try std.fmt.parseInt(usize, args[4], 10) else 10;
        const typos = if (args.len > 5) try std.fmt.parseInt(u8, args[5], 10) else 2;
        try bench(init, out, args[2], args[3], limit, typos);
    } else {
        try out.writeAll(usage);
        try out.flush();
        std.process.exit(2);
    }
    try out.flush();
}

fn milliseconds(start: std.Io.Timestamp, io: std.Io) f64 {
    const nanoseconds = start.untilNow(io, .awake).toNanoseconds();
    return @as(f64, @floatFromInt(nanoseconds)) / std.time.ns_per_ms;
}

fn index(init: std.process.Init, out: *std.Io.Writer, input_path: []const u8, segment_path: []const u8, field_list: []const u8) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const start = std.Io.Timestamp.now(io, .awake);

    var names: std.ArrayList([]const u8) = .empty;
    var name_parts = std.mem.tokenizeScalar(u8, field_list, ',');
    while (name_parts.next()) |name| try names.append(arena, name);
    if (names.items.len == 0) return error.NoFields;
    const values = try arena.alloc([]const u8, names.items.len);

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
        _ = try builder.add(line, values);
    }

    const documents = builder.count();
    const size = try builder.finishTo();
    try segment.flush();

    try out.print("indexed {d} documents ({d} lines skipped) from {d} bytes into a {d}-byte segment in {d:.0} ms\n", .{
        documents, skipped, read, size, milliseconds(start, io),
    });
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

fn query(init: std.process.Init, out: *std.Io.Writer, segment_path: []const u8, text: []const u8, limit: usize, typos: u8) !void {
    const io = init.io;
    const file = try std.Io.Dir.cwd().openFile(io, segment_path, .{});
    defer file.close(io);
    var map = try file.createMemoryMap(io, .{
        .len = @intCast(try file.length(io)),
        .protection = .{ .read = true },
        .populate = false,
    });
    defer map.destroy(io);

    var segment = try search.segment.Segment.init(init.gpa, map.memory);
    defer segment.deinit(init.gpa);

    // Run the search a few times and report the fastest, so the number is the search and not
    // the first touch of the file.
    var best: f64 = std.math.inf(f64);
    var result: search.segment.SearchResult = undefined;
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();
    for (0..5) |_| {
        _ = scratch.reset(.retain_capacity);
        const start = std.Io.Timestamp.now(io, .awake);
        result = try segment.search(scratch.allocator(), text, .{ .limit = limit, .typos = typos });
        best = @min(best, milliseconds(start, io));
    }

    for (result.docs, result.scores) |doc, score| {
        try out.print("{d}\ttypos {d} proximity {d} attribute {d} inexact {d}\t{s}\n", .{
            doc, score.typos, score.proximity, score.attribute, score.inexact, segment.document(doc),
        });
    }
    try out.print("{d}{s} of {d} documents in {d:.3} ms\n", .{
        result.docs.len, if (result.exhaustive) "" else "+", segment.doc_count, best,
    });
}

/// Runs every line of a file as a query and prints, for each: the fastest of three runs in
/// milliseconds, how many documents came back, the query, and the best document.
fn bench(init: std.process.Init, out: *std.Io.Writer, segment_path: []const u8, queries_path: []const u8, limit: usize, typos: u8) !void {
    const io = init.io;
    const file = try std.Io.Dir.cwd().openFile(io, segment_path, .{});
    defer file.close(io);
    var map = try file.createMemoryMap(io, .{
        .len = @intCast(try file.length(io)),
        .protection = .{ .read = true },
        .populate = false,
    });
    defer map.destroy(io);
    var segment = try search.segment.Segment.init(init.gpa, map.memory);
    defer segment.deinit(init.gpa);

    const queries = try std.Io.Dir.cwd().readFileAlloc(io, queries_path, init.gpa, .unlimited);
    defer init.gpa.free(queries);
    var scratch = std.heap.ArenaAllocator.init(init.gpa);
    defer scratch.deinit();

    var lines = std.mem.splitScalar(u8, queries, '\n');
    while (lines.next()) |raw| {
        const text = std.mem.trim(u8, raw, " \t\r");
        if (text.len == 0) continue;
        var best: f64 = std.math.inf(f64);
        var result: search.segment.SearchResult = undefined;
        for (0..3) |_| {
            _ = scratch.reset(.retain_capacity);
            const start = std.Io.Timestamp.now(io, .awake);
            result = try segment.search(scratch.allocator(), text, .{ .limit = limit, .typos = typos });
            best = @min(best, milliseconds(start, io));
        }
        const top = if (result.docs.len > 0) segment.document(result.docs[0]) else "";
        try out.print("{d:.4}\t{d}\t{s}\t{s}\n", .{ best, result.docs.len, text, top });
    }
}
