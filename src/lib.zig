//! zig-search: a full-text and vector search engine.
//!
//! This file is the Zig API. Everything here is free of global state, so one process can hold
//! several independent indexes and the C ABI in capi.zig can wrap it directly.
const std = @import("std");
const build_options = @import("build_options");

/// The library version, read from build.zig.zon at build time.
pub const version: std.SemanticVersion = std.SemanticVersion.parse(build_options.version) catch unreachable;

/// The version as one integer: major * 10000 + minor * 100 + patch.
pub fn versionNumber() u32 {
    return @intCast(version.major * 10_000 + version.minor * 100 + version.patch);
}

test "the version comes from build.zig.zon" {
    try std.testing.expectEqualStrings(build_options.version, std.fmt.comptimePrint("{d}.{d}.{d}", .{ version.major, version.minor, version.patch }));
}

pub const stemmer = @import("stemmer.zig");
pub const analysis = @import("analysis.zig");
pub const fst = @import("fst.zig");
pub const levenshtein = @import("levenshtein.zig");
pub const postings = @import("postings.zig");
pub const lz4 = @import("lz4.zig");
pub const segment = @import("segment.zig");
pub const columns = @import("columns.zig");
pub const filter = @import("filter.zig");
pub const query = @import("query.zig");
pub const document = @import("document.zig");
pub const wal = @import("wal.zig");
pub const collection = @import("collection.zig");
pub const merge = @import("merge.zig");
pub const bulk = @import("bulk.zig");
pub const power = @import("power.zig");
pub const cpu = @import("cpu.zig");
pub const vector = @import("vector.zig");
pub const snapshot = @import("snapshot.zig");
pub const raft = @import("raft.zig");

test {
    std.testing.refAllDecls(@This());
}
