//! A document as it comes in: one JSON object. This file says what of it is indexed.
//!
//! A schema names the member that identifies a document, the members whose text is searched,
//! and the members kept as columns. `read` takes those out of a document. The document itself
//! is stored as it came, so a segment can always be built again from its stored documents.
const std = @import("std");
const Allocator = std.mem.Allocator;
const columns = @import("columns.zig");
const analysis = @import("analysis.zig");
const vector = @import("vector.zig");

pub const Schema = struct {
    /// The member that identifies a document: a string or a whole number.
    id: []const u8 = "id",
    /// Searched text, most important first.
    fields: []const []const u8,
    columns: []const columns.Spec = &.{},
    /// Optional dense vector fields indexed with HNSW.
    vectors: []const vector.Spec = &.{},
    /// How text is split into words, for documents and for queries alike.
    text: analysis.Config = .{},

    /// Names are kept with their length in two bytes, and there is no use for long ones.
    pub const max_name = 1024;

    pub fn checkNames(self: Schema) error{NameTooLong}!void {
        if (self.id.len > max_name or self.text.separators.len > max_name or self.text.index_symbols.len > max_name) return error.NameTooLong;
        for (self.fields) |name| if (name.len > max_name) return error.NameTooLong;
        for (self.columns) |spec| if (spec.name.len > max_name) return error.NameTooLong;
        for (self.vectors) |spec| if (spec.name.len > max_name) return error.NameTooLong;
    }

    /// A copy that owns its names.
    pub fn dupe(self: Schema, arena: Allocator) !Schema {
        const fields = try arena.alloc([]const u8, self.fields.len);
        for (fields, self.fields) |*slot, name| slot.* = try arena.dupe(u8, name);
        const specs = try arena.alloc(columns.Spec, self.columns.len);
        for (specs, self.columns) |*slot, spec| slot.* = .{ .name = try arena.dupe(u8, spec.name), .kind = spec.kind };
        const vecs = try arena.alloc(vector.Spec, self.vectors.len);
        for (vecs, self.vectors) |*slot, spec| slot.* = .{
            .name = try arena.dupe(u8, spec.name),
            .dims = spec.dims,
            .metric = spec.metric,
            .quantization = spec.quantization,
            .m = spec.m,
            .ef_construction = spec.ef_construction,
        };
        return .{
            .id = try arena.dupe(u8, self.id),
            .fields = fields,
            .columns = specs,
            .vectors = vecs,
            .text = .{
                .split = self.text.split,
                .separators = try arena.dupe(u8, self.text.separators),
                .index_symbols = try arena.dupe(u8, self.text.index_symbols),
                .stem = self.text.stem,
                .cjk_bigrams = self.text.cjk_bigrams,
                .rules = self.text.rules,
            },
        };
    }

    /// This schema with what differs between `was` and `now`, and with nothing else changed.
    /// An API with words for only a part of a schema says that part as it was and as it is
    /// to be: what it has no words for, or was never told of, stays as it is here.
    pub fn changed(self: Schema, arena: Allocator, was: Schema, now: Schema) !Schema {
        const fields = try changedList([]const u8, arena, self.fields, was.fields, now.fields);
        var text = self.text;
        if (was.text.split != now.text.split) text.split = now.text.split;
        if (!std.mem.eql(u8, was.text.separators, now.text.separators)) text.separators = now.text.separators;
        if (!std.mem.eql(u8, was.text.index_symbols, now.text.index_symbols)) text.index_symbols = now.text.index_symbols;
        if (was.text.stem != now.text.stem) text.stem = now.text.stem;
        if (was.text.cjk_bigrams != now.text.cjk_bigrams) text.cjk_bigrams = now.text.cjk_bigrams;
        return .{
            .id = if (std.mem.eql(u8, was.id, now.id)) self.id else now.id,
            // There has to be one.
            .fields = if (fields.len > 0) fields else now.fields,
            .columns = try changedList(columns.Spec, arena, self.columns, was.columns, now.columns),
            .vectors = try changedList(vector.Spec, arena, self.vectors, was.vectors, now.vectors),
            .text = text,
        };
    }

    /// `have` with what differs between `was` and `now`, in the order of `now`. What neither
    /// of them names comes last.
    fn changedList(comptime T: type, arena: Allocator, have: []const T, was: []const T, now: []const T) ![]const T {
        if (was.len == now.len) {
            for (was, now) |one, other| {
                if (!sameItem(T, one, other)) break;
            } else return have;
        }
        var out: std.ArrayList(T) = .empty;
        for (now) |item| {
            const before = named(T, was, nameOf(T, item));
            if (before == null or !sameItem(T, before.?, item)) {
                try out.append(arena, item);
            } else if (named(T, have, nameOf(T, item))) |kept| try out.append(arena, kept);
        }
        for (have) |item| {
            const name = nameOf(T, item);
            if (named(T, was, name) == null and named(T, now, name) == null) try out.append(arena, item);
        }
        return out.items;
    }

    fn nameOf(comptime T: type, item: T) []const u8 {
        return if (T == []const u8) item else item.name;
    }

    fn named(comptime T: type, list: []const T, name: []const u8) ?T {
        for (list) |item| if (std.mem.eql(u8, nameOf(T, item), name)) return item;
        return null;
    }

    fn sameItem(comptime T: type, a: T, b: T) bool {
        if (!std.mem.eql(u8, nameOf(T, a), nameOf(T, b))) return false;
        return switch (T) {
            []const u8 => true,
            columns.Spec => a.kind == b.kind,
            vector.Spec => a.dims == b.dims and a.metric == b.metric and a.quantization == b.quantization and a.m == b.m and a.ef_construction == b.ef_construction,
            else => comptime unreachable,
        };
    }

    /// From lists as a person writes them: `name,locality` and `country:keyword,rank:int`.
    pub fn parse(arena: Allocator, id: []const u8, field_list: []const u8, column_list: []const u8) !Schema {
        var names: std.ArrayList([]const u8) = .empty;
        var name_parts = std.mem.tokenizeScalar(u8, field_list, ',');
        while (name_parts.next()) |name| try names.append(arena, name);
        if (names.items.len == 0) return error.NoFields;

        var specs: std.ArrayList(columns.Spec) = .empty;
        var column_parts = std.mem.tokenizeScalar(u8, column_list, ',');
        while (column_parts.next()) |part| {
            const colon = std.mem.lastIndexOfScalar(u8, part, ':') orelse return error.InvalidColumns;
            const kind = std.meta.stringToEnum(columns.Kind, part[colon + 1 ..]) orelse return error.InvalidColumns;
            if (colon == 0) return error.InvalidColumns;
            for (specs.items) |earlier| {
                if (std.mem.eql(u8, earlier.name, part[0..colon])) return error.InvalidColumns;
            }
            try specs.append(arena, .{ .name = part[0..colon], .kind = kind });
        }
        return .{ .id = id, .fields = names.items, .columns = specs.items };
    }
};

pub const Read = struct {
    /// Null when the document has no usable id.
    id: ?[]const u8,
    /// The text of each field, in the schema's order.
    values: []const []const u8,
    /// The value of each column, in the schema's order.
    column_values: []const columns.Value,
    /// Optional vector for each vector field, in the schema's order.
    vector_values: []const ?[]const f32 = &.{},
    /// Values that were not of their column's kind, and so were left out.
    mistyped: usize,
    /// The column or vector of the last of those.
    misfit: []const u8 = "",
};

pub const Error = error{ NotAnObject, TooDeep } || Allocator.Error;

