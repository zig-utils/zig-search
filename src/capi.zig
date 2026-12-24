//! The C ABI. Every exported symbol carries a `_v1` suffix: a breaking change adds a `_v2`
//! symbol next to it instead of changing this one, so existing callers keep working.
//!
//! Rules:
//! - Status codes, never Zig errors, cross the boundary.
//! - Memory allocated here is only ever freed here, through `zig_search_free_v1`.
//! - No global mutable index state: every handle owns its own Collection and Io instance.
const std = @import("std");
const search = @import("search");

const Allocator = std.mem.Allocator;
const Collection = search.collection.Collection;
const Value = std.json.Value;
const gpa = std.heap.smp_allocator;

pub const Status = enum(i32) {
    ok = 0,
    invalid_argument = 1,
    not_found = 2,
    exists = 3,
    io_error = 4,
    out_of_memory = 5,
    internal = 6,
};

const Handle = struct {
    threaded: *std.Io.Threaded,
    collection: Collection,
    writer_lock: std.Io.Mutex = .init,
};

threadlocal var last_error_buf: [512]u8 = @splat(0);

fn clearError() void {
    last_error_buf[0] = 0;
}

fn setError(msg: []const u8) void {
    const n = @min(msg.len, last_error_buf.len - 1);
    @memcpy(last_error_buf[0..n], msg[0..n]);
    last_error_buf[n] = 0;
}

fn statusCodeFromErr(err: anyerror) Status {
    return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.FileNotFound, error.NoCollection => .not_found,
        error.CollectionExists, error.DestinationNotEmpty => .exists,
        error.InvalidFilter,
        error.InvalidRules,
        error.TooManyFields,
        error.InvalidVectorSpec,
        error.InvalidVectorIndex,
        error.UnknownColumn,
        error.WrongType,
        error.NoFields,
        error.NoId,
        error.NotAnObject,
        error.TooDeep,
        error.TooComplex,
        error.NameTooLong,
        error.DimensionMismatch,
        error.InvalidArgument,
        error.SyntaxError,
        error.UnexpectedToken,
        error.InvalidCharacter,
        error.Overflow,
        error.DuplicateField,
        error.UnexpectedEndOfInput,
        error.InvalidNumber,
        error.InvalidEnumTag,
        error.MissingField,
        error.UnknownField,
        error.LengthMismatch,
        => .invalid_argument,
        else => .io_error,
    };
}

fn statusFromErr(err: anyerror) Status {
    if (last_error_buf[0] == 0) setError(@errorName(err));
    return statusCodeFromErr(err);
}

export fn zig_search_version_v1() u32 {
    return search.versionNumber();
}

export fn zig_search_free_v1(ptr: ?[*]u8, len: usize) void {
    if (ptr) |p| {
        if (len > 0) gpa.free(p[0..len]);
    }
}

export fn zig_search_last_error_v1() [*:0]const u8 {
    return @ptrCast(&last_error_buf);
}

const SchemaColumnJson = struct { name: []const u8, type: []const u8 };
const SchemaVectorJson = struct {
    name: []const u8,
    dims: u16,
    metric: []const u8 = "cosine",
    quantization: []const u8 = "int8",
    m: u16 = 16,
    ef_construction: u16 = 128,
};
const SchemaTextJson = struct {
    split: []const u8 = "punctuation",
    separators: []const u8 = "",
    symbols: []const u8 = "",
    stem: []const u8 = "none",
    cjk_bigrams: bool = false,
};
const SchemaJson = struct {
    id: []const u8 = "id",
    fields: []const []const u8 = &.{},
    columns: []const SchemaColumnJson = &.{},
    vectors: []const SchemaVectorJson = &.{},
    text: SchemaTextJson = .{},
    sync: bool = true,
};

fn openImpl(path: []const u8, schema_c: ?[*:0]const u8) !*Handle {
    const threaded = try gpa.create(std.Io.Threaded);
    errdefer gpa.destroy(threaded);
    threaded.* = std.Io.Threaded.init(gpa, .{ .environ = .empty });
    errdefer threaded.deinit();
    const io = threaded.io();

    var sync_mode: bool = true;
    var parsed_schema: ?search.collection.Schema = null;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    if (schema_c) |sp| {
        const sbytes = std.mem.span(sp);
        if (sbytes.len > 0) {
            const parsed = try std.json.parseFromSliceLeaky(SchemaJson, arena.allocator(), sbytes, .{ .ignore_unknown_fields = true });
            sync_mode = parsed.sync;
            const cols = try arena.allocator().alloc(search.columns.Spec, parsed.columns.len);
            for (cols, parsed.columns) |*dst, c| {
                const kind = std.meta.stringToEnum(search.columns.Kind, c.type) orelse {
                    setError("unknown column type");
                    return error.InvalidArgument;
                };
                dst.* = .{ .name = c.name, .kind = kind };
            }
            const vecs = try arena.allocator().alloc(search.vector.Spec, parsed.vectors.len);
            for (vecs, parsed.vectors) |*dst, v| {
                const metric = std.meta.stringToEnum(search.vector.Metric, v.metric) orelse {
                    setError("unknown vector metric");
                    return error.InvalidArgument;
                };
                const quant = std.meta.stringToEnum(search.vector.Quantization, v.quantization) orelse {
                    setError("unknown vector quantization");
                    return error.InvalidArgument;
                };
                dst.* = .{
                    .name = v.name,
                    .dims = v.dims,
                    .metric = metric,
                    .quantization = quant,
                    .m = v.m,
                    .ef_construction = v.ef_construction,
                };
                try dst.validate();
            }
            const split = std.meta.stringToEnum(search.analysis.Split, parsed.text.split) orelse {
                setError("unknown split mode");
                return error.InvalidArgument;
            };
            const stem = search.stemmer.Language.parse(parsed.text.stem) orelse {
                setError("unknown stem language");
                return error.InvalidArgument;
            };
            parsed_schema = .{
                .id = parsed.id,
                .fields = parsed.fields,
                .columns = cols,
                .vectors = vecs,
                .text = .{
                    .split = split,
                    .separators = parsed.text.separators,
                    .index_symbols = parsed.text.symbols,
                    .stem = stem,
                    .cjk_bigrams = parsed.text.cjk_bigrams,
                },
            };
        }
    }

    const opts = search.collection.Options{ .sync = sync_mode, .background = false };
    var col = Collection.open(gpa, io, std.Io.Dir.cwd(), path, opts) catch |err| switch (err) {
        error.FileNotFound, error.NoCollection => blk: {
            const schema = parsed_schema orelse return err;
            break :blk try Collection.create(gpa, io, std.Io.Dir.cwd(), path, schema, opts);
        },
        else => return err,
    };
    errdefer col.close();
    try col.refresh();

    const handle = try gpa.create(Handle);
    handle.* = .{ .threaded = threaded, .collection = col };
    return handle;
}

