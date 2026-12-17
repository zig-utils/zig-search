//! A document as it comes in: one JSON object. This file says what of it is indexed.
//!
//! A schema names the member that identifies a document, the members whose text is searched,
//! and the members kept as columns. `read` takes those out of a document. The document itself
//! is stored as it came, so a segment can always be built again from its stored documents.
const std = @import("std");
const Allocator = std.mem.Allocator;
const columns = @import("columns.zig");

pub const Schema = struct {
    /// The member that identifies a document: a string or a whole number.
    id: []const u8 = "id",
    /// Searched text, most important first.
    fields: []const []const u8,
    columns: []const columns.Spec = &.{},

    /// A copy that owns its names.
    pub fn dupe(self: Schema, arena: Allocator) !Schema {
        const fields = try arena.alloc([]const u8, self.fields.len);
        for (fields, self.fields) |*slot, name| slot.* = try arena.dupe(u8, name);
        const specs = try arena.alloc(columns.Spec, self.columns.len);
        for (specs, self.columns) |*slot, spec| slot.* = .{ .name = try arena.dupe(u8, spec.name), .kind = spec.kind };
        return .{ .id = try arena.dupe(u8, self.id), .fields = fields, .columns = specs };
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
    /// Values that were not of their column's kind, and so were left out.
    mistyped: usize,
};

pub const Error = error{NotAnObject} || Allocator.Error;

/// What the schema takes from a document. Everything returned lives in `scratch`.
pub fn read(scratch: Allocator, schema: Schema, json: []const u8) Error!Read {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotAnObject,
    };
    if (parsed != .object) return error.NotAnObject;
    const values = try scratch.alloc([]const u8, schema.fields.len);
    for (schema.fields, values) |name, *value| value.* = try textOf(scratch, parsed.object.get(name));
    const column_values = try scratch.alloc(columns.Value, schema.columns.len);
    var mistyped: usize = 0;
    for (schema.columns, column_values) |spec, *value| {
        value.* = try columnValue(scratch, spec.kind, parsed.object.get(spec.name), &mistyped);
    }
    return .{ .id = try idText(scratch, parsed.object.get(schema.id)), .values = values, .column_values = column_values, .mistyped = mistyped };
}

/// Only the id of a document, or null when it has none.
pub fn idOf(scratch: Allocator, schema: Schema, json: []const u8) Allocator.Error!?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    return idText(scratch, parsed.object.get(schema.id));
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

/// The text to index for a JSON value: a string as it is, a number as written, the strings of
/// an array one per line. Anything else has no text.
fn textOf(scratch: Allocator, maybe_value: ?std.json.Value) Allocator.Error![]const u8 {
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