/// Lists and objects are read this deep inside one another and no deeper. A document that
/// goes further is refused before it is logged; one that is in a log already is read as if
/// what is below were not there.
pub const max_depth = 100;

/// Whether lists and objects in `json` are more than `most` deep in one another.
pub fn nestedDeeper(json: []const u8, most: usize) bool {
    var depth: usize = 0;
    var at: usize = 0;
    while (at < json.len) : (at += 1) switch (json[at]) {
        '{', '[' => {
            depth += 1;
            if (depth > most) return true;
        },
        '}', ']' => depth -|= 1,
        '"' => {
            at += 1;
            while (at < json.len and json[at] != '"') : (at += 1) {
                if (json[at] == '\\') at += 1;
            }
        },
        else => {},
    };
    return false;
}

/// What the schema takes from a document. Everything returned lives in `scratch`, or is part
/// of `json`.
pub fn read(scratch: Allocator, schema: Schema, json: []const u8) Error!Read {
    return readWith(scratch, schema, json, true);
}

/// As `read`, by the general parser alone: what `read` is checked against.
pub fn readSlow(scratch: Allocator, schema: Schema, json: []const u8) Error!Read {
    return readWith(scratch, schema, json, false);
}

/// What is left of an object with only what `include` names (all of it when that is empty)
/// and nothing `exclude` does. A name is of a member, `title`; of one inside another,
/// `user.email`, in every item where that is a list; or, ending in `*`, of all that start so.
/// `path` is where the object itself is, with a dot after it, or empty.
pub fn shaped(arena: Allocator, object: std.json.ObjectMap, path: []const u8, include: []const []const u8, exclude: []const []const u8) Allocator.Error!std.json.ObjectMap {
    var out: std.json.ObjectMap = .empty;
    if (std.mem.count(u8, path, ".") > max_depth) return out;
    var members = object.iterator();
    while (members.next()) |member| {
        const name = try std.mem.concat(arena, u8, &.{ path, member.key_ptr.* });
        if (namedIn(exclude, name)) continue;
        const whole = include.len == 0 or namedIn(include, name);
        if (!whole and !namesWithin(include, name)) continue;
        if (whole and !namesWithin(exclude, name)) {
            try out.put(arena, member.key_ptr.*, member.value_ptr.*);
            continue;
        }
        const inner = try std.mem.concat(arena, u8, &.{ name, "." });
        const inside: []const []const u8 = if (whole) &.{} else include;
        switch (member.value_ptr.*) {
            .object => |it| {
                const part = try shaped(arena, it, inner, inside, exclude);
                if (whole or part.count() > 0) try out.put(arena, member.key_ptr.*, .{ .object = part });
            },
            .array => |items| {
                var parts = std.json.Array.init(arena);
                var any = false;
                for (items.items) |item| {
                    if (item != .object) {
                        if (whole) try parts.append(item);
                        continue;
                    }
                    const part = try shaped(arena, item.object, inner, inside, exclude);
                    any = any or part.count() > 0;
                    if (whole or part.count() > 0) try parts.append(.{ .object = part });
                }
                if (whole or any) try out.put(arena, member.key_ptr.*, .{ .array = parts });
            },
            else => if (whole) try out.put(arena, member.key_ptr.*, member.value_ptr.*),
        }
    }
    return out;
}

fn namedIn(list: []const []const u8, name: []const u8) bool {
    for (list) |one| {
        if (std.mem.eql(u8, one, name)) return true;
        if (std.mem.endsWith(u8, one, "*") and std.mem.startsWith(u8, name, one[0 .. one.len - 1])) return true;
    }
    return false;
}

/// Whether any of `list` is of something inside what `name` is of.
fn namesWithin(list: []const []const u8, name: []const u8) bool {
    for (list) |one| {
        if (one.len > name.len and one[name.len] == '.' and std.mem.startsWith(u8, one, name)) return true;
    }
    return false;
}

/// Traverses a dot-separated path (e.g. `author.address.city` or `items.name`) inside a JSON
/// object, falling back from a literal flat key to nested object/array traversal. When traversing
/// through a JSON array of objects, matching leaf values from every element are collected into
/// a flattened `.array`.
pub fn getPath(scratch: Allocator, root: std.json.Value, path: []const u8) Allocator.Error!?std.json.Value {
    if (root != .object) return null;
    if (root.object.get(path)) |direct| return direct;
    if (std.mem.indexOfScalar(u8, path, '.') == null) return null;
    return getPathRec(scratch, root, path, 0);
}

fn getPathRec(scratch: Allocator, current: std.json.Value, path: []const u8, depth: usize) Allocator.Error!?std.json.Value {
    if (depth > max_depth) return null;
    switch (current) {
        .object => |obj| {
            if (obj.get(path)) |direct| return direct;
            const dot = std.mem.indexOfScalar(u8, path, '.') orelse return null;
            const head = path[0..dot];
            const tail = path[dot + 1 ..];
            const next = obj.get(head) orelse return null;
            return getPathRec(scratch, next, tail, depth + 1);
        },
        .array => |arr| {
            var collected = std.json.Array.init(scratch);
            for (arr.items) |item| {
                const sub = try getPathRec(scratch, item, path, depth + 1) orelse continue;
                switch (sub) {
                    .array => |nested| try collected.appendSlice(nested.items),
                    .null => {},
                    else => try collected.append(sub),
                }
            }
            if (collected.items.len == 0) return null;
            return .{ .array = collected };
        },
        else => return null,
    }
}

fn readWith(scratch: Allocator, schema: Schema, json: []const u8, quick: bool) Error!Read {
    // The id, then the fields, then the columns, then the vectors.
    const base_count = 1 + schema.fields.len + schema.columns.len;
    const members = try scratch.alloc(?std.json.Value, base_count + schema.vectors.len);
    @memset(members, null);
    var quick_vectors: []?[]const f32 = &.{};
    var quick_points: []?[2]f64 = &.{};
    var used_quick = false;
    if (quick) {
        if (schema.vectors.len > 0) {
            quick_vectors = try scratch.alloc(?[]const f32, schema.vectors.len);
            @memset(quick_vectors, null);
        }
        for (schema.columns) |spec| if (spec.kind == .geo) {
            quick_points = try scratch.alloc(?[2]f64, schema.columns.len);
            break;
        };
        used_quick = try quickMembers(scratch, schema, json, members[0..base_count], quick_vectors, quick_points);
    }
    if (!used_quick) {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NotAnObject,
        };
        if (parsed != .object) return error.NotAnObject;
        members[0] = parsed.object.get(schema.id);
        for (schema.fields, members[1..][0..schema.fields.len]) |name, *member| member.* = try getPath(scratch, parsed, name);
        for (schema.columns, members[1 + schema.fields.len ..][0..schema.columns.len]) |spec, *member| member.* = try getPath(scratch, parsed, spec.name);
        for (schema.vectors, members[base_count..]) |spec, *member| member.* = try getPath(scratch, parsed, spec.name);
    }
    const values = try scratch.alloc([]const u8, schema.fields.len);
    for (values, members[1..][0..schema.fields.len]) |*value, member| value.* = try textOf(scratch, member);
    const column_values = try scratch.alloc(columns.Value, schema.columns.len);
    var mistyped: usize = 0;
    var misfit: []const u8 = "";
    for (schema.columns, column_values, members[1 + schema.fields.len ..][0..schema.columns.len], 0..) |spec, *value, member, i| {
        if (used_quick and quick_points.len > 0) if (quick_points[i]) |point| {
            value.* = .{ .geo = point };
            continue;
        };
        const before = mistyped;
        value.* = try columnValue(scratch, spec.kind, member, &mistyped);
        if (mistyped != before) misfit = spec.name;
    }
    const vector_values = if (schema.vectors.len == 0)
        &[_]?[]const f32{}
    else if (used_quick)
        quick_vectors
    else blk: {
        const out = try scratch.alloc(?[]const f32, schema.vectors.len);
        for (schema.vectors, out, members[base_count..]) |spec, *slot, member| {
            const before = mistyped;
            slot.* = try vectorValue(scratch, spec.dims, member, &mistyped);
            if (mistyped != before) misfit = spec.name;
        }
        break :blk out;
    };
    return .{ .id = try idText(scratch, members[0]), .values = values, .column_values = column_values, .vector_values = vector_values, .mistyped = mistyped, .misfit = misfit };
}