export fn zig_search_open_v1(
    path_c: ?[*:0]const u8,
    schema_c: ?[*:0]const u8,
    out_handle: ?*?*Handle,
) i32 {
    clearError();
    const path_ptr = path_c orelse {
        setError("path is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const out = out_handle orelse {
        setError("out_handle is NULL");
        return @backingInt(Status.invalid_argument);
    };
    out.* = null;

    const path = std.mem.span(path_ptr);
    if (path.len == 0) {
        setError("path is empty");
        return @backingInt(Status.invalid_argument);
    }

    const handle = openImpl(path, schema_c) catch |err| {
        return @backingInt(statusFromErr(err));
    };
    out.* = handle;
    return @backingInt(Status.ok);
}

export fn zig_search_close_v1(handle: ?*Handle) void {
    const h = handle orelse return;
    h.collection.close();
    h.threaded.deinit();
    gpa.destroy(h.threaded);
    gpa.destroy(h);
}

export fn zig_search_put_v1(handle: ?*Handle, json_ptr: ?[*]const u8, json_len: usize) i32 {
    clearError();
    const h = handle orelse {
        setError("handle is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const ptr = json_ptr orelse {
        setError("json_ptr is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const data = std.mem.trim(u8, ptr[0..json_len], " \t\r\n");
    if (data.len == 0) return @backingInt(Status.ok);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Parse into individual JSON document slices: supports NDJSON and pretty-printed single JSON objects.
    // Pre-validates every document before mutating the collection so bad batches never leave partial writes.
    var docs: std.ArrayList([]const u8) = .empty;
    var single_pretty = false;
    if (std.mem.indexOfScalar(u8, data, '\n') != null) {
        // Check if the first non-empty line is itself a complete JSON object; if not, treat the payload as one pretty-printed object.
        var it = std.mem.tokenizeScalar(u8, data, '\n');
        const first = std.mem.trim(u8, it.next().?, " \t\r");
        if (first.len > 0 and first[0] == '{' and first[first.len - 1] != '}') {
            single_pretty = true;
        }
    }
    if (single_pretty or std.mem.indexOfScalar(u8, data, '\n') == null) {
        _ = (search.document.idOf(a, h.collection.schema, data) catch |err| return @backingInt(statusFromErr(err))) orelse {
            setError("a document is not a JSON object with an id");
            return @backingInt(Status.invalid_argument);
        };
        docs.append(a, data) catch return @backingInt(Status.out_of_memory);
    } else {
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            _ = (search.document.idOf(a, h.collection.schema, line) catch |err| return @backingInt(statusFromErr(err))) orelse {
                setError("a document is not a JSON object with an id");
                return @backingInt(Status.invalid_argument);
            };
            docs.append(a, line) catch return @backingInt(Status.out_of_memory);
        }
    }

    h.writer_lock.lockUncancelable(h.threaded.io());
    defer h.writer_lock.unlock(h.threaded.io());
    var batch = h.collection.beginBatch();
    defer batch.end();
    for (docs.items) |doc| {
        batch.put(doc) catch |err| return @backingInt(statusFromErr(err));
    }
    return @backingInt(Status.ok);
}

export fn zig_search_delete_v1(handle: ?*Handle, id_ptr: ?[*]const u8, id_len: usize) i32 {
    clearError();
    const h = handle orelse {
        setError("handle is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const ptr = id_ptr orelse {
        setError("id_ptr is NULL");
        return @backingInt(Status.invalid_argument);
    };
    if (id_len == 0) {
        setError("id is empty");
        return @backingInt(Status.invalid_argument);
    }
    h.writer_lock.lockUncancelable(h.threaded.io());
    defer h.writer_lock.unlock(h.threaded.io());
    _ = h.collection.delete(ptr[0..id_len]) catch |err| return @backingInt(statusFromErr(err));
    return @backingInt(Status.ok);
}

export fn zig_search_commit_v1(handle: ?*Handle) i32 {
    clearError();
    const h = handle orelse {
        setError("handle is NULL");
        return @backingInt(Status.invalid_argument);
    };
    h.writer_lock.lockUncancelable(h.threaded.io());
    defer h.writer_lock.unlock(h.threaded.io());
    h.collection.commit() catch |err| return @backingInt(statusFromErr(err));
    h.collection.refresh() catch |err| return @backingInt(statusFromErr(err));
    return @backingInt(Status.ok);
}

export fn zig_search_optimize_v1(handle: ?*Handle) i32 {
    clearError();
    const h = handle orelse {
        setError("handle is NULL");
        return @backingInt(Status.invalid_argument);
    };
    h.writer_lock.lockUncancelable(h.threaded.io());
    defer h.writer_lock.unlock(h.threaded.io());
    h.collection.optimize() catch |err| return @backingInt(statusFromErr(err));
    h.collection.refresh() catch |err| return @backingInt(statusFromErr(err));
    return @backingInt(Status.ok);
}

export fn zig_search_get_v1(
    handle: ?*Handle,
    id_ptr: ?[*]const u8,
    id_len: usize,
    out_json: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    clearError();
    const h = handle orelse {
        setError("handle is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const ptr = id_ptr orelse {
        setError("id_ptr is NULL");
        return @backingInt(Status.invalid_argument);
    };
    if (id_len == 0) {
        setError("id is empty");
        return @backingInt(Status.invalid_argument);
    }
    const oj = out_json orelse {
        setError("out_json is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const ol = out_len orelse {
        setError("out_len is NULL");
        return @backingInt(Status.invalid_argument);
    };
    oj.* = null;
    ol.* = 0;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const doc = (h.collection.get(arena.allocator(), ptr[0..id_len]) catch |err| return @backingInt(statusFromErr(err))) orelse {
        return @backingInt(Status.not_found);
    };
    const copy = gpa.dupe(u8, doc) catch return @backingInt(Status.out_of_memory);
    oj.* = copy.ptr;
    ol.* = copy.len;
    return @backingInt(Status.ok);
}

const QueryVectorJson = struct {
    field: []const u8,
    values: []const f32,
    k: ?usize = null,
    ef: usize = 96,
    max_distance: ?f32 = null,
};

const QueryHybridJson = struct {
    alpha: f32 = 0.5,
    rrf_k: f32 = 60.0,
    candidates: usize = 64,
    method: ?[]const u8 = null,
};

const QueryJson = struct {
    q: []const u8 = "",
    limit: usize = 10,
    offset: usize = 0,
    typos: u8 = 2,
    prefix: bool = true,
    bm25: bool = false,
    infix: ?[]const u8 = null,
    drop_words: bool = true,
    split_join: bool = true,
    explain: bool = false,
    timeout_ms: ?u64 = null,
    fields: []const []const u8 = &.{},
    field_weights: []const f32 = &.{},
    without: []const []const u8 = &.{},
    only: ?[]const []const u8 = null,
    filter: ?[]const u8 = null,
    sort: []const []const u8 = &.{},
    facets: []const []const u8 = &.{},
    group_by: ?[]const u8 = null,
    group_limit: usize = 1,
    count: bool = false,
    vector: ?QueryVectorJson = null,
    hybrid: ?QueryHybridJson = null,
};

fn parseSortSpec(s: []const u8) !search.query.SortBy {
    if (s.len == 0) return error.InvalidFilter;
    if (std.mem.eql(u8, s, "relevance")) return .relevance;
    if (std.mem.indexOfScalar(u8, s, '@')) |at| {
        const desc = s[0] == '-';
        const col = if (desc) s[1..at] else s[0..at];
        if (col.len == 0) return error.InvalidFilter;
        const coords = s[at + 1 ..];
        const colon = std.mem.indexOfScalar(u8, coords, ':') orelse return error.InvalidFilter;
        const lat = std.fmt.parseFloat(f64, coords[0..colon]) catch return error.InvalidFilter;
        const lng = std.fmt.parseFloat(f64, coords[colon + 1 ..]) catch return error.InvalidFilter;
        if (!std.math.isFinite(lat) or !std.math.isFinite(lng) or lat < -90.0 or lat > 90.0 or lng < -180.0 or lng > 180.0) {
            return error.InvalidFilter;
        }
        return .{ .distance = .{ .column = col, .from = .{ lat, lng }, .descending = desc } };
    }
    if (std.mem.lastIndexOfScalar(u8, s, ':')) |colon| {
        const col = s[0..colon];
        const dir = s[colon + 1 ..];
        if (col.len == 0) return error.InvalidFilter;
        if (std.mem.eql(u8, dir, "desc")) return .{ .column = .{ .name = col, .descending = true } };
        if (std.mem.eql(u8, dir, "asc")) return .{ .column = .{ .name = col, .descending = false } };
        return error.InvalidFilter;
    }
    if (s[0] == '-') {
        if (s.len == 1) return error.InvalidFilter;
        return .{ .column = .{ .name = s[1..], .descending = true } };
    }
    return .{ .column = .{ .name = s, .descending = false } };
}

fn appendJsonFloat(a: std.mem.Allocator, out: *std.ArrayList(u8), v: f64) !void {
    if (std.math.isFinite(v)) {
        try out.print(a, "{d}", .{v});
    } else {
        try out.appendSlice(a, "null");
    }
}

fn appendJsonFloat6(a: std.mem.Allocator, out: *std.ArrayList(u8), v: f32) !void {
    if (std.math.isFinite(v)) {
        try out.print(a, "{d:.6}", .{v});
    } else {
        try out.appendSlice(a, "null");
    }
}

fn appendU64(a: std.mem.Allocator, out: *std.ArrayList(u8), value: u64) !void {
    var buf: [20]u8 = undefined;
    var i: usize = buf.len;
    var n = value;
    while (true) {
        i -= 1;
        buf[i] = @intCast('0' + (n % 10));
        n /= 10;
        if (n == 0) break;
    }
    try out.appendSlice(a, buf[i..]);
}

fn appendJsonStr(a: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    try out.ensureUnusedCapacity(a, bytes.len + 2);
    out.appendAssumeCapacity('"');
    var start: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const byte = bytes[i];
        if (byte >= 0x20 and byte != '"' and byte != '\\') continue;
        if (i > start) try out.appendSlice(a, bytes[start..i]);
        switch (byte) {
            '"' => try out.appendSlice(a, "\\\""),
            '\\' => try out.appendSlice(a, "\\\\"),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            '\t' => try out.appendSlice(a, "\\t"),
            else => try out.print(a, "\\u{x:0>4}", .{byte}),
        }
        start = i + 1;
    }
    if (start < bytes.len) try out.appendSlice(a, bytes[start..]);
    try out.append(a, '"');
}

fn parseQueryFast(a: std.mem.Allocator, raw: []const u8) !?QueryJson {
    var i: usize = 0;
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
    if (i >= raw.len or raw[i] != '{') return null;
    i += 1;
    var q = QueryJson{};
    var seen_mask: u32 = 0;
    var expect_field = false;
    while (true) {
        while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
        if (i >= raw.len) return null;
        if (raw[i] == '}') {
            if (expect_field) return null; // Reject trailing comma
            i += 1;
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
            return if (i == raw.len) q else null;
        }
        if (raw[i] != '"') return null;
        i += 1;
        const ks = i;
        while (i < raw.len and raw[i] != '"' and raw[i] != '\\' and raw[i] >= 0x20) : (i += 1) {}
        if (i >= raw.len or raw[i] != '"') return null;
        const key = raw[ks..i];
        i += 1;
        while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
        if (i >= raw.len or raw[i] != ':') return null;
        i += 1;
        while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
        if (i >= raw.len) return null;

        var bit: u32 = 0;
        if (raw[i] == '"') {
            i += 1;
            const vs = i;
            while (i < raw.len and raw[i] != '"' and raw[i] != '\\' and raw[i] >= 0x20) : (i += 1) {}
            if (i >= raw.len or raw[i] != '"') return null;
            const sv = raw[vs..i];
            i += 1;
            if (std.mem.eql(u8, key, "q")) {
                bit = 1 << 0;
                q.q = sv;
            } else if (std.mem.eql(u8, key, "filter")) {
                bit = 1 << 1;
                q.filter = sv;
            } else if (std.mem.eql(u8, key, "group_by")) {
                bit = 1 << 2;
                q.group_by = sv;
            } else return null;
        } else if (raw[i] == '[') {
            i += 1;
            var list: std.ArrayList([]const u8) = .empty;
            var expect_elem = false;
            while (true) {
                while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
                if (i >= raw.len) return null;
                if (raw[i] == ']') {
                    if (expect_elem) return null; // Reject trailing comma
                    i += 1;
                    break;
                }
                if (raw[i] != '"') return null;
                i += 1;
                const es = i;
                while (i < raw.len and raw[i] != '"' and raw[i] != '\\' and raw[i] >= 0x20) : (i += 1) {}
                if (i >= raw.len or raw[i] != '"') return null;
                try list.append(a, raw[es..i]);
                i += 1;
                while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
                if (i >= raw.len) return null;
                if (raw[i] == ',') {
                    i += 1;
                    expect_elem = true;
                    continue;
                }
                if (raw[i] == ']') {
                    i += 1;
                    break;
                }
                return null;
            }
            if (std.mem.eql(u8, key, "fields")) {
                bit = 1 << 3;
                q.fields = list.items;
            } else if (std.mem.eql(u8, key, "sort")) {
                bit = 1 << 4;
                q.sort = list.items;
            } else if (std.mem.eql(u8, key, "facets")) {
                bit = 1 << 5;
                q.facets = list.items;
            } else return null;
        } else if (raw[i] >= '0' and raw[i] <= '9') {
            const ns = i;
            while (i < raw.len and raw[i] >= '0' and raw[i] <= '9') : (i += 1) {}
            // Reject leading zeros (RFC 8259) or floats/exponents (defer to std.json).
            if (raw[ns] == '0' and i - ns > 1) return null;
            if (i < raw.len and (raw[i] == '.' or raw[i] == 'e' or raw[i] == 'E')) return null;
            const num = std.fmt.parseInt(usize, raw[ns..i], 10) catch return null;
            if (std.mem.eql(u8, key, "limit")) {
                bit = 1 << 6;
                q.limit = num;
            } else if (std.mem.eql(u8, key, "offset")) {
                bit = 1 << 7;
                q.offset = num;
            } else if (std.mem.eql(u8, key, "typos")) {
                if (num > 255) return null;
                bit = 1 << 8;
                q.typos = @intCast(num);
            } else if (std.mem.eql(u8, key, "group_limit")) {
                bit = 1 << 9;
                q.group_limit = num;
            } else return null;
        } else if (std.mem.startsWith(u8, raw[i..], "true")) {
            i += 4;
            if (std.mem.eql(u8, key, "prefix")) {
                bit = 1 << 10;
                q.prefix = true;
            } else if (std.mem.eql(u8, key, "count")) {
                bit = 1 << 11;
                q.count = true;
            } else return null;
        } else if (std.mem.startsWith(u8, raw[i..], "false")) {
            i += 5;
            if (std.mem.eql(u8, key, "prefix")) {
                bit = 1 << 10;
                q.prefix = false;
            } else if (std.mem.eql(u8, key, "count")) {
                bit = 1 << 11;
                q.count = false;
            } else return null;
        } else return null;

        if ((seen_mask & bit) != 0) return null; // Reject duplicate keys (defer to std.json)
        seen_mask |= bit;

        while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
        if (i >= raw.len) return null;
        if (raw[i] == ',') {
            i += 1;
            expect_field = true;
            continue;
        }
        if (raw[i] == '}') {
            i += 1;
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\r' or raw[i] == '\n')) : (i += 1) {}
            return if (i == raw.len) q else null;
        }
        return null;
    }
}

/// What follows the hits, which every kind of search has: whether it was cut short, the
/// groups and the facets.
fn writeRest(a: std.mem.Allocator, out: *std.ArrayList(u8), res: anytype, grouped: bool) !void {
    if (res.partial) {
        try out.appendSlice(a, ",\"partial\":true");
    }
    if (grouped) {
        try out.appendSlice(a, ",\"found_groups\":");
        try appendU64(a, out, res.found_groups);
        try out.appendSlice(a, ",\"groups\":[");
        for (res.groups, 0..) |g, gi| {
            if (gi > 0) try out.append(a, ',');
            try out.appendSlice(a, "{\"first\":");
            try appendU64(a, out, g.first);
            try out.appendSlice(a, ",\"len\":");
            try appendU64(a, out, g.len);
            try out.appendSlice(a, ",\"total\":");
            try appendU64(a, out, if (g.total > 0) g.total else g.len);
            try out.append(a, '}');
        }
        try out.append(a, ']');
    }
    if (res.facets.len > 0) {
        try out.appendSlice(a, ",\"facets\":[");
        for (res.facets, 0..) |facet, fi| {
            if (fi > 0) try out.append(a, ',');
            try out.appendSlice(a, "{\"column\":");
            try appendJsonStr(a, out, facet.column);
            try out.appendSlice(a, ",\"distinct\":");
            try appendU64(a, out, facet.distinct);
            try out.appendSlice(a, ",\"values\":[");
            for (facet.values, 0..) |fv, vi| {
                if (vi > 0) try out.append(a, ',');
                try out.appendSlice(a, "{\"value\":");
                switch (fv.value) {
                    .keyword => |s| try appendJsonStr(a, out, s),
                    .int => |n| try out.print(a, "{d}", .{n}),
                    .float => |f| if (std.math.isFinite(f)) try out.print(a, "{d}", .{f}) else try out.appendSlice(a, "null"),
                }
                try out.appendSlice(a, ",\"count\":");
                try appendU64(a, out, fv.count);
                try out.append(a, '}');
            }
            try out.append(a, ']');
            if (facet.stats) |st| if (st.count > 0) {
                try out.appendSlice(a, ",\"stats\":{\"min\":");
                try appendJsonFloat(a, out, st.min);
                try out.appendSlice(a, ",\"max\":");
                try appendJsonFloat(a, out, st.max);
                try out.appendSlice(a, ",\"sum\":");
                try appendJsonFloat(a, out, st.sum);
                try out.appendSlice(a, ",\"avg\":");
                try appendJsonFloat(a, out, st.sum / @as(f64, @floatFromInt(st.count)));
                try out.appendSlice(a, ",\"count\":");
                try appendU64(a, out, st.count);
                try out.append(a, '}');
            };
            try out.append(a, '}');
        }
        try out.append(a, ']');
    }
}

fn searchImpl(h: *Handle, query_bytes: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const parsed = if (query_bytes.len == 0) QueryJson{} else (try parseQueryFast(a, query_bytes)) orelse try std.json.parseFromSliceLeaky(QueryJson, a, query_bytes, .{ .ignore_unknown_fields = true });

    const infix_mode: search.segment.Infix = if (parsed.infix) |m| blk: {
        if (std.ascii.eqlIgnoreCase(m, "always")) break :blk .always;
        if (std.ascii.eqlIgnoreCase(m, "fallback")) break :blk .fallback;
        if (std.ascii.eqlIgnoreCase(m, "off")) break :blk .off;
        setError("unknown infix mode");
        return error.InvalidArgument;
    } else .off;

    var group_fields: std.ArrayList([]const u8) = .empty;
    if (parsed.group_by) |given| {
        var names = std.mem.splitScalar(u8, given, ',');
        while (names.next()) |raw| {
            const name = std.mem.trim(u8, raw, " ");
            if (name.len > 0) try group_fields.append(a, name);
        }
    }
    const grouped = group_fields.items.len > 0;
    var opts = search.query.Options{
        .search = .{
            .fields = parsed.fields,
            .field_weights = parsed.field_weights,
            .prefix = parsed.prefix,
            .typos = parsed.typos,
            .bm25 = parsed.bm25,
            .infix = infix_mode,
            .drop_words = parsed.drop_words,
            .split_join = parsed.split_join,
        },
        .limit = parsed.limit,
        .offset = parsed.offset,
        .group_by_fields = group_fields.items,
        .group_limit = @max(parsed.group_limit, 1),
        .count = parsed.count,
        .without = parsed.without,
        .only = parsed.only,
    };
    const DeadlineCtx = struct {
        io: std.Io,
        start: std.Io.Timestamp,
        limit_ns: i96,

        fn expired(ctx: *const anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.start.untilNow(self.io, .awake).toNanoseconds() >= self.limit_ns;
        }
    };
    var deadline_ctx: DeadlineCtx = undefined;
    if (parsed.timeout_ms) |ms| {
        if (ms > 0) {
            deadline_ctx = .{
                .io = h.threaded.io(),
                .start = std.Io.Timestamp.now(h.threaded.io(), .awake),
                .limit_ns = @as(i96, ms) * std.time.ns_per_ms,
            };
            opts.deadline = .{ .context = &deadline_ctx, .expired = DeadlineCtx.expired };
        }
    }
    if (parsed.filter) |flt| if (flt.len > 0) {
        opts.filter = try search.filter.parse(a, flt, null);
    };
    if (parsed.sort.len > 0) {
        const sorts = try a.alloc(search.query.SortBy, parsed.sort.len);
        for (sorts, parsed.sort) |*slot, s| slot.* = try parseSortSpec(s);
        opts.sort = sorts;
    }
    if (parsed.facets.len > 0) {
        const facets = try a.alloc(search.query.FacetRequest, parsed.facets.len);
        for (facets, parsed.facets) |*slot, f| slot.* = .{ .column = f };
        opts.facets = facets;
    }

    var out: std.ArrayList(u8) = .empty;

    if (parsed.vector) |vec| {
        if (parsed.q.len > 0 or parsed.hybrid != null) {
            const hyb = parsed.hybrid orelse QueryHybridJson{};
            const method: search.vector.FusionMethod = if (hyb.method) |m| blk: {
                if (std.ascii.eqlIgnoreCase(m, "linear_minmax") or std.ascii.eqlIgnoreCase(m, "minmax")) break :blk .linear_minmax;
                if (std.ascii.eqlIgnoreCase(m, "dbsf")) break :blk .dbsf;
                if (std.ascii.eqlIgnoreCase(m, "rrf")) break :blk .rrf;
                setError("unknown hybrid method");
                return error.InvalidArgument;
            } else .rrf;
            const hres = try h.collection.hybridFind(a, parsed.q, vec.field, vec.values, .{
                .query = opts,
                .ef = vec.ef,
                .max_distance = vec.max_distance,
                .candidates = hyb.candidates,
                .fusion = .{ .alpha = hyb.alpha, .rrf_k = hyb.rrf_k, .method = method },
            });
            try out.print(a, "{{\"found\":{d},\"found_exact\":{},\"hits\":[", .{ hres.found, hres.found_exact });
            for (hres.hits, 0..) |hit, i| {
                if (i > 0) try out.append(a, ',');
                try out.appendSlice(a, "{\"document\":");
                try out.appendSlice(a, hit.document);
                try out.appendSlice(a, ",\"hybrid_score\":");
                try appendJsonFloat6(a, &out, hit.score);
                if (hit.vector_distance) |d| {
                    try out.appendSlice(a, ",\"vector_distance\":");
                    try appendJsonFloat6(a, &out, d);
                }
                try out.append(a, '}');
            }
            try out.append(a, ']');
            try writeRest(a, &out, hres, grouped);
            try out.append(a, '}');
            return gpa.dupe(u8, out.items);
        }
        const vres = try h.collection.vectorFind(a, vec.field, vec.values, .{
            .filter = opts.filter,
            .k = vec.k orelse opts.limit,
            .offset = opts.offset,
            .ef = vec.ef,
            .max_distance = vec.max_distance,
            .only = opts.only,
            .without = opts.without,
            .facets = opts.facets,
            .group_by_fields = opts.group_by_fields,
            .group_limit = opts.group_limit,
            .deadline = opts.deadline,
        });
        try out.print(a, "{{\"found\":{d},\"found_exact\":{},\"hits\":[", .{ vres.found, vres.found_exact });
        for (vres.hits, 0..) |hit, i| {
            if (i > 0) try out.append(a, ',');
            try out.appendSlice(a, "{\"document\":");
            try out.appendSlice(a, hit.document);
            try out.appendSlice(a, ",\"vector_distance\":");
            try appendJsonFloat6(a, &out, hit.distance);
            try out.append(a, '}');
        }
        try out.append(a, ']');
        try writeRest(a, &out, vres, grouped);
        try out.append(a, '}');
        return gpa.dupe(u8, out.items);
    }

    const res = try h.collection.find(a, parsed.q, opts);
    var est: usize = 96;
    for (res.hits) |hit| est += hit.document.len + 96;
    try out.ensureTotalCapacity(a, est);
    try out.appendSlice(a, "{\"found\":");
    try appendU64(a, &out, res.found);
    try out.appendSlice(a, if (res.found_exact) ",\"found_exact\":true,\"hits\":[" else ",\"found_exact\":false,\"hits\":[");
    for (res.hits, 0..) |hit, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"document\":");
        try out.appendSlice(a, hit.document);
        try out.appendSlice(a, ",\"score\":{\"missing\":");
        try appendU64(a, &out, hit.score.missing);
        try out.appendSlice(a, ",\"typos\":");
        try appendU64(a, &out, hit.score.typos);
        try out.appendSlice(a, ",\"proximity\":");
        try appendU64(a, &out, hit.score.proximity);
        try out.appendSlice(a, ",\"attribute\":");
        try appendU64(a, &out, hit.score.attribute);
        try out.appendSlice(a, ",\"inexact\":");
        try appendU64(a, &out, hit.score.inexact);
        try out.append(a, '}');
        if (parsed.explain) {
            if (try search.document.idOf(a, h.collection.schema, hit.document)) |doc_id| {
                if (try h.collection.explain(a, parsed.q, doc_id, opts.search)) |exp| {
                    try out.print(a, ",\"_explain\":{{\"score_key\":{d},\"bm25_total\":{d:.6},\"words\":[", .{ exp.score_key, exp.bm25_total });
                    for (exp.words, 0..) |w, wi| {
                        if (wi > 0) try out.append(a, ',');
                        try out.appendSlice(a, "{\"word\":");
                        try appendJsonStr(a, &out, w.word);
                        try out.appendSlice(a, ",\"field\":");
                        try appendJsonStr(a, &out, w.field);
                        try out.print(a, ",\"df\":{d},\"idf\":{d:.6},\"tf\":{d},\"typos\":{d},\"exact\":{},\"bm25\":{d:.6}}}", .{
                            w.df, w.idf, w.tf, w.typos, w.exact, w.bm25,
                        });
                    }
                    try out.appendSlice(a, "]}");
                }
            }
        }
        try out.append(a, '}');
    }
    try out.append(a, ']');
    try writeRest(a, &out, res, grouped);
    try out.append(a, '}');
    return gpa.dupe(u8, out.items);
}

export fn zig_search_search_v1(
    handle: ?*Handle,
    query_ptr: ?[*]const u8,
    query_len: usize,
    out_json: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    clearError();
    const h = handle orelse {
        setError("handle is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const oj = out_json orelse {
        setError("out_json is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const ol = out_len orelse {
        setError("out_len is NULL");
        return @backingInt(Status.invalid_argument);
    };
    oj.* = null;
    ol.* = 0;

    const query_bytes: []const u8 = if (query_ptr) |p| p[0..query_len] else "";
    const result = searchImpl(h, query_bytes) catch |err| return @backingInt(statusFromErr(err));
    oj.* = result.ptr;
    ol.* = result.len;
    return @backingInt(Status.ok);
}

export fn zig_search_stats_v1(
    handle: ?*Handle,
    out_json: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    clearError();
    const h = handle orelse {
        setError("handle is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const oj = out_json orelse {
        setError("out_json is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const ol = out_len orelse {
        setError("out_len is NULL");
        return @backingInt(Status.invalid_argument);
    };
    oj.* = null;
    ol.* = 0;

    const st = h.collection.stats();
    const buf = std.fmt.allocPrint(gpa, "{{\"documents\":{d},\"segments\":{d},\"fresh\":{d},\"removed\":{d}}}", .{
        st.documents, st.segments, st.fresh, st.removed,
    }) catch return @backingInt(Status.out_of_memory);
    oj.* = buf.ptr;
    ol.* = buf.len;
    return @backingInt(Status.ok);
}

export fn zig_search_snapshot_v1(handle: ?*Handle, dest_c: ?[*:0]const u8) i32 {
    clearError();
    const h = handle orelse {
        setError("handle is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const dest_ptr = dest_c orelse {
        setError("dest_path is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const dest = std.mem.span(dest_ptr);
    if (dest.len == 0) {
        setError("dest_path is empty");
        return @backingInt(Status.invalid_argument);
    }

    h.writer_lock.lockUncancelable(h.threaded.io());
    defer h.writer_lock.unlock(h.threaded.io());
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    _ = search.snapshot.create(arena.allocator(), h.threaded.io(), &h.collection, std.Io.Dir.cwd(), dest) catch |err| {
        return @backingInt(statusFromErr(err));
    };
    return @backingInt(Status.ok);
}

export fn zig_search_restore_v1(snapshot_c: ?[*:0]const u8, dest_c: ?[*:0]const u8) i32 {
    clearError();
    const snap_ptr = snapshot_c orelse {
        setError("snapshot_path is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const dest_ptr = dest_c orelse {
        setError("dest_path is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const snap = std.mem.span(snap_ptr);
    const dest = std.mem.span(dest_ptr);
    if (snap.len == 0 or dest.len == 0) {
        setError("snapshot_path or dest_path is empty");
        return @backingInt(Status.invalid_argument);
    }
    var threaded = std.Io.Threaded.init(gpa, .{ .environ = .empty });
    defer threaded.deinit();
    search.snapshot.restore(threaded.io(), std.Io.Dir.cwd(), snap, std.Io.Dir.cwd(), dest) catch |err| {
        return @backingInt(statusFromErr(err));
    };
    return @backingInt(Status.ok);
}

export fn zig_search_schema_v1(
    handle: ?*Handle,
    out_json: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    clearError();
    const h = handle orelse {
        setError("handle is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const oj = out_json orelse {
        setError("out_json is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const ol = out_len orelse {
        setError("out_len is NULL");
        return @backingInt(Status.invalid_argument);
    };
    oj.* = null;
    ol.* = 0;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const s = h.collection.schema;
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, "{\"id\":") catch return @backingInt(Status.out_of_memory);
    appendJsonStr(a, &out, s.id) catch return @backingInt(Status.out_of_memory);
    out.appendSlice(a, ",\"fields\":[") catch return @backingInt(Status.out_of_memory);
    for (s.fields, 0..) |f, i| {
        if (i > 0) out.append(a, ',') catch return @backingInt(Status.out_of_memory);
        appendJsonStr(a, &out, f) catch return @backingInt(Status.out_of_memory);
    }
    out.appendSlice(a, "],\"columns\":[") catch return @backingInt(Status.out_of_memory);
    for (s.columns, 0..) |c, i| {
        if (i > 0) out.append(a, ',') catch return @backingInt(Status.out_of_memory);
        out.appendSlice(a, "{\"name\":") catch return @backingInt(Status.out_of_memory);
        appendJsonStr(a, &out, c.name) catch return @backingInt(Status.out_of_memory);
        out.print(a, ",\"type\":\"{s}\"}}", .{@tagName(c.kind)}) catch return @backingInt(Status.out_of_memory);
    }
    out.appendSlice(a, "],\"vectors\":[") catch return @backingInt(Status.out_of_memory);
    for (s.vectors, 0..) |v, i| {
        if (i > 0) out.append(a, ',') catch return @backingInt(Status.out_of_memory);
        out.appendSlice(a, "{\"name\":") catch return @backingInt(Status.out_of_memory);
        appendJsonStr(a, &out, v.name) catch return @backingInt(Status.out_of_memory);
        out.print(a, ",\"dims\":{d},\"metric\":\"{s}\",\"quantization\":\"{s}\",\"m\":{d},\"ef_construction\":{d}}}", .{
            v.dims, @tagName(v.metric), @tagName(v.quantization), v.m, v.ef_construction,
        }) catch return @backingInt(Status.out_of_memory);
    }
    out.print(a, "],\"text\":{{\"split\":\"{s}\",\"stem\":\"{s}\",\"cjk_bigrams\":{},\"separators\":", .{
        @tagName(s.text.split), @tagName(s.text.stem), s.text.cjk_bigrams,
    }) catch return @backingInt(Status.out_of_memory);
    appendJsonStr(a, &out, s.text.separators) catch return @backingInt(Status.out_of_memory);
    out.appendSlice(a, ",\"symbols\":") catch return @backingInt(Status.out_of_memory);
    appendJsonStr(a, &out, s.text.index_symbols) catch return @backingInt(Status.out_of_memory);
    out.appendSlice(a, "}}") catch return @backingInt(Status.out_of_memory);

    const copy = gpa.dupe(u8, out.items) catch return @backingInt(Status.out_of_memory);
    oj.* = copy.ptr;
    ol.* = copy.len;
    return @backingInt(Status.ok);
}

export fn zig_search_page_v1(
    handle: ?*Handle,
    cursor_c: ?[*:0]const u8,
    limit: usize,
    out_json: ?*?[*]u8,
    out_len: ?*usize,
) i32 {
    clearError();
    const h = handle orelse {
        setError("handle is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const oj = out_json orelse {
        setError("out_json is NULL");
        return @backingInt(Status.invalid_argument);
    };
    const ol = out_len orelse {
        setError("out_len is NULL");
        return @backingInt(Status.invalid_argument);
    };
    oj.* = null;
    ol.* = 0;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const from: ?search.collection.Cursor = if (cursor_c) |cp| blk: {
        const s = std.mem.span(cp);
        if (s.len == 0) break :blk null;
        break :blk search.collection.Cursor.parse(s) orelse {
            setError("invalid cursor");
            return @backingInt(Status.invalid_argument);
        };
    } else null;
    const eff_limit = if (limit == 0) 100 else limit;
    const pg = h.collection.page(a, from, eff_limit, 16 * 1024 * 1024) catch |err| {
        return @backingInt(statusFromErr(err));
    };
    var out: std.ArrayList(u8) = .empty;
    out.appendSlice(a, "{\"documents\":[") catch return @backingInt(Status.out_of_memory);
    for (pg.documents, 0..) |doc, i| {
        if (i > 0) out.append(a, ',') catch return @backingInt(Status.out_of_memory);
        out.appendSlice(a, doc) catch return @backingInt(Status.out_of_memory);
    }
    out.appendSlice(a, "],\"next\":") catch return @backingInt(Status.out_of_memory);
    if (pg.next) |next_cur| {
        const formatted = std.fmt.allocPrint(a, "{f}", .{next_cur}) catch return @backingInt(Status.out_of_memory);
        appendJsonStr(a, &out, formatted) catch return @backingInt(Status.out_of_memory);
    } else {
        out.appendSlice(a, "null") catch return @backingInt(Status.out_of_memory);
    }
    out.append(a, '}') catch return @backingInt(Status.out_of_memory);

    const copy = gpa.dupe(u8, out.items) catch return @backingInt(Status.out_of_memory);
    oj.* = copy.ptr;
    ol.* = copy.len;
    return @backingInt(Status.ok);
}

test "version and collection lifecycle through the C ABI" {
    try std.testing.expectEqual(search.versionNumber(), zig_search_version_v1());

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const raw_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/capi_col", .{tmp.sub_path});
    path_buf[raw_path.len] = 0;
    const dir_path: [*:0]const u8 = @ptrCast(path_buf[0..raw_path.len :0]);

    var handle: ?*Handle = null;
    const schema = "{\"fields\":[\"title\"],\"columns\":[{\"name\":\"year\",\"type\":\"int\"}],\"sync\":false}";
    try std.testing.expectEqual(@as(c_int, 0), zig_search_open_v1(dir_path, schema, &handle));
    defer zig_search_close_v1(handle);

    const docs = "{\"id\":\"1\",\"title\":\"The Hobbit\",\"year\":1937}\n{\"id\":\"2\",\"title\":\"Dune\",\"year\":1965}\n";
    try std.testing.expectEqual(@as(c_int, 0), zig_search_put_v1(handle, docs.ptr, docs.len));
    try std.testing.expectEqual(@as(c_int, 0), zig_search_commit_v1(handle));

    var out: ?[*]u8 = null;
    var out_len: usize = 0;
    const q = "{\"q\":\"hobbit\",\"filter\":\"year < 1950\",\"facets\":[\"year\"]}";
    try std.testing.expectEqual(@as(c_int, 0), zig_search_search_v1(handle, q.ptr, q.len, &out, &out_len));
    defer zig_search_free_v1(out, out_len);
    const res = out.?[0..out_len];
    try std.testing.expect(std.mem.indexOf(u8, res, "The Hobbit") != null);
    try std.testing.expect(std.mem.indexOf(u8, res, "Dune") == null);
}
