const std = @import("std");
const search = @import("search");
const cpu = @import("cpu.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout.interface;

    try out.print("zig-search {f}\n", .{search.version});
    try out.print("cpu: {s}\n", .{@tagName(cpu.detect())});
    try out.flush();
}