fn vectorValue(scratch: Allocator, dims: u16, maybe_value: ?std.json.Value, mistyped: *usize) Allocator.Error!?[]const f32 {
    const value = maybe_value orelse return null;
    if (value == .null) return null;
    if (value != .array or value.array.items.len != dims) {
        mistyped.* += 1;
        return null;
    }
    const out = try scratch.alloc(f32, dims);
    for (value.array.items, out) |item, *slot| {
        const num = numberOf(item) orelse {
            mistyped.* += 1;
            return null;
        };
        if (!std.math.isFinite(num)) {
            mistyped.* += 1;
            return null;
        }
        slot.* = @floatCast(num);
        // Too large for what is kept.
        if (!std.math.isFinite(slot.*)) {
            mistyped.* += 1;
            return null;
        }
    }
    return out;
}

/// Only the id of a document, or null when it has none.
pub fn idOf(scratch: Allocator, schema: Schema, json: []const u8) Allocator.Error!?[]const u8 {
    var members = [1]?std.json.Value{null};
    if (try quickMembers(scratch, .{ .id = schema.id, .fields = &.{} }, json, &members, &.{}, &.{})) return idText(scratch, members[0]);
    return idOfSlow(scratch, schema, json);
}

/// Validates that `json` is a JSON object and returns its id (or null when it has none).
/// Avoids parsing fields, columns, and dense vectors while preserving `read`'s exact error semantics.
pub fn validateId(scratch: Allocator, schema: Schema, json: []const u8) Error!?[]const u8 {
    var members = [1]?std.json.Value{null};
    if (try quickMembers(scratch, .{ .id = schema.id, .fields = &.{} }, json, &members, &.{}, &.{})) return idText(scratch, members[0]);
    if (nestedDeeper(json, max_depth)) return error.TooDeep;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotAnObject,
    };
    if (parsed != .object) return error.NotAnObject;
    return idText(scratch, parsed.object.get(schema.id));
}

pub fn idOfSlow(scratch: Allocator, schema: Schema, json: []const u8) Allocator.Error!?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    return idText(scratch, parsed.object.get(schema.id));
}

/// Reads a document of the plain kind nearly all are: one object of strings without
/// escapes, numbers, `true`, `false`, `null`, and lists of those (including dense float
/// vectors). The members the schema names go to `members` and `out_vectors`. False for
/// anything else, a document that is not JSON included: the general parser then reads it,
/// and decides. When this returns true, it found what that parser would have.
fn quickMembers(
    scratch: Allocator,
    schema: Schema,
    json: []const u8,
    members: []?std.json.Value,
    out_vectors: []?[]const f32,
    /// For each column, or empty when none is a point: the point, read without a `Value`.
    out_points: []?[2]f64,
) Allocator.Error!bool {
    // What an earlier try left behind must not be taken for this document's.
    @memset(members, null);
    @memset(out_points, null);
    @memset(out_vectors, null);
    var quick = Quick{ .json = json };
    quick.space();
    if (!quick.take('{')) return false;
    // Every name so far: one that comes twice makes the document no good.
    var names: [128][]const u8 = undefined;
    var marks: [128]u32 = undefined;
    var count: usize = 0;
    // A mark of each name the schema has, to tell most names apart without reading them.
    var wanted_marks: [64]u32 = undefined;
    const base_count = 1 + schema.fields.len + schema.columns.len;
    const wanted_count = base_count + schema.vectors.len;
    if (wanted_count > wanted_marks.len) return false;
    wanted_marks[0] = markOf(schema.id);
    for (schema.fields, wanted_marks[1..][0..schema.fields.len]) |field, *slot| {
        if (std.mem.indexOfScalar(u8, field, '.') != null) return false;
        slot.* = markOf(field);
    }
    for (schema.columns, wanted_marks[1 + schema.fields.len ..][0..schema.columns.len]) |spec, *slot| {
        if (std.mem.indexOfScalar(u8, spec.name, '.') != null) return false;
        slot.* = markOf(spec.name);
    }
    for (schema.vectors, wanted_marks[base_count..wanted_count]) |spec, *slot| {
        if (std.mem.indexOfScalar(u8, spec.name, '.') != null) return false;
        slot.* = markOf(spec.name);
    }
    quick.space();
    if (!quick.take('}')) while (true) {
        const name = quick.string() orelse return false;
        if (count == names.len) return false;
        const mark = markOf(name);
        for (names[0..count], marks[0..count]) |earlier, earlier_mark| {
            if (earlier_mark == mark and std.mem.eql(u8, earlier, name)) return false;
        }
        names[count] = name;
        marks[count] = mark;
        count += 1;
        quick.space();
        if (!quick.take(':')) return false;
        quick.space();

        var want_base = false;
        for (wanted_marks[0..base_count]) |one| {
            if (one == mark) {
                want_base = true;
                break;
            }
        }
        var vec_match: ?usize = null;
        if (schema.vectors.len > 0) {
            for (schema.vectors, wanted_marks[base_count..wanted_count], 0..) |spec, one, vi| {
                if (one == mark and std.mem.eql(u8, name, spec.name)) {
                    vec_match = vi;
                    break;
                }
            }
        }

        if (vec_match != null and !want_base) {
            const vi = vec_match.?;
            const parsed_vec = (try quick.vector(scratch, schema.vectors[vi].dims)) orelse return false;
            out_vectors[vi] = parsed_vec;
        } else if (!want_base) {
            if (!quick.skip(6)) return false;
        } else {
            // If a name is shared between a base field/column and a vector, fall back cleanly.
            if (vec_match != null) return false;
            if (out_points.len > 0 and quick.opens()) if (pointColumn(schema, name)) |column| {
                // Anything but a point is for the general reader to judge.
                out_points[column] = quick.point() orelse return false;
                quick.space();
                if (quick.take('}')) break;
                if (!quick.take(',')) return false;
                quick.space();
                continue;
            };
            const value = try quick.value(scratch) orelse return false;
            if (wanted_marks[0] == mark and std.mem.eql(u8, name, schema.id)) members[0] = value;
            for (schema.fields, wanted_marks[1..][0..schema.fields.len], members[1..][0..schema.fields.len]) |field, fm, *member| {
                if (fm == mark and std.mem.eql(u8, name, field)) member.* = value;
            }
            for (schema.columns, wanted_marks[1 + schema.fields.len ..][0..schema.columns.len], members[1 + schema.fields.len ..][0..schema.columns.len]) |spec, cm, *member| {
                if (cm == mark and std.mem.eql(u8, name, spec.name)) member.* = value;
            }
        }
        quick.space();
        if (quick.take('}')) break;
        if (!quick.take(',')) return false;
        quick.space();
    };
    quick.space();
    return quick.pos == json.len;
}

