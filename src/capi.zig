//! The C ABI. Every exported symbol carries a `_v1` suffix: a breaking change adds a `_v2`
//! symbol next to it instead of changing this one, so existing callers keep working.
//!
//! Rules:
//! - Status codes, never Zig errors, cross the boundary.
//! - Option structs start with their own size, so new fields can be added later.
//! - Memory allocated here is only ever freed here, through an exported free function.
const std = @import("std");
const search = @import("search");

pub const Status = enum(c_int) {
    ok = 0,
    invalid_argument = 1,
};

/// The library version as major * 10000 + minor * 100 + patch.
export fn zig_search_version_v1() u32 {
    return search.versionNumber();
}

test "version through the C ABI" {
    try std.testing.expectEqual(search.versionNumber(), zig_search_version_v1());
}