/// The column of points called `name`, when nothing else of the schema goes by it.
fn pointColumn(schema: Schema, name: []const u8) ?usize {
    if (std.mem.eql(u8, name, schema.id)) return null;
    for (schema.fields) |field| if (std.mem.eql(u8, name, field)) return null;
    var found: ?usize = null;
    for (schema.columns, 0..) |spec, i| {
        if (!std.mem.eql(u8, name, spec.name)) continue;
        if (spec.kind != .geo or found != null) return null;
        found = i;
    }
    return found;
}

/// Different for most pairs of different names: the length and the bytes at both ends.
inline fn markOf(name: []const u8) u32 {
    if (name.len == 0) return 0;
    return @as(u32, @truncate(name.len)) << 16 | @as(u32, name[0]) << 8 | name[name.len - 1];
}

const Quick = struct {
    json: []const u8,
    pos: usize = 0,

    inline fn space(self: *Quick) void {
        while (self.pos < self.json.len) : (self.pos += 1) {
            switch (self.json[self.pos]) {
                ' ', '\t', '\n', '\r' => {},
                else => return,
            }
        }
    }

    inline fn take(self: *Quick, byte: u8) bool {
        if (self.pos >= self.json.len or self.json[self.pos] != byte) return false;
        self.pos += 1;
        return true;
    }

    /// A string with no escapes in it: what is between the quotes.
    fn string(self: *Quick) ?[]const u8 {
        if (!self.take('"')) return null;
        const start = self.pos;
        const json = self.json;
        var pos = self.pos;
        var plain = true;

        // SIMD scan 16 ASCII bytes at a time until quote, backslash, control, or non-ASCII.
        const v_quote: @Vector(16, u8) = @splat('"');
        const v_bslash: @Vector(16, u8) = @splat('\\');
        const v_ctrl: @Vector(16, u8) = @splat(0x20);
        const v_high: @Vector(16, u8) = @splat(0x80);
        while (pos + 16 <= json.len) {
            const chunk: @Vector(16, u8) = json[pos..][0..16].*;
            const stop = (chunk == v_quote) | (chunk == v_bslash) | (chunk < v_ctrl) | (chunk >= v_high);
            const mask: u16 = @bitCast(stop);
            if (mask != 0) {
                pos += @ctz(mask);
                if (json[pos] == '"') {
                    self.pos = pos + 1;
                    return json[start..pos];
                }
                break;
            }
            pos += 16;
        }

        while (pos < json.len) : (pos += 1) {
            const byte = json[pos];
            if (byte == '"') {
                const text = json[start..pos];
                self.pos = pos + 1;
                if (!plain and !std.unicode.utf8ValidateSlice(text)) return null;
                return text;
            }
            if (byte == '\\' or byte < 0x20) return null;
            if (byte >= 0x80) plain = false;
        }
        return null;
    }

    /// Parses a JSON string, unescaping common sequences (`\"`, `\\`, `\/`, `\b`, `\f`, `\n`, `\r`, `\t`)
    /// into `scratch` without aborting to the full DOM parser. Falls back only on `\uXXXX` escapes.
    fn stringAlloc(self: *Quick, scratch: Allocator) Allocator.Error!?[]const u8 {
        const saved = self.pos;
        if (self.string()) |plain| return plain;
        self.pos = saved;
        if (!self.take('"')) return null;
        const json = self.json;
        var pos = self.pos;
        var out: std.ArrayList(u8) = .empty;
        var plain_utf8 = true;
        while (pos < json.len) {
            const b = json[pos];
            if (b == '"') {
                self.pos = pos + 1;
                if (!plain_utf8 and !std.unicode.utf8ValidateSlice(out.items)) return null;
                return out.items;
            }
            if (b < 0x20) return null;
            if (b == '\\') {
                pos += 1;
                if (pos >= json.len) return null;
                const esc: u8 = switch (json[pos]) {
                    '"' => '"',
                    '\\' => '\\',
                    '/' => '/',
                    'b' => 0x08,
                    'f' => 0x0c,
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    else => return null, // Let general parser handle \uXXXX & surrogates.
                };
                try out.append(scratch, esc);
                pos += 1;
                continue;
            }
            if (b >= 0x80) plain_utf8 = false;
            try out.append(scratch, b);
            pos += 1;
        }
        return null;
    }

    /// Skips a JSON string (including valid escapes) without allocating.
    fn skipString(self: *Quick) bool {
        if (!self.take('"')) return false;
        const json = self.json;
        var pos = self.pos;
        var plain_utf8 = true;
        const start = pos;
        const v_quote: @Vector(16, u8) = @splat('"');
        const v_bslash: @Vector(16, u8) = @splat('\\');
        const v_ctrl: @Vector(16, u8) = @splat(0x20);
        const v_high: @Vector(16, u8) = @splat(0x80);
        while (pos + 16 <= json.len) {
            const chunk: @Vector(16, u8) = json[pos..][0..16].*;
            const stop = (chunk == v_quote) | (chunk == v_bslash) | (chunk < v_ctrl) | (chunk >= v_high);
            const mask: u16 = @bitCast(stop);
            if (mask != 0) {
                pos += @ctz(mask);
                if (json[pos] == '"') {
                    self.pos = pos + 1;
                    return true;
                }
                break;
            }
            pos += 16;
        }
        while (pos < json.len) {
            const b = json[pos];
            if (b == '"') {
                if (!plain_utf8 and !std.unicode.utf8ValidateSlice(json[start..pos])) return false;
                self.pos = pos + 1;
                return true;
            }
            if (b < 0x20) return false;
            if (b == '\\') {
                pos += 1;
                if (pos >= json.len) return false;
                switch (json[pos]) {
                    '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => pos += 1,
                    'u' => {
                        if (pos + 5 > json.len) return false;
                        // Defer surrogate pairs (\uD800..\uDFFF) to the general validator.
                        const hex = json[pos + 1 .. pos + 5];
                        for (hex) |hc| {
                            if (!std.ascii.isHex(hc)) return false;
                        }
                        const cp = std.fmt.parseInt(u16, hex, 16) catch return false;
                        if (cp >= 0xD800 and cp <= 0xDFFF) return false;
                        pos += 5;
                    },
                    else => return false,
                }
                continue;
            }
            if (b >= 0x80) plain_utf8 = false;
            pos += 1;
        }
        return false;
    }

    /// Parses a JSON array of exactly `dims` finite floats (or `null`) directly into `f32`s.
    /// Returns null (triggering slow fallback) on malformed or mistyped values.
    fn vector(self: *Quick, scratch: Allocator, dims: u16) Allocator.Error!??[]const f32 {
        if (self.pos < self.json.len and self.json[self.pos] == 'n') {
            if (std.mem.startsWith(u8, self.json[self.pos..], "null")) {
                self.pos += 4;
                return @as(?[]const f32, null);
            }
            return null;
        }
        if (!self.take('[')) return null;
        const out = try scratch.alloc(f32, dims);
        self.space();
        if (dims == 0) {
            if (!self.take(']')) return null;
            return out;
        }
        for (out, 0..) |*slot, i| {
            if (i > 0) {
                self.space();
                if (!self.take(',')) return null;
                self.space();
            }
            const f = self.floatF32() orelse return null;
            if (!std.math.isFinite(f)) return null;
            slot.* = f;
        }
        self.space();
        if (!self.take(']')) return null;
        return out;
    }

    const pow10_f32 = [_]f32{
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10,
    };

    const pow10_f64 = [_]f64{
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    };

    fn floatF32(self: *Quick) ?f32 {
        const start = self.pos;
        var pos = start;
        const json = self.json;
        const neg = pos < json.len and json[pos] == '-';
        if (neg) pos += 1;
        const int_start = pos;
        if (pos >= json.len or json[pos] < '0' or json[pos] > '9') return null;
        var acc: u64 = 0;
        var total_digits: usize = 0;
        if (json[pos] == '0') {
            pos += 1;
            total_digits = 1;
            if (pos < json.len and json[pos] >= '0' and json[pos] <= '9') return null;
        } else {
            while (pos < json.len and json[pos] >= '0' and json[pos] <= '9') : (pos += 1) {
                if (total_digits < 15) acc = acc * 10 + (json[pos] - '0');
                total_digits += 1;
            }
        }
        var frac_digits: usize = 0;
        if (pos < json.len and json[pos] == '.') {
            pos += 1;
            const frac_start = pos;
            while (pos < json.len and json[pos] >= '0' and json[pos] <= '9') : (pos += 1) {
                if (total_digits < 15) acc = acc * 10 + (json[pos] - '0');
                total_digits += 1;
            }
            frac_digits = pos - frac_start;
            if (frac_digits == 0) return null;
        }
        // Fast exact IEEE 754 f32 path: when mantissa < 2^24 and 10^frac_digits exact in f32 (<= 10^10),
        // a single f32 division is bit-for-bit identical to `std.fmt.parseFloat(f32, text)`.
        if (pos < json.len and (json[pos] == 'e' or json[pos] == 'E')) {
            self.pos = start;
            if (!self.skipNumber()) return null;
            return std.fmt.parseFloat(f32, json[start..self.pos]) catch null;
        }
        if (pos < json.len) switch (json[pos]) {
            ',', '}', ']', ' ', '\t', '\n', '\r' => {},
            else => return null,
        };
        _ = int_start;
        self.pos = pos;
        if (total_digits <= 15 and acc < (1 << 24) and frac_digits < pow10_f32.len) {
            const val: f32 = @as(f32, @floatFromInt(acc)) / pow10_f32[frac_digits];
            return if (neg) -val else val;
        }
        return std.fmt.parseFloat(f32, json[start..pos]) catch null;
    }

    /// Syntax-only JSON number validator (no parseInt/parseFloat conversion).
    fn skipNumber(self: *Quick) bool {
        var pos = self.pos;
        const json = self.json;
        if (pos < json.len and json[pos] == '-') pos += 1;
        const digits = pos;
        if (pos >= json.len or !std.ascii.isDigit(json[pos])) return false;
        if (json[pos] == '0') {
            pos += 1;
            if (pos < json.len and std.ascii.isDigit(json[pos])) return false;
        } else {
            while (pos < json.len and std.ascii.isDigit(json[pos])) pos += 1;
        }
        if (pos == digits) return false;
        if (pos < json.len and json[pos] == '.') {
            pos += 1;
            const frac = pos;
            while (pos < json.len and std.ascii.isDigit(json[pos])) pos += 1;
            if (pos == frac) return false;
        }
        if (pos < json.len and (json[pos] == 'e' or json[pos] == 'E')) {
            pos += 1;
            if (pos < json.len and (json[pos] == '+' or json[pos] == '-')) pos += 1;
            const exp = pos;
            while (pos < json.len and std.ascii.isDigit(json[pos])) pos += 1;
            if (pos == exp) return false;
        }
        if (pos < json.len) switch (json[pos]) {
            ',', '}', ']', ' ', '\t', '\n', '\r' => {},
            else => return false,
        };
        self.pos = pos;
        return true;
    }

    /// A number written the usual way, short enough that it is surely read exactly as the
    /// general parser reads it.
    fn number(self: *Quick) ?std.json.Value {
        const start = self.pos;
        var pos = self.pos;
        const json = self.json;
        const neg = pos < json.len and json[pos] == '-';
        if (neg) pos += 1;
        const digits = pos;
        var acc: u64 = 0;
        while (pos < json.len and json[pos] >= '0' and json[pos] <= '9') : (pos += 1) {
            if (pos - digits < 15) acc = acc * 10 + (json[pos] - '0');
        }
        if (pos == digits or pos - digits > 15) return null;
        if (json[digits] == '0' and pos - digits > 1) return null;
        var whole = true;
        var total_digits: usize = pos - digits;
        var frac_digits: usize = 0;
        if (pos < json.len and json[pos] == '.') {
            whole = false;
            pos += 1;
            const fraction = pos;
            while (pos < json.len and json[pos] >= '0' and json[pos] <= '9') : (pos += 1) {
                if (total_digits < 15) acc = acc * 10 + (json[pos] - '0');
                total_digits += 1;
            }
            frac_digits = pos - fraction;
            if (frac_digits == 0) return null;
        }
        // An exponent, or anything else that may yet be part of a number, is left to the
        // general parser.
        if (pos < json.len) switch (json[pos]) {
            ',', '}', ']', ' ', '\t', '\n', '\r' => {},
            else => return null,
        };
        const text = json[start..pos];
        if (pos - start > 40 or (neg and acc == 0 and whole)) return null;
        self.pos = pos;
        if (whole) {
            const signed: i64 = @intCast(acc);
            return .{ .integer = if (neg) -signed else signed };
        }
        if (std.mem.eql(u8, text, "-0")) return null;
        // Exact IEEE 754 f64 fast path: both `acc` (< 10^15 < 2^53) and `10^frac_digits` (<= 10^15 < 2^53)
        // are exactly representable in f64, so a single division is bit-for-bit identical to parseFloat.
        if (total_digits <= 15 and frac_digits < pow10_f64.len) {
            const val: f64 = @as(f64, @floatFromInt(acc)) / pow10_f64[frac_digits];
            return .{ .float = if (neg) -val else val };
        }
        const float = std.fmt.parseFloat(f64, text) catch return null;
        return .{ .float = float };
    }

    fn scalar(self: *Quick, scratch: Allocator) Allocator.Error!?std.json.Value {
        if (self.pos >= self.json.len) return null;
        switch (self.json[self.pos]) {
            '"' => return .{ .string = (try self.stringAlloc(scratch)) orelse return null },
            '-', '0'...'9' => return self.number(),
            't', 'f', 'n' => {
                const rest = self.json[self.pos..];
                inline for (.{ "true", "false", "null" }, .{ std.json.Value{ .bool = true }, std.json.Value{ .bool = false }, std.json.Value.null }) |word, literal| {
                    if (std.mem.startsWith(u8, rest, word)) {
                        self.pos += word.len;
                        return literal;
                    }
                }
                return null;
            },
            else => return null,
        }
    }

    fn skipScalar(self: *Quick) bool {
        if (self.pos >= self.json.len) return false;
        switch (self.json[self.pos]) {
            '"' => return self.skipString(),
            '-', '0'...'9' => return self.skipNumber(),
            't', 'f', 'n' => {
                const rest = self.json[self.pos..];
                inline for (.{ "true", "false", "null" }) |word| {
                    if (std.mem.startsWith(u8, rest, word)) {
                        self.pos += word.len;
                        return true;
                    }
                }
                return false;
            },
            else => return false,
        }
    }

    /// Passes over a value that the schema does not name, which may have objects and lists
    /// inside it some way down. False when it is not plainly a good one.
    fn skip(self: *Quick, deeper: u8) bool {
        if (self.pos >= self.json.len) return false;
        switch (self.json[self.pos]) {
            '{' => {
                if (deeper == 0) return false;
                self.pos += 1;
                var names: [16][]const u8 = undefined;
                var count: usize = 0;
                self.space();
                if (self.take('}')) return true;
                while (true) {
                    const name = self.string() orelse return false;
                    if (count == names.len) return false;
                    for (names[0..count]) |earlier| {
                        if (std.mem.eql(u8, earlier, name)) return false;
                    }
                    names[count] = name;
                    count += 1;
                    self.space();
                    if (!self.take(':')) return false;
                    self.space();
                    if (!self.skip(deeper - 1)) return false;
                    self.space();
                    if (self.take('}')) return true;
                    if (!self.take(',')) return false;
                    self.space();
                }
            },
            '[' => {
                if (deeper == 0) return false;
                self.pos += 1;
                self.space();
                if (self.take(']')) return true;
                while (true) {
                    if (!self.skip(deeper - 1)) return false;
                    self.space();
                    if (self.take(']')) return true;
                    if (!self.take(',')) return false;
                    self.space();
                }
            },
            else => return self.skipScalar(),
        }
    }

    /// Whether a list or an object comes next.
    inline fn opens(self: *const Quick) bool {
        return self.pos < self.json.len and (self.json[self.pos] == '[' or self.json[self.pos] == '{');
    }

    /// `[lat, lng]` or `{"lat": .., "lng": ..}` with a place on earth in it.
    fn point(self: *Quick) ?[2]f64 {
        var at: [2]?f64 = .{ null, null };
        const in_list = self.take('[');
        if (!in_list and !self.take('{')) return null;
        for (0..2) |i| {
            self.space();
            var axis = i;
            if (!in_list) {
                const name = self.string() orelse return null;
                axis = if (std.mem.eql(u8, name, "lat")) 0 else if (std.mem.eql(u8, name, "lng")) 1 else return null;
                self.space();
                if (!self.take(':')) return null;
                self.space();
            }
            if (at[axis] != null) return null;
            at[axis] = numberOf(self.number() orelse return null);
            self.space();
            if (i == 0 and !self.take(',')) return null;
        }
        if (!self.take(if (in_list) ']' else '}')) return null;
        const lat = at[0] orelse return null;
        const lng = at[1] orelse return null;
        // Also refuses what is not a number.
        if (!(@abs(lat) <= 90 and @abs(lng) <= 180)) return null;
        return .{ lat, lng };
    }

    /// A value the schema names: one of the above, or a list of them.
    fn value(self: *Quick, scratch: Allocator) Allocator.Error!?std.json.Value {
        if (!self.take('[')) return self.scalar(scratch);
        var items = std.json.Array.init(scratch);
        self.space();
        if (self.take(']')) return .{ .array = items };
        while (true) {
            try items.append((try self.scalar(scratch)) orelse return null);
            self.space();
            if (self.take(']')) return .{ .array = items };
            if (!self.take(',')) return null;
            self.space();
        }
    }
};

/// Whether an id can be the last part of an address. `.` and `..` cannot, also written as
/// `%2e`: browsers and most HTTP clients take them for this directory and the one above, so
/// that deleting the document `..` would ask for its whole collection to be deleted.
pub fn addressable(id: []const u8) bool {
    return !std.mem.eql(u8, id, ".") and !std.mem.eql(u8, id, "..");
}

fn idText(scratch: Allocator, maybe_value: ?std.json.Value) Allocator.Error!?[]const u8 {
    const value = maybe_value orelse return null;
    return switch (value) {
        .string => |text| if (text.len == 0) null else text,
        .number_string => |text| text,
        .integer => |number| try std.fmt.allocPrint(scratch, "{d}", .{number}),
        else => null,
    };
}

/// What a document has in a column, from its JSON. A value of the wrong kind counts as none
/// and is added to `mistyped`.
fn columnValue(scratch: Allocator, kind: columns.Kind, maybe_value: ?std.json.Value, mistyped: *usize) Allocator.Error!columns.Value {
    const value = maybe_value orelse return .none;
    if (value == .null) return .none;
    switch (kind) {
        .int => switch (value) {
            .integer => |number| return .{ .int = number },
            // `5.0` is a whole number, however it is written.
            .float => |number| if (@trunc(number) == number and @abs(number) <= 9007199254740992) return .{ .int = @intFromFloat(number) },
            .bool => |yes| return .{ .int = @intFromBool(yes) },
            .array => |items| if (items.items.len == 1 and items.items[0] != .array) return columnValue(scratch, kind, items.items[0], mistyped),
            else => {},
        },
        .float => switch (value) {
            .integer => |number| return .{ .float = @floatFromInt(number) },
            .float => |number| return .{ .float = number },
            // More digits than an integer has.
            .number_string => |text| if (std.fmt.parseFloat(f64, text)) |number| {
                if (std.math.isFinite(number)) return .{ .float = number };
            } else |_| {},
            .array => |items| if (items.items.len == 1 and items.items[0] != .array) return columnValue(scratch, kind, items.items[0], mistyped),
            else => {},
        },
        .keyword => switch (value) {
            .string => |text| return .{ .keyword = text },
            .integer => |number| return .{ .keyword = try std.fmt.allocPrint(scratch, "{d}", .{number}) },
            .float => |number| return .{ .keyword = try std.fmt.allocPrint(scratch, "{d}", .{number}) },
            .number_string => |text| return .{ .keyword = text },
            .bool => |yes| return .{ .keyword = if (yes) "true" else "false" },
            .array => |items| {
                var texts: std.ArrayList([]const u8) = .empty;
                for (items.items) |item| {
                    switch (item) {
                        .string => |s| try texts.append(scratch, s),
                        .integer => |n| try texts.append(scratch, try std.fmt.allocPrint(scratch, "{d}", .{n})),
                        .float => |f| try texts.append(scratch, try std.fmt.allocPrint(scratch, "{d}", .{f})),
                        .bool => |b| try texts.append(scratch, if (b) "true" else "false"),
                        else => mistyped.* += 1,
                    }
                }
                return if (texts.items.len == 0) .none else .{ .keywords = texts.items };
            },
            else => {},
        },
        .geo => switch (value) {
            .array => |items| if (items.items.len == 2) {
                const lat = numberOf(items.items[0]);
                const lng = numberOf(items.items[1]);
                if (lat != null and lng != null and @abs(lat.?) <= 90 and @abs(lng.?) <= 180) return .{ .geo = .{ lat.?, lng.? } };
            },
            .object => |obj| {
                const lat = if (obj.get("lat")) |v| numberOf(v) else null;
                const lng = if (obj.get("lng")) |v| numberOf(v) else null;
                if (lat != null and lng != null and @abs(lat.?) <= 90 and @abs(lng.?) <= 180) return .{ .geo = .{ lat.?, lng.? } };
            },
            else => {},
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

/// Appends every leaf text value inside an array or nested object, one per line. Whole
/// numbers are text too, as they are outside one; fractions only as members of an object: a
/// list of them is a vector or a place, and nobody types those.
fn appendNestedText(scratch: Allocator, text: *std.ArrayList(u8), value: std.json.Value, in_list: bool, depth: usize) Allocator.Error!void {
    if (depth > max_depth) return;
    switch (value) {
        .integer => |number| try text.print(scratch, "{d}\n", .{number}),
        .number_string => |digits| if (!in_list) try text.print(scratch, "{s}\n", .{digits}),
        .float => |number| if (!in_list) try text.print(scratch, "{d}\n", .{number}),
        .string => |s| {
            try text.appendSlice(scratch, s);
            try text.append(scratch, '\n');
        },
        .array => |items| {
            for (items.items) |item| try appendNestedText(scratch, text, item, true, depth + 1);
        },
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |entry| try appendNestedText(scratch, text, entry.value_ptr.*, false, depth + 1);
        },
        else => {},
    }
}

/// The text to index for a JSON value: a string as it is, a number as written, the strings of
/// an array or nested object one per line. Anything else has no text.
fn textOf(scratch: Allocator, maybe_value: ?std.json.Value) Allocator.Error![]const u8 {
    const value = maybe_value orelse return "";
    return switch (value) {
        .string => |text| text,
        .number_string => |text| text,
        .integer => |number| try std.fmt.allocPrint(scratch, "{d}", .{number}),
        .float => |number| try std.fmt.allocPrint(scratch, "{d}", .{number}),
        .array, .object => joined: {
            var text: std.ArrayList(u8) = .empty;
            try appendNestedText(scratch, &text, value, false, 0);
            break :joined text.items;
        },
        else => "",
    };
}

test "what a schema takes from a document" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try Schema.parse(arena, "id", "name,alt", "country:keyword,rank:int,at:geo");
    const got = try read(arena, schema,
        \\{"id":7,"name":"Main Street","alt":["High St","Old Rd"],"country":"dk","rank":"nine","at":[55.5,12.5]}
    );
    try std.testing.expectEqualStrings("7", got.id.?);
    try std.testing.expectEqualStrings("Main Street", got.values[0]);
    try std.testing.expectEqualStrings("High St\nOld Rd\n", got.values[1]);
    try std.testing.expectEqualStrings("dk", got.column_values[0].keyword);
    try std.testing.expect(got.column_values[1] == .none);
    try std.testing.expectEqual(@as(usize, 1), got.mistyped);
    try std.testing.expectEqual(@as(f64, 12.5), got.column_values[2].geo[1]);

    try std.testing.expectEqualStrings("a b", (try idOf(arena, schema, "{\"id\":\"a b\"}")).?);
    try std.testing.expect((try idOf(arena, schema, "{\"name\":\"x\"}")) == null);
    try std.testing.expect((try idOf(arena, schema, "[1]")) == null);
    try std.testing.expectError(error.NotAnObject, read(arena, schema, "not json"));
    try std.testing.expectError(error.InvalidColumns, Schema.parse(arena, "id", "name", "a:int,a:int"));
    try std.testing.expectError(error.NoFields, Schema.parse(arena, "id", "", ""));
}

test "nested object and dot-path extraction" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try Schema.parse(arena, "id", "author,author.name,items.title", "author.age:int,items.category:keyword");
    const json =
        \\{"id":"1","author":{"name":"Andrei Tarkovsky","age":54,"country":"USSR"},"items":[{"title":"Solaris","category":"sci-fi"},{"title":"Stalker","category":"drama"}]}
    ;
    const got = try read(arena, schema, json);
    const slow = try readSlow(arena, schema, json);
    try std.testing.expect(sameRead(got, slow));
    try std.testing.expectEqualStrings("Andrei Tarkovsky", got.values[1]);
    try std.testing.expectEqualStrings("Solaris\nStalker\n", got.values[2]);
    try std.testing.expect(std.mem.indexOf(u8, got.values[0], "Andrei Tarkovsky") != null);
    try std.testing.expect(std.mem.indexOf(u8, got.values[0], "USSR") != null);
    try std.testing.expectEqual(@as(i64, 54), got.column_values[0].int);
    try std.testing.expectEqual(@as(usize, 2), got.column_values[1].keywords.len);
    try std.testing.expectEqualStrings("sci-fi", got.column_values[1].keywords[0]);
    try std.testing.expectEqualStrings("drama", got.column_values[1].keywords[1]);
}

fn sameRead(a: Read, b: Read) bool {
    if ((a.id == null) != (b.id == null) or a.mistyped != b.mistyped) return false;
    if (a.id != null and !std.mem.eql(u8, a.id.?, b.id.?)) return false;
    for (a.values, b.values) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    for (a.column_values, b.column_values) |x, y| {
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
        switch (x) {
            .none => {},
            .int => |number| if (number != y.int) return false,
            .float => |number| if (@as(u64, @bitCast(number)) != @as(u64, @bitCast(y.float))) return false,
            .keyword => |text| if (!std.mem.eql(u8, text, y.keyword)) return false,
            .keywords => |texts| {
                if (texts.len != y.keywords.len) return false;
                for (texts, y.keywords) |one, other| if (!std.mem.eql(u8, one, other)) return false;
            },
            .geo => |point| if (point[0] != y.geo[0] or point[1] != y.geo[1]) return false,
        }
    }
    return true;
}

/// Whether the quick reader and the general parser agree on a document: both refuse it, or
/// both take the same from it.
pub fn agree(scratch: Allocator, schema: Schema, json: []const u8) Error!bool {
    const quick = read(scratch, schema, json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotAnObject, error.TooDeep => null,
    };
    const slow = readSlow(scratch, schema, json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotAnObject, error.TooDeep => null,
    };
    if ((quick == null) != (slow == null)) return false;
    if (quick != null and !sameRead(quick.?, slow.?)) return false;
    const id = idOf(scratch, schema, json) catch |err| if (err == error.TooDeep) return true else return err;
    const slow_id = try idOfSlow(scratch, schema, json);
    if ((id == null) != (slow_id == null)) return false;
    return id == null or std.mem.eql(u8, id.?, slow_id.?);
}

test "the quick reader takes what the general parser takes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try Schema.parse(arena, "id", "name,alt,tags", "tags:keyword,rank:int,score:float,at:geo");
    for ([_][]const u8{
        \\{"id":7,"name":"Main Street","alt":["High St","Old Rd"],"tags":["a","b"],"rank":3,"score":1.5,"at":[55.5,12.5]}
        ,
        \\ { "id" : "x" , "name" : "Élysée 東京" , "alt" : [ ] , "rank" : -12 , "score" : 3 , "at" : [ -33 , 151.25 ] , "more" : null }
        ,
        \\{"id":"a\\u00e9","name":"esc\\"aped"}
        ,
        \\{"id":1,"name":"twice","name":"twice"}
        ,
        \\{"id":1,"other":"twice","other":"twice"}
        ,
        \\{"id":123456789012345678901234567890,"rank":1e3,"score":-0}
        ,
        \\{"id":0,"rank":01}
        ,
        \\{"id":true,"name":12.50,"alt":[1,"two",null,[3]],"tags":"one","rank":false,"score":"no","at":[91,0]}
        ,
        \\{"id":"","name":{"deep":1},"rank":9007199254740993,"score":0.1}
        ,
        "{\"id\":1,\"score\":-0}",
        "{\"id\":1,\"other\":\"a\",\"more\":{\"x\":[1,{\"y\":null}]},\"other\":2}",
        "{\"id\":1,\"more\":{\"x\":1,\"x\":2}}",
        "{\"id\":1,\"name\":\"bad \xff utf8\"}",
        "{\"id\":1,\"name\":\"tab\there\"}",
        "{\"id\":1} trailing",
        "{\"id\":1,}",
        "{}",
        "",
        "[]",
        "{\"id\":-}",
        "{\"id\":1.}",
        "{\"id\":nul}",
        "{\"id\":1,\"at\":[1,2",
        "{\"id\":1,\"at\":{\"lat\":55.5,\"lng\":12.5}}",
        "{\"id\":1,\"at\": { \"lng\" : -12 , \"lat\" : 5.25 } , \"rank\":2}",
        "{\"id\":1,\"at\":{\"lat\":1,\"lat\":2}}",
        "{\"id\":1,\"at\":{\"lat\":1,\"lng\":2,\"lat\":3}}",
        "{\"id\":1,\"at\":{\"lat\":1,\"lng\":2,\"height\":3}}",
        "{\"id\":1,\"at\":{\"lat\":1}}",
        "{\"id\":1,\"at\":{\"lat\":\"1\",\"lng\":2}}",
        "{\"id\":1,\"at\":{\"lat\":91,\"lng\":2}}",
        "{\"id\":1,\"at\":{}}",
        "{\"id\":1,\"at\":[]}",
        "{\"id\":1,\"at\":[1,2,3]}",
        "{\"id\":1,\"at\":[1,2,]}",
        "{\"id\":1,\"at\":[[1,2],[3,4]]}",
        "{\"id\":1,\"at\":[1e1,2.5]}",
        "{\"id\":1,\"at\":null}",
        "{\"id\":1,\"at\":[1,2],\"at\":[1,2]}",
        "{\"id\":1,\"at\":[1,2],\"name\":\"not \\u0041 quick\"}",
    }) |json| {
        if (!try agree(arena, schema, json)) {
            std.debug.print("differs on: {s}\n", .{json});
            return error.TestUnexpectedResult;
        }
    }
    // And the quick reader is the one that read the ordinary ones.
    var members = [1]?std.json.Value{null};
    try std.testing.expect(try quickMembers(arena, .{ .id = "id", .fields = &.{} }, "{\"id\":7,\"name\":[\"a\",2.5,null]}", &members, &.{}, &.{}));
    try std.testing.expectEqual(@as(i64, 7), members[0].?.integer);
    try std.testing.expect(try quickMembers(arena, .{ .id = "id", .fields = &.{} }, "{\"id\":\"a\\nb\",\"extra\":\"skip\\nme\\u0041\"}", &members, &.{}, &.{}));
    try std.testing.expectEqualStrings("a\nb", members[0].?.string);
    var all: [8]?std.json.Value = @splat(null);
    var points: [4]?[2]f64 = @splat(null);
    try std.testing.expect(try quickMembers(arena, schema, "{\"id\":7,\"at\":{\"lat\":1.5,\"lng\":2}}", &all, &.{}, &points));
    try std.testing.expectEqual([2]f64{ 1.5, 2 }, points[3].?);
    try std.testing.expect(!try quickMembers(arena, .{ .id = "id", .fields = &.{} }, "{\"id\":\"a\\u0041b\"}", &members, &.{}, &.{}));
}

test "a document nested without end is refused, and read from an old log as far as it goes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const deep = try std.mem.concat(a, u8, &.{ "{\"id\":\"1\",\"title\":", &@as([20_000]u8, @splat('[')), "\"far\"", &@as([20_000]u8, @splat(']')), ",\"n\":", &@as([20_000]u8, @splat('[')), "5", &@as([20_000]u8, @splat(']')), "}" });
    const schema = Schema{ .id = "id", .fields = &.{ "title", "a.b" }, .columns = &.{.{ .name = "n", .kind = .int }} };
    try std.testing.expectError(error.TooDeep, validateId(a, schema, deep));
    _ = try readSlow(a, schema, deep);
    // A bracket in a text is no depth.
    const flat = try std.mem.concat(a, u8, &.{ "{\"id\":\"1\",\"title\":\"\\\"", &@as([500]u8, @splat('[')), "\"}" });
    try std.testing.expectEqualStrings("1", (try validateId(a, schema, flat)).?);
}

test "numbers however they are written, in columns and as text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const schema = Schema{ .id = "id", .fields = &.{ "tags", "size" }, .columns = &.{ .{ .name = "n", .kind = .int }, .{ .name = "f", .kind = .float }, .{ .name = "k", .kind = .keyword } } };
    const read_ = (try readSlow(a, schema, "{\"id\":\"1\",\"tags\":[2024,\"red\"],\"size\":{\"w\":10,\"h\":2.5},\"n\":5.0,\"f\":123456789012345678901234567890,\"k\":1.5}"));
    try std.testing.expectEqualStrings("2024\nred\n", read_.values[0]);
    try std.testing.expectEqualStrings("10\n2.5\n", read_.values[1]);
    try std.testing.expectEqual(@as(i64, 5), read_.column_values[0].int);
    try std.testing.expectEqual(@as(f64, 1.2345678901234568e29), read_.column_values[1].float);
    try std.testing.expectEqualStrings("1.5", read_.column_values[2].keyword);
}

test "a document is cut to the fields that are named, however deep they are" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const whole = (try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"id\":1,\"user\":{\"name\":\"x\",\"email\":\"y\"},\"lines\":[{\"sku\":1,\"cost\":2},{\"cost\":3}]}", .{})).object;
    for ([_][3][]const u8{
        .{ "user.name", "", "{\"user\":{\"name\":\"x\"}}" },
        .{ "", "user.email", "{\"id\":1,\"user\":{\"name\":\"x\"},\"lines\":[{\"sku\":1,\"cost\":2},{\"cost\":3}]}" },
        .{ "user", "user.email", "{\"user\":{\"name\":\"x\"}}" },
        .{ "lines.sku", "", "{\"lines\":[{\"sku\":1}]}" },
        .{ "", "lines.cost", "{\"id\":1,\"user\":{\"name\":\"x\",\"email\":\"y\"},\"lines\":[{\"sku\":1},{}]}" },
        .{ "u*", "", "{\"user\":{\"name\":\"x\",\"email\":\"y\"}}" },
        .{ "use", "", "{}" },
    }) |one| {
        const include: []const []const u8 = if (one[0].len > 0) &.{one[0]} else &.{};
        const exclude: []const []const u8 = if (one[1].len > 0) &.{one[1]} else &.{};
        const got = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = try shaped(a, whole, "", include, exclude) }, .{});
        try std.testing.expectEqualStrings(one[2], got);
    }
}

test "a schema takes up what changed in the part of it that an API knows, and nothing else" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const have = Schema{
        .id = "sku",
        .fields = &.{ "title", "body" },
        .columns = &.{ .{ .name = "kind", .kind = .keyword }, .{ .name = "hidden", .kind = .int } },
        .vectors = &.{.{ .name = "e", .dims = 2, .quantization = .f32 }},
        .text = .{ .split = .whitespace, .separators = "_", .stem = .english, .cjk_bigrams = true, .rules = .first },
    };
    const was = Schema{ .fields = &.{ "title", "body" }, .columns = &.{ .{ .name = "kind", .kind = .keyword }, .{ .name = "gone", .kind = .int } } };

    // No change is none, whatever `was` does not know.
    try std.testing.expectEqualDeep(have, try have.changed(arena, was, was));

    var want = have;
    want.fields = &.{ "body", "tags" };
    want.columns = &.{ .{ .name = "kind", .kind = .int }, .{ .name = "rank", .kind = .float }, .{ .name = "hidden", .kind = .int } };
    want.text.separators = "/";
    try std.testing.expectEqualDeep(want, try have.changed(arena, was, .{
        .fields = &.{ "body", "tags" },
        // `gone` is said to be there still, and is not brought back by that.
        .columns = &.{ .{ .name = "kind", .kind = .int }, .{ .name = "gone", .kind = .int }, .{ .name = "rank", .kind = .float } },
        .text = .{ .separators = "/" },
    }));

    // A vector and an id are changed when they are what is named.
    const other = [_]vector.Spec{.{ .name = "e", .dims = 3 }};
    const third = try have.changed(arena, was, .{ .id = "id2", .fields = was.fields, .columns = was.columns, .vectors = &other });
    try std.testing.expectEqualStrings("id2", third.id);
    try std.testing.expectEqualDeep(@as([]const vector.Spec, &other), third.vectors);
}
