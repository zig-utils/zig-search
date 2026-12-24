//! Vector index: memory-mapped HNSW with scalar int8 and binary quantization,
//! filtered kNN using `segment.Allow`, and Reciprocal Rank Fusion for hybrid search.
//!
//! Layout of a flat, zero-copy memory-mappable index (`ZVEC0001`):
//!
//!     magic (8):      "ZVEC0001"
//!     dims (u16), metric (u8), quantization (u8)
//!     m (u16), max_level (u16)
//!     entry_point (u32), count (u32)
//!     node_to_doc:    count * u32              (segment doc id for each node)
//!     vectors:        count * stride           (quantized payload per node)
//!     levels:         count * u8               (top layer of each node)
//!     level_offsets:  (count + 1) * u32        (cumulative layer slots per node)
//!     adj_offsets:    (total_slots + 1) * u32  (CSR offsets into adj_nodes)
//!     adj_nodes:      total_edges * u32        (neighbor node ids)
//!
//! Opening an index validates the header and slices the existing bytes with zero
//! heap allocations, so an index lives in the OS page cache via `mmap`.
const std = @import("std");
const builtin = @import("builtin");
const cpu = @import("cpu.zig");
const Allocator = std.mem.Allocator;

const has_arm_dotprod = builtin.cpu.arch == .aarch64 and
    std.Target.aarch64.featureSetHas(builtin.cpu.features, .dotprod);

var detected_variant: std.atomic.Value(u8) = .init(0);

/// Returns the detected CPU SIMD variant (cached after the first call).
pub inline fn activeSimdVariant() cpu.Variant {
    const raw = detected_variant.load(.monotonic);
    if (raw != 0) return @fromBackingInt(@intCast(raw - 1));
    const v = cpu.detect();
    detected_variant.store(@as(u8, @backingInt(v)) + 1, .monotonic);
    return v;
}

/// True when the host benefits from symmetric int8 graph traversal + asymmetric f32 top-K rerank
/// (ARM64 `FEAT_DotProd` or x86_64 AVX2/AVX-512).
inline fn useSymmetricInt8Traversal() bool {
    if (comptime has_arm_dotprod) return true;
    const v = activeSimdVariant();
    return switch (v) {
        .aarch64_dotprod, .aarch64_crypto_dotprod, .x86_64_v3, .x86_64_v3_sha, .x86_64_v4_vnni => true,
        else => false,
    };
}

inline fn prefetchVec(ptr: [*]const u8, stride: usize) void {
    @prefetch(ptr, .{ .rw = .read, .locality = 1, .cache = .data });
    if (stride > 64) @prefetch(ptr + 64, .{ .rw = .read, .locality = 1, .cache = .data });
    if (stride > 128) @prefetch(ptr + 128, .{ .rw = .read, .locality = 1, .cache = .data });
    if (stride > 192) @prefetch(ptr + 192, .{ .rw = .read, .locality = 1, .cache = .data });
}

inline fn sdot16(acc: @Vector(4, i32), a: @Vector(16, i8), b: @Vector(16, i8)) @Vector(4, i32) {
    var out = acc;
    asm ("sdot %[acc].4s, %[a].16b, %[b].16b"
        : [acc] "+w" (out),
        : [a] "w" (a),
          [b] "w" (b),
    );
    return out;
}

pub const magic = "ZVEC0001";
pub const magic_v2 = "ZVEC0002";

pub const min_hnsw_m: u16 = 4;
pub const max_hnsw_m: u16 = 128;
pub const max_ef_construction: u16 = 2048;
pub const max_dims: u16 = 16384;

pub const Metric = enum(u8) {
    cosine = 0,
    dot = 1,
    l2 = 2,
};

pub const Quantization = enum(u8) {
    int8 = 0,
    binary = 1,
    f16 = 2,
    f32 = 3,
    sq4 = 4,
};

pub const Spec = struct {
    name: []const u8,
    dims: u16,
    metric: Metric = .cosine,
    quantization: Quantization = .int8,
    m: u16 = 16,
    ef_construction: u16 = 128,

    pub fn validate(self: Spec) Error!void {
        if (self.name.len == 0 or self.dims == 0 or self.dims > max_dims) return error.InvalidVectorSpec;
        if (self.m < min_hnsw_m or self.m > max_hnsw_m) return error.InvalidVectorSpec;
        if (self.ef_construction < self.m or self.ef_construction > max_ef_construction) return error.InvalidVectorSpec;
    }
};

/// Same allow predicate contract as `segment.Allow` (decoupled to avoid circular imports).
pub const Allow = struct {
    context: *const anyopaque,
    passes: *const fn (context: *const anyopaque, doc: u32) bool,
    /// Optional: a bit for each document below `docs` that passes, or null when it is less
    /// work to ask about each. For a search that is about to ask about all of them.
    whole: ?*const fn (context: *const anyopaque, arena: Allocator) Allocator.Error!?[]const u64 = null,

    pub fn ok(self: ?Allow, doc: u32) bool {
        return if (self) |a| a.passes(a.context, doc) else true;
    }
};

pub const Hit = struct {
    doc: u32,
    /// Lower is closer: cosine distance `1 - cos`, negative dot `-dot`, L2 squared `||a-b||^2`, or Hamming distance.
    distance: f32,
};

/// Deadline / cancellation hook checked periodically during vector graph search and scans.
pub const Stop = struct {
    context: *const anyopaque,
    expired: *const fn (context: *const anyopaque) bool,
    hit: bool = false,
    ticks: u32 = 0,

    pub inline fn now(self: *Stop) bool {
        if (self.hit) return true;
        self.ticks +%= 1;
        if (self.ticks & 63 != 0) return false;
        if (self.expired(self.context)) {
            self.hit = true;
            return true;
        }
        return false;
    }
};

pub const SearchOptions = struct {
    /// Beam width during layer-0 search. Higher gives higher recall at slightly higher latency.
    ef: usize = 96,
    /// Optional document filter predicate (bitmaps / deleted mask / column filter).
    allow: ?Allow = null,
    /// If filtered HNSW returns fewer than `k` hits, fall back to a quantized SIMD scan over passing docs.
    fallback_scan: bool = true,
    /// Optional maximum distance cutoff: hits with `distance > max_distance` are excluded.
    max_distance: ?f32 = null,
    /// Optional cooperative deadline/cancellation handle.
    stop: ?*Stop = null,
};

pub const Error = error{
    InvalidVectorIndex,
    InvalidVectorSpec,
    DimensionMismatch,
};

/// Bytes per stored vector for a given `(dims, quantization)`.
/// - int8: `[scale: f32, norm_sq: f32, q: [dims]i8]` padded to 4-byte alignment
/// - binary: `[bits: ceil(dims/64) * 8 bytes]` (u64 words for SIMD popcount)
/// - f16: `[norm_sq: f32, vals: [dims]f16]` padded to 4-byte alignment
/// - f32: `[norm_sq: f32, vals: [dims]f32]`
pub fn vectorStride(dims: u16, quant: Quantization) usize {
    return switch (quant) {
        .int8 => std.mem.alignForward(usize, 8 + @as(usize, dims), 4),
        .binary => ((@as(usize, dims) + 63) / 64) * 8,
        .f16 => std.mem.alignForward(usize, 4 + @as(usize, dims) * 2, 4),
        .f32 => 4 + @as(usize, dims) * 4,
        .sq4 => std.mem.alignForward(usize, 12 + (@as(usize, dims) + 1) / 2, 4),
    };
}

/// Quantizes an `f32` vector into `out` (length `vectorStride(dims, quant)`).
/// Non-finite components are sanitized to `0.0`, and components are pre-scaled by `raw_max_abs`
/// before squaring so large floats (`|v| > 1e19`) never overflow `f32` norm calculations.
pub fn quantize(values: []const f32, metric: Metric, quant: Quantization, out: []u8) void {
    @memset(out, 0);
    var raw_max_abs: f32 = 0.0;
    for (values) |raw_v| {
        const v: f32 = if (std.math.isFinite(raw_v)) raw_v else 0.0;
        const a = @abs(v);
        if (a > raw_max_abs) raw_max_abs = a;
    }

    switch (quant) {
        .int8 => {
            if (raw_max_abs == 0.0) {
                std.mem.writeInt(u32, out[0..4], @bitCast(@as(f32, 1.0)), .little);
                std.mem.writeInt(u32, out[4..8], @bitCast(@as(f32, 0.0)), .little);
                return;
            }
            const inv_max: f32 = 1.0 / raw_max_abs;
            const scale: f32 = raw_max_abs / 127.0;
            const factor: f32 = 127.0 * inv_max;
            const q = out[8..][0..values.len];
            var scaled_norm_sq: f64 = 0.0;
            var q_norm_sq: f32 = 0.0;
            for (values, 0..) |raw_v, j| {
                const v: f32 = if (std.math.isFinite(raw_v)) raw_v else 0.0;
                const sv: f64 = @as(f64, v) * @as(f64, inv_max);
                scaled_norm_sq += sv * sv;
                const clamped = std.math.clamp(@round(v * factor), -127.0, 127.0);
                const qi: i8 = @intFromFloat(clamped);
                q[j] = @bitCast(qi);
                q_norm_sq += clamped * clamped;
            }
            // For cosine, normalize by the quantized vector's exact L2 norm so ||q * scale|| == 1.0 exactly,
            // eliminating norm-drift rounding bias with zero extra storage or query cost.
            const effective_scale: f32 = if (metric == .cosine and q_norm_sq > 0) 1.0 / @sqrt(q_norm_sq) else scale;
            const raw_norm_sq_f64 = scaled_norm_sq * @as(f64, raw_max_abs) * @as(f64, raw_max_abs);
            const raw_norm_sq: f32 = if (raw_norm_sq_f64 > std.math.floatMax(f32)) std.math.floatMax(f32) else @floatCast(raw_norm_sq_f64);
            // For distances the norm is that of what is kept, as the dot products are: with the
            // one it had before, each vector is off by an amount of its own, and that is more
            // than what tells neighbours apart when they all lie far from zero.
            const kept_norm_sq: f32 = @floatCast(@min(@as(f64, q_norm_sq) * @as(f64, scale) * @as(f64, scale), std.math.floatMax(f32)));
            const stored_norm_sq: f32 = switch (metric) {
                .cosine => if (q_norm_sq > 0) 1.0 else 0.0,
                .l2 => kept_norm_sq,
                .dot => raw_norm_sq,
            };
            std.mem.writeInt(u32, out[0..4], @bitCast(effective_scale), .little);
            std.mem.writeInt(u32, out[4..8], @bitCast(stored_norm_sq), .little);
        },
        .binary => {
            var j: usize = 0;
            while (j + 8 <= values.len) : (j += 8) {
                var byte: u8 = 0;
                inline for (0..8) |b| {
                    const rv = values[j + b];
                    if (std.math.isFinite(rv) and rv >= 0) byte |= @as(u8, 1) << b;
                }
                out[j / 8] = byte;
            }
            while (j < values.len) : (j += 1) {
                const rv = values[j];
                if (std.math.isFinite(rv) and rv >= 0) {
                    out[j / 8] |= @as(u8, 1) << @intCast(j % 8);
                }
            }
        },
        .f16 => {
            if (raw_max_abs == 0.0) {
                std.mem.writeInt(u32, out[0..4], @bitCast(@as(f32, 0.0)), .little);
                return;
            }
            const inv_max: f64 = 1.0 / @as(f64, raw_max_abs);
            var scaled_norm_sq: f64 = 0.0;
            for (values) |raw_v| {
                const v: f64 = if (std.math.isFinite(raw_v)) @as(f64, raw_v) * inv_max else 0.0;
                scaled_norm_sq += v * v;
            }
            const raw_norm = @sqrt(scaled_norm_sq) * @as(f64, raw_max_abs);
            const inv_norm: f64 = if (metric == .cosine and raw_norm > 0) 1.0 / raw_norm else 1.0;
            const stored_norm_sq: f32 = if (metric == .cosine)
                (if (raw_norm > 0) 1.0 else 0.0)
            else blk: {
                const nsq = raw_norm * raw_norm;
                break :blk if (nsq > std.math.floatMax(f32)) std.math.floatMax(f32) else @floatCast(nsq);
            };
            std.mem.writeInt(u32, out[0..4], @bitCast(stored_norm_sq), .little);
            const f16_max: f64 = 65504.0;
            for (values, 0..) |raw_v, j| {
                const v: f64 = if (std.math.isFinite(raw_v)) @as(f64, raw_v) * inv_norm else 0.0;
                const clamped: f32 = @floatCast(std.math.clamp(v, -f16_max, f16_max));
                const h: f16 = @floatCast(clamped);
                std.mem.writeInt(u16, out[4 + j * 2 ..][0..2], @bitCast(h), .little);
            }
        },
        .f32 => {
            if (raw_max_abs == 0.0) {
                std.mem.writeInt(u32, out[0..4], @bitCast(@as(f32, 0.0)), .little);
                return;
            }
            const inv_max: f64 = 1.0 / @as(f64, raw_max_abs);
            var scaled_norm_sq: f64 = 0.0;
            for (values) |raw_v| {
                const v: f64 = if (std.math.isFinite(raw_v)) @as(f64, raw_v) * inv_max else 0.0;
                scaled_norm_sq += v * v;
            }
            const raw_norm = @sqrt(scaled_norm_sq) * @as(f64, raw_max_abs);
            const inv_norm: f64 = if (metric == .cosine and raw_norm > 0) 1.0 / raw_norm else 1.0;
            const stored_norm_sq: f32 = if (metric == .cosine)
                (if (raw_norm > 0) 1.0 else 0.0)
            else blk: {
                const nsq = raw_norm * raw_norm;
                break :blk if (nsq > std.math.floatMax(f32)) std.math.floatMax(f32) else @floatCast(nsq);
            };
            std.mem.writeInt(u32, out[0..4], @bitCast(stored_norm_sq), .little);
            for (values, 0..) |raw_v, j| {
                const v: f32 = if (std.math.isFinite(raw_v)) @floatCast(@as(f64, raw_v) * inv_norm) else 0.0;
                std.mem.writeInt(u32, out[4 + j * 4 ..][0..4], @bitCast(v), .little);
            }
        },
        .sq4 => {
            if (raw_max_abs == 0.0) {
                std.mem.writeInt(u32, out[0..4], @bitCast(@as(f32, 0.0)), .little);
                std.mem.writeInt(u32, out[4..8], @bitCast(@as(f32, 0.0)), .little);
                std.mem.writeInt(u32, out[8..12], @bitCast(@as(f32, 0.0)), .little);
                return;
            }
            const inv_max: f64 = 1.0 / @as(f64, raw_max_abs);
            var scaled_norm_sq: f64 = 0.0;
            for (values) |raw_v| {
                const v: f64 = if (std.math.isFinite(raw_v)) @as(f64, raw_v) * inv_max else 0.0;
                scaled_norm_sq += v * v;
            }
            const raw_norm = @sqrt(scaled_norm_sq) * @as(f64, raw_max_abs);
            const inv_norm: f64 = if (metric == .cosine and raw_norm > 0) 1.0 / raw_norm else 1.0;

            var min_v: f64 = std.math.inf(f64);
            var max_v: f64 = -std.math.inf(f64);
            for (values) |raw_v| {
                const v: f64 = if (std.math.isFinite(raw_v)) @as(f64, raw_v) * inv_norm else 0.0;
                if (v < min_v) min_v = v;
                if (v > max_v) max_v = v;
            }
            const span = max_v - min_v;
            const scale: f32 = if (span > 0.0) @floatCast(span / 15.0) else 0.0;
            const inv_scale: f64 = if (span > 0.0) 15.0 / span else 0.0;
            const stored_norm_sq: f32 = if (metric == .cosine)
                (if (raw_norm > 0) 1.0 else 0.0)
            else blk: {
                const nsq = raw_norm * raw_norm;
                break :blk if (nsq > std.math.floatMax(f32)) std.math.floatMax(f32) else @floatCast(nsq);
            };
            std.mem.writeInt(u32, out[0..4], @bitCast(@as(f32, @floatCast(min_v))), .little);
            std.mem.writeInt(u32, out[4..8], @bitCast(scale), .little);
            std.mem.writeInt(u32, out[8..12], @bitCast(stored_norm_sq), .little);
            const nibs = out[12..];
            var j: usize = 0;
            while (j < values.len) : (j += 2) {
                const v0: f64 = if (std.math.isFinite(values[j])) @as(f64, values[j]) * inv_norm else 0.0;
                const q0: u8 = if (span > 0.0) @intFromFloat(std.math.clamp(@round((v0 - min_v) * inv_scale), 0.0, 15.0)) else 0;
                var q1: u8 = 0;
                if (j + 1 < values.len) {
                    const v1: f64 = if (std.math.isFinite(values[j + 1])) @as(f64, values[j + 1]) * inv_norm else 0.0;
                    q1 = if (span > 0.0) @intFromFloat(std.math.clamp(@round((v1 - min_v) * inv_scale), 0.0, 15.0)) else 0;
                }
                nibs[j / 2] = q0 | (q1 << 4);
            }
        },
    }
}

/// SIMD int8 dot product over `dims` signed bytes (values in `[-127, 127]`).
/// Uses ARMv8.2 hardware `SDOT` (4×16 MACs per 64-byte iteration) when available,
/// falling back to paired `i16` accumulation (`2 * 127 * 127 = 32,258 <= 32,767`).
inline fn dotInt8(a: []const u8, b: []const u8) i32 {
    const len = a.len;
    var i: usize = 0;
    var sum: i32 = 0;
    if (comptime has_arm_dotprod) {
        var acc0: @Vector(4, i32) = @splat(0);
        var acc1: @Vector(4, i32) = @splat(0);
        var acc2: @Vector(4, i32) = @splat(0);
        var acc3: @Vector(4, i32) = @splat(0);
        while (i + 64 <= len) : (i += 64) {
            acc0 = sdot16(acc0, @bitCast(a[i..][0..16].*), @bitCast(b[i..][0..16].*));
            acc1 = sdot16(acc1, @bitCast(a[i + 16 ..][0..16].*), @bitCast(b[i + 16 ..][0..16].*));
            acc2 = sdot16(acc2, @bitCast(a[i + 32 ..][0..16].*), @bitCast(b[i + 32 ..][0..16].*));
            acc3 = sdot16(acc3, @bitCast(a[i + 48 ..][0..16].*), @bitCast(b[i + 48 ..][0..16].*));
        }
        while (i + 16 <= len) : (i += 16) {
            acc0 = sdot16(acc0, @bitCast(a[i..][0..16].*), @bitCast(b[i..][0..16].*));
        }
        sum = @reduce(.Add, (acc0 + acc1) + (acc2 + acc3));
    } else {
        var acc0: @Vector(8, i32) = @splat(0);
        var acc1: @Vector(8, i32) = @splat(0);
        while (i + 64 <= len) : (i += 64) {
            const va0: @Vector(16, i8) = @bitCast(a[i..][0..16].*);
            const vb0: @Vector(16, i8) = @bitCast(b[i..][0..16].*);
            const va1: @Vector(16, i8) = @bitCast(a[i + 16 ..][0..16].*);
            const vb1: @Vector(16, i8) = @bitCast(b[i + 16 ..][0..16].*);
            const sum01 = @as(@Vector(16, i16), va0) * @as(@Vector(16, i16), vb0) +
                @as(@Vector(16, i16), va1) * @as(@Vector(16, i16), vb1);
            const lo0: @Vector(8, i32) = @as(@Vector(8, i16), @shuffle(i16, sum01, undefined, [8]i32{ 0, 1, 2, 3, 4, 5, 6, 7 }));
            const hi0: @Vector(8, i32) = @as(@Vector(8, i16), @shuffle(i16, sum01, undefined, [8]i32{ 8, 9, 10, 11, 12, 13, 14, 15 }));
            acc0 += lo0 + hi0;

            const va2: @Vector(16, i8) = @bitCast(a[i + 32 ..][0..16].*);
            const vb2: @Vector(16, i8) = @bitCast(b[i + 32 ..][0..16].*);
            const va3: @Vector(16, i8) = @bitCast(a[i + 48 ..][0..16].*);
            const vb3: @Vector(16, i8) = @bitCast(b[i + 48 ..][0..16].*);
            const sum23 = @as(@Vector(16, i16), va2) * @as(@Vector(16, i16), vb2) +
                @as(@Vector(16, i16), va3) * @as(@Vector(16, i16), vb3);
            const lo1: @Vector(8, i32) = @as(@Vector(8, i16), @shuffle(i16, sum23, undefined, [8]i32{ 0, 1, 2, 3, 4, 5, 6, 7 }));
            const hi1: @Vector(8, i32) = @as(@Vector(8, i16), @shuffle(i16, sum23, undefined, [8]i32{ 8, 9, 10, 11, 12, 13, 14, 15 }));
            acc1 += lo1 + hi1;
        }
        while (i + 32 <= len) : (i += 32) {
            const va0: @Vector(16, i8) = @bitCast(a[i..][0..16].*);
            const vb0: @Vector(16, i8) = @bitCast(b[i..][0..16].*);
            const va1: @Vector(16, i8) = @bitCast(a[i + 16 ..][0..16].*);
            const vb1: @Vector(16, i8) = @bitCast(b[i + 16 ..][0..16].*);
            const sum01 = @as(@Vector(16, i16), va0) * @as(@Vector(16, i16), vb0) +
                @as(@Vector(16, i16), va1) * @as(@Vector(16, i16), vb1);
            const lo0: @Vector(8, i32) = @as(@Vector(8, i16), @shuffle(i16, sum01, undefined, [8]i32{ 0, 1, 2, 3, 4, 5, 6, 7 }));
            const hi0: @Vector(8, i32) = @as(@Vector(8, i16), @shuffle(i16, sum01, undefined, [8]i32{ 8, 9, 10, 11, 12, 13, 14, 15 }));
            acc0 += lo0 + hi0;
        }
        while (i + 16 <= len) : (i += 16) {
            const va: @Vector(16, i8) = @bitCast(a[i..][0..16].*);
            const vb: @Vector(16, i8) = @bitCast(b[i..][0..16].*);
            const prod = @as(@Vector(16, i16), va) * @as(@Vector(16, i16), vb);
            const lo: @Vector(8, i32) = @as(@Vector(8, i16), @shuffle(i16, prod, undefined, [8]i32{ 0, 1, 2, 3, 4, 5, 6, 7 }));
            const hi: @Vector(8, i32) = @as(@Vector(8, i16), @shuffle(i16, prod, undefined, [8]i32{ 8, 9, 10, 11, 12, 13, 14, 15 }));
            acc0 += lo + hi;
        }
        sum = @reduce(.Add, acc0 + acc1);
    }
    while (i < len) : (i += 1) {
        const ai: i8 = @bitCast(a[i]);
        const bi: i8 = @bitCast(b[i]);
        sum += @as(i32, ai) * @as(i32, bi);
    }
    return sum;
}

/// 4-way batched int8 dot product: loads query `a` ONCE per 4 candidate vectors `b0..b3`,
/// eliminating 75% of query loads and saturating all 4 SDOT / SIMD execution pipes.
inline fn dotInt8x4(a: []const u8, b0: []const u8, b1: []const u8, b2: []const u8, b3: []const u8) [4]i32 {
    const len = a.len;
    var i: usize = 0;
    var s0: i32 = 0;
    var s1: i32 = 0;
    var s2: i32 = 0;
    var s3: i32 = 0;
    if (comptime has_arm_dotprod) {
        var acc0: @Vector(4, i32) = @splat(0);
        var acc1: @Vector(4, i32) = @splat(0);
        var acc2: @Vector(4, i32) = @splat(0);
        var acc3: @Vector(4, i32) = @splat(0);
        while (i + 16 <= len) : (i += 16) {
            const va: @Vector(16, i8) = @bitCast(a[i..][0..16].*);
            acc0 = sdot16(acc0, va, @bitCast(b0[i..][0..16].*));
            acc1 = sdot16(acc1, va, @bitCast(b1[i..][0..16].*));
            acc2 = sdot16(acc2, va, @bitCast(b2[i..][0..16].*));
            acc3 = sdot16(acc3, va, @bitCast(b3[i..][0..16].*));
        }
        s0 = @reduce(.Add, acc0);
        s1 = @reduce(.Add, acc1);
        s2 = @reduce(.Add, acc2);
        s3 = @reduce(.Add, acc3);
    } else {
        var acc0: @Vector(8, i32) = @splat(0);
        var acc1: @Vector(8, i32) = @splat(0);
        var acc2: @Vector(8, i32) = @splat(0);
        var acc3: @Vector(8, i32) = @splat(0);
        while (i + 16 <= len) : (i += 16) {
            const va = @as(@Vector(16, i16), @as(@Vector(16, i8), @bitCast(a[i..][0..16].*)));
            inline for (.{ b0, b1, b2, b3 }, .{ &acc0, &acc1, &acc2, &acc3 }) |bx, acc| {
                const vb = @as(@Vector(16, i16), @as(@Vector(16, i8), @bitCast(bx[i..][0..16].*)));
                const prod = va * vb;
                const lo: @Vector(8, i32) = @as(@Vector(8, i16), @shuffle(i16, prod, undefined, [8]i32{ 0, 1, 2, 3, 4, 5, 6, 7 }));
                const hi: @Vector(8, i32) = @as(@Vector(8, i16), @shuffle(i16, prod, undefined, [8]i32{ 8, 9, 10, 11, 12, 13, 14, 15 }));
                acc.* += lo + hi;
            }
        }
        s0 = @reduce(.Add, acc0);
        s1 = @reduce(.Add, acc1);
        s2 = @reduce(.Add, acc2);
        s3 = @reduce(.Add, acc3);
    }
    while (i < len) : (i += 1) {
        const ai: i32 = @as(i8, @bitCast(a[i]));
        s0 += ai * @as(i32, @as(i8, @bitCast(b0[i])));
        s1 += ai * @as(i32, @as(i8, @bitCast(b1[i])));
        s2 += ai * @as(i32, @as(i8, @bitCast(b2[i])));
        s3 += ai * @as(i32, @as(i8, @bitCast(b3[i])));
    }
    return .{ s0, s1, s2, s3 };
}

/// SIMD Hamming distance over packed binary bytes.
/// On x86_64 uses 4× unrolled 64-bit hardware `POPCNT`; on ARM64 uses NEON `EOR + CNT + ADDV`.
inline fn hammingBytes(a: []const u8, b: []const u8) u32 {
    if (a.len == 16) {
        if (comptime builtin.cpu.arch != .x86_64) {
            const va: @Vector(16, u8) = a[0..16].*;
            const vb: @Vector(16, u8) = b[0..16].*;
            return @reduce(.Add, @as(@Vector(16, u8), @popCount(va ^ vb)));
        }
        const w0 = std.mem.readInt(u64, a[0..8], .little) ^ std.mem.readInt(u64, b[0..8], .little);
        const w1 = std.mem.readInt(u64, a[8..16], .little) ^ std.mem.readInt(u64, b[8..16], .little);
        return @as(u32, @popCount(w0)) + @as(u32, @popCount(w1));
    }
    var total: u32 = 0;
    var i: usize = 0;
    if (comptime builtin.cpu.arch == .x86_64) {
        while (i + 32 <= a.len) : (i += 32) {
            const w0 = std.mem.readInt(u64, a[i..][0..8], .little) ^ std.mem.readInt(u64, b[i..][0..8], .little);
            const w1 = std.mem.readInt(u64, a[i + 8 ..][0..8], .little) ^ std.mem.readInt(u64, b[i + 8 ..][0..8], .little);
            const w2 = std.mem.readInt(u64, a[i + 16 ..][0..8], .little) ^ std.mem.readInt(u64, b[i + 16 ..][0..8], .little);
            const w3 = std.mem.readInt(u64, a[i + 24 ..][0..8], .little) ^ std.mem.readInt(u64, b[i + 24 ..][0..8], .little);
            total += @as(u32, @popCount(w0)) + @as(u32, @popCount(w1)) + @as(u32, @popCount(w2)) + @as(u32, @popCount(w3));
        }
    } else {
        while (i + 32 <= a.len) : (i += 32) {
            const va0: @Vector(16, u8) = a[i..][0..16].*;
            const vb0: @Vector(16, u8) = b[i..][0..16].*;
            const va1: @Vector(16, u8) = a[i + 16 ..][0..16].*;
            const vb1: @Vector(16, u8) = b[i + 16 ..][0..16].*;
            const pc8 = @as(@Vector(16, u8), @popCount(va0 ^ vb0)) + @as(@Vector(16, u8), @popCount(va1 ^ vb1));
            total += @reduce(.Add, @as(@Vector(16, u16), pc8));
        }
    }
    while (i + 8 <= a.len) : (i += 8) {
        const wa = std.mem.readInt(u64, a[i..][0..8], .little);
        const wb = std.mem.readInt(u64, b[i..][0..8], .little);
        total += @popCount(wa ^ wb);
    }
    return total;
}

/// SIMD asymmetric dot product: f32 query against quantized i8 stored vector.
/// Uses 2x8-wide vectors on x86_64 (AVX2/SSE) and 4x4-wide NEON FMA on ARM64.
inline fn dotF32Int8(q: []const f32, doc_q: []const u8) f32 {
    const len = q.len;
    var i: usize = 0;
    var sum: f32 = 0.0;
    if (comptime builtin.cpu.arch == .x86_64) {
        var acc0: @Vector(8, f32) = @splat(0.0);
        var acc1: @Vector(8, f32) = @splat(0.0);
        while (i + 16 <= len) : (i += 16) {
            const raw0: @Vector(8, i8) = @bitCast(doc_q[i..][0..8].*);
            const raw1: @Vector(8, i8) = @bitCast(doc_q[i + 8 ..][0..8].*);
            const vq0: @Vector(8, f32) = q[i..][0..8].*;
            const vq1: @Vector(8, f32) = q[i + 8 ..][0..8].*;
            acc0 = @mulAdd(@Vector(8, f32), vq0, @as(@Vector(8, f32), @floatFromInt(raw0)), acc0);
            acc1 = @mulAdd(@Vector(8, f32), vq1, @as(@Vector(8, f32), @floatFromInt(raw1)), acc1);
        }
        while (i + 8 <= len) : (i += 8) {
            const raw0: @Vector(8, i8) = @bitCast(doc_q[i..][0..8].*);
            const vq0: @Vector(8, f32) = q[i..][0..8].*;
            acc0 = @mulAdd(@Vector(8, f32), vq0, @as(@Vector(8, f32), @floatFromInt(raw0)), acc0);
        }
        sum = @reduce(.Add, acc0 + acc1);
    } else {
        var acc0: @Vector(4, f32) = @splat(0.0);
        var acc1: @Vector(4, f32) = @splat(0.0);
        var acc2: @Vector(4, f32) = @splat(0.0);
        var acc3: @Vector(4, f32) = @splat(0.0);
        while (i + 16 <= len) : (i += 16) {
            const raw0: @Vector(4, i8) = @bitCast(doc_q[i..][0..4].*);
            const raw1: @Vector(4, i8) = @bitCast(doc_q[i + 4 ..][0..4].*);
            const raw2: @Vector(4, i8) = @bitCast(doc_q[i + 8 ..][0..4].*);
            const raw3: @Vector(4, i8) = @bitCast(doc_q[i + 12 ..][0..4].*);
            const vq0: @Vector(4, f32) = q[i..][0..4].*;
            const vq1: @Vector(4, f32) = q[i + 4 ..][0..4].*;
            const vq2: @Vector(4, f32) = q[i + 8 ..][0..4].*;
            const vq3: @Vector(4, f32) = q[i + 12 ..][0..4].*;
            acc0 = @mulAdd(@Vector(4, f32), vq0, @as(@Vector(4, f32), @floatFromInt(raw0)), acc0);
            acc1 = @mulAdd(@Vector(4, f32), vq1, @as(@Vector(4, f32), @floatFromInt(raw1)), acc1);
            acc2 = @mulAdd(@Vector(4, f32), vq2, @as(@Vector(4, f32), @floatFromInt(raw2)), acc2);
            acc3 = @mulAdd(@Vector(4, f32), vq3, @as(@Vector(4, f32), @floatFromInt(raw3)), acc3);
        }
        while (i + 4 <= len) : (i += 4) {
            const vq: @Vector(4, f32) = q[i..][0..4].*;
            const raw: @Vector(4, i8) = @bitCast(doc_q[i..][0..4].*);
            acc0 = @mulAdd(@Vector(4, f32), vq, @as(@Vector(4, f32), @floatFromInt(raw)), acc0);
        }
        sum = @reduce(.Add, (acc0 + acc1) + (acc2 + acc3));
    }
    while (i < len) : (i += 1) {
        const di: i8 = @bitCast(doc_q[i]);
        sum += q[i] * @as(f32, @floatFromInt(di));
    }
    return sum;
}

inline fn dotF32F16(q: []const f32, doc_f16: []const u8) f32 {
    const len = q.len;
    var acc0: @Vector(8, f32) = @splat(0.0);
    var acc1: @Vector(8, f32) = @splat(0.0);
    var acc2: @Vector(8, f32) = @splat(0.0);
    var acc3: @Vector(8, f32) = @splat(0.0);
    var i: usize = 0;
    if (comptime builtin.cpu.arch.endian() == .little) {
        while (i + 32 <= len) : (i += 32) {
            const vf0: @Vector(8, f16) = @bitCast(@as(@Vector(8, u16), @bitCast(doc_f16[i * 2 ..][0..16].*)));
            const vf1: @Vector(8, f16) = @bitCast(@as(@Vector(8, u16), @bitCast(doc_f16[(i + 8) * 2 ..][0..16].*)));
            const vf2: @Vector(8, f16) = @bitCast(@as(@Vector(8, u16), @bitCast(doc_f16[(i + 16) * 2 ..][0..16].*)));
            const vf3: @Vector(8, f16) = @bitCast(@as(@Vector(8, u16), @bitCast(doc_f16[(i + 24) * 2 ..][0..16].*)));
            acc0 = @mulAdd(@Vector(8, f32), q[i..][0..8].*, @as(@Vector(8, f32), @floatCast(vf0)), acc0);
            acc1 = @mulAdd(@Vector(8, f32), q[i + 8 ..][0..8].*, @as(@Vector(8, f32), @floatCast(vf1)), acc1);
            acc2 = @mulAdd(@Vector(8, f32), q[i + 16 ..][0..8].*, @as(@Vector(8, f32), @floatCast(vf2)), acc2);
            acc3 = @mulAdd(@Vector(8, f32), q[i + 24 ..][0..8].*, @as(@Vector(8, f32), @floatCast(vf3)), acc3);
        }
        while (i + 8 <= len) : (i += 8) {
            const raw_u16: @Vector(8, u16) = @bitCast(doc_f16[i * 2 ..][0..16].*);
            const vf16: @Vector(8, f16) = @bitCast(raw_u16);
            const vq: @Vector(8, f32) = q[i..][0..8].*;
            acc0 = @mulAdd(@Vector(8, f32), vq, @as(@Vector(8, f32), @floatCast(vf16)), acc0);
        }
    }
    var sum: f32 = @reduce(.Add, (acc0 + acc1) + (acc2 + acc3));
    while (i < len) : (i += 1) {
        const h: f16 = @bitCast(std.mem.readInt(u16, doc_f16[i * 2 ..][0..2], .little));
        sum += q[i] * @as(f32, @floatCast(h));
    }
    return sum;
}

inline fn dotF16F16(a: []const u8, b: []const u8, dims: u16) f32 {
    const len: usize = dims;
    var acc0: @Vector(8, f32) = @splat(0.0);
    var acc1: @Vector(8, f32) = @splat(0.0);
    var i: usize = 0;
    if (comptime builtin.cpu.arch.endian() == .little) {
        while (i + 16 <= len) : (i += 16) {
            const va0: @Vector(8, f16) = @bitCast(@as(@Vector(8, u16), @bitCast(a[i * 2 ..][0..16].*)));
            const vb0: @Vector(8, f16) = @bitCast(@as(@Vector(8, u16), @bitCast(b[i * 2 ..][0..16].*)));
            const va1: @Vector(8, f16) = @bitCast(@as(@Vector(8, u16), @bitCast(a[(i + 8) * 2 ..][0..16].*)));
            const vb1: @Vector(8, f16) = @bitCast(@as(@Vector(8, u16), @bitCast(b[(i + 8) * 2 ..][0..16].*)));
            acc0 = @mulAdd(@Vector(8, f32), @as(@Vector(8, f32), @floatCast(va0)), @as(@Vector(8, f32), @floatCast(vb0)), acc0);
            acc1 = @mulAdd(@Vector(8, f32), @as(@Vector(8, f32), @floatCast(va1)), @as(@Vector(8, f32), @floatCast(vb1)), acc1);
        }
        while (i + 8 <= len) : (i += 8) {
            const ra: @Vector(8, u16) = @bitCast(a[i * 2 ..][0..16].*);
            const rb: @Vector(8, u16) = @bitCast(b[i * 2 ..][0..16].*);
            const va: @Vector(8, f16) = @bitCast(ra);
            const vb: @Vector(8, f16) = @bitCast(rb);
            acc0 = @mulAdd(@Vector(8, f32), @as(@Vector(8, f32), @floatCast(va)), @as(@Vector(8, f32), @floatCast(vb)), acc0);
        }
    }
    var sum: f32 = @reduce(.Add, acc0 + acc1);
    while (i < len) : (i += 1) {
        const ha: f16 = @bitCast(std.mem.readInt(u16, a[i * 2 ..][0..2], .little));
        const hb: f16 = @bitCast(std.mem.readInt(u16, b[i * 2 ..][0..2], .little));
        sum += @as(f32, @floatCast(ha)) * @as(f32, @floatCast(hb));
    }
    return sum;
}

inline fn dotF32Bytes(q: []const f32, doc_f32: []const u8) f32 {
    const len = q.len;
    var acc0: @Vector(8, f32) = @splat(0.0);
    var acc1: @Vector(8, f32) = @splat(0.0);
    var acc2: @Vector(8, f32) = @splat(0.0);
    var acc3: @Vector(8, f32) = @splat(0.0);
    var i: usize = 0;
    if (comptime builtin.cpu.arch.endian() == .little) {
        while (i + 32 <= len) : (i += 32) {
            acc0 = @mulAdd(@Vector(8, f32), q[i..][0..8].*, @as(@Vector(8, f32), @bitCast(doc_f32[i * 4 ..][0..32].*)), acc0);
            acc1 = @mulAdd(@Vector(8, f32), q[i + 8 ..][0..8].*, @as(@Vector(8, f32), @bitCast(doc_f32[(i + 8) * 4 ..][0..32].*)), acc1);
            acc2 = @mulAdd(@Vector(8, f32), q[i + 16 ..][0..8].*, @as(@Vector(8, f32), @bitCast(doc_f32[(i + 16) * 4 ..][0..32].*)), acc2);
            acc3 = @mulAdd(@Vector(8, f32), q[i + 24 ..][0..8].*, @as(@Vector(8, f32), @bitCast(doc_f32[(i + 24) * 4 ..][0..32].*)), acc3);
        }
        while (i + 8 <= len) : (i += 8) {
            const vq: @Vector(8, f32) = q[i..][0..8].*;
            const vd: @Vector(8, f32) = @bitCast(doc_f32[i * 4 ..][0..32].*);
            acc0 = @mulAdd(@Vector(8, f32), vq, vd, acc0);
        }
    }
    var sum: f32 = @reduce(.Add, (acc0 + acc1) + (acc2 + acc3));
    while (i < len) : (i += 1) {
        const d: f32 = @bitCast(std.mem.readInt(u32, doc_f32[i * 4 ..][0..4], .little));
        sum += q[i] * d;
    }
    return sum;
}

inline fn dotF32F32Bytes(a: []const u8, b: []const u8, dims: u16) f32 {
    const len: usize = dims;
    var acc0: @Vector(8, f32) = @splat(0.0);
    var acc1: @Vector(8, f32) = @splat(0.0);
    var acc2: @Vector(8, f32) = @splat(0.0);
    var acc3: @Vector(8, f32) = @splat(0.0);
    var i: usize = 0;
    if (comptime builtin.cpu.arch.endian() == .little) {
        while (i + 32 <= len) : (i += 32) {
            acc0 = @mulAdd(@Vector(8, f32), @as(@Vector(8, f32), @bitCast(a[i * 4 ..][0..32].*)), @as(@Vector(8, f32), @bitCast(b[i * 4 ..][0..32].*)), acc0);
            acc1 = @mulAdd(@Vector(8, f32), @as(@Vector(8, f32), @bitCast(a[(i + 8) * 4 ..][0..32].*)), @as(@Vector(8, f32), @bitCast(b[(i + 8) * 4 ..][0..32].*)), acc1);
            acc2 = @mulAdd(@Vector(8, f32), @as(@Vector(8, f32), @bitCast(a[(i + 16) * 4 ..][0..32].*)), @as(@Vector(8, f32), @bitCast(b[(i + 16) * 4 ..][0..32].*)), acc2);
            acc3 = @mulAdd(@Vector(8, f32), @as(@Vector(8, f32), @bitCast(a[(i + 24) * 4 ..][0..32].*)), @as(@Vector(8, f32), @bitCast(b[(i + 24) * 4 ..][0..32].*)), acc3);
        }
        while (i + 8 <= len) : (i += 8) {
            const va: @Vector(8, f32) = @bitCast(a[i * 4 ..][0..32].*);
            const vb: @Vector(8, f32) = @bitCast(b[i * 4 ..][0..32].*);
            acc0 = @mulAdd(@Vector(8, f32), va, vb, acc0);
        }
    }
    var sum: f32 = @reduce(.Add, (acc0 + acc1) + (acc2 + acc3));
    while (i < len) : (i += 1) {
        const va: f32 = @bitCast(std.mem.readInt(u32, a[i * 4 ..][0..4], .little));
        const vb: f32 = @bitCast(std.mem.readInt(u32, b[i * 4 ..][0..4], .little));
        sum += va * vb;
    }
    return sum;
}

/// Direct SIMD L2 squared `sum((q[i] - doc[i])^2)` avoiding `||q||^2 + ||d||^2 - 2*q·d` catastrophic cancellation.
inline fn l2F32Bytes(q: []const f32, doc_f32: []const u8) f32 {
    const len = q.len;
    var acc0: @Vector(8, f32) = @splat(0.0);
    var acc1: @Vector(8, f32) = @splat(0.0);
    var i: usize = 0;
    if (comptime builtin.cpu.arch.endian() == .little) {
        while (i + 16 <= len) : (i += 16) {
            const vq0: @Vector(8, f32) = q[i..][0..8].*;
            const vd0: @Vector(8, f32) = @bitCast(doc_f32[i * 4 ..][0..32].*);
            const diff0 = vq0 - vd0;
            acc0 = @mulAdd(@Vector(8, f32), diff0, diff0, acc0);

            const vq1: @Vector(8, f32) = q[i + 8 ..][0..8].*;
            const vd1: @Vector(8, f32) = @bitCast(doc_f32[(i + 8) * 4 ..][0..32].*);
            const diff1 = vq1 - vd1;
            acc1 = @mulAdd(@Vector(8, f32), diff1, diff1, acc1);
        }
        while (i + 8 <= len) : (i += 8) {
            const vq: @Vector(8, f32) = q[i..][0..8].*;
            const vd: @Vector(8, f32) = @bitCast(doc_f32[i * 4 ..][0..32].*);
            const diff = vq - vd;
            acc0 = @mulAdd(@Vector(8, f32), diff, diff, acc0);
        }
    }
    var sum: f32 = @reduce(.Add, acc0 + acc1);
    while (i < len) : (i += 1) {
        const d: f32 = @bitCast(std.mem.readInt(u32, doc_f32[i * 4 ..][0..4], .little));
        const diff = q[i] - d;
        sum += diff * diff;
    }
    return sum;
}

inline fn l2F32F32Bytes(a: []const u8, b: []const u8, dims: u16) f32 {
    const len: usize = dims;
    var acc0: @Vector(8, f32) = @splat(0.0);
    var i: usize = 0;
    if (comptime builtin.cpu.arch.endian() == .little) {
        while (i + 8 <= len) : (i += 8) {
            const va: @Vector(8, f32) = @bitCast(a[i * 4 ..][0..32].*);
            const vb: @Vector(8, f32) = @bitCast(b[i * 4 ..][0..32].*);
            const diff = va - vb;
            acc0 = @mulAdd(@Vector(8, f32), diff, diff, acc0);
        }
    }
    var sum: f32 = @reduce(.Add, acc0);
    while (i < len) : (i += 1) {
        const va: f32 = @bitCast(std.mem.readInt(u32, a[i * 4 ..][0..4], .little));
        const vb: f32 = @bitCast(std.mem.readInt(u32, b[i * 4 ..][0..4], .little));
        const diff = va - vb;
        sum += diff * diff;
    }
    return sum;
}

inline fn l2F32F16(q: []const f32, doc_f16: []const u8) f32 {
    const len = q.len;
    var acc0: @Vector(8, f32) = @splat(0.0);
    var i: usize = 0;
    if (comptime builtin.cpu.arch.endian() == .little) {
        while (i + 8 <= len) : (i += 8) {
            const raw_u16: @Vector(8, u16) = @bitCast(doc_f16[i * 2 ..][0..16].*);
            const vf16: @Vector(8, f16) = @bitCast(raw_u16);
            const vq: @Vector(8, f32) = q[i..][0..8].*;
            const diff = vq - @as(@Vector(8, f32), @floatCast(vf16));
            acc0 = @mulAdd(@Vector(8, f32), diff, diff, acc0);
        }
    }
    var sum: f32 = @reduce(.Add, acc0);
    while (i < len) : (i += 1) {
        const h: f16 = @bitCast(std.mem.readInt(u16, doc_f16[i * 2 ..][0..2], .little));
        const diff = q[i] - @as(f32, @floatCast(h));
        sum += diff * diff;
    }
    return sum;
}

inline fn l2F16F16(a: []const u8, b: []const u8, dims: u16) f32 {
    const len: usize = dims;
    var acc0: @Vector(8, f32) = @splat(0.0);
    var i: usize = 0;
    if (comptime builtin.cpu.arch.endian() == .little) {
        while (i + 8 <= len) : (i += 8) {
            const ra: @Vector(8, u16) = @bitCast(a[i * 2 ..][0..16].*);
            const rb: @Vector(8, u16) = @bitCast(b[i * 2 ..][0..16].*);
            const va: @Vector(8, f16) = @bitCast(ra);
            const vb: @Vector(8, f16) = @bitCast(rb);
            const diff = @as(@Vector(8, f32), @floatCast(va)) - @as(@Vector(8, f32), @floatCast(vb));
            acc0 = @mulAdd(@Vector(8, f32), diff, diff, acc0);
        }
    }
    var sum: f32 = @reduce(.Add, acc0);
    while (i < len) : (i += 1) {
        const ha: f16 = @bitCast(std.mem.readInt(u16, a[i * 2 ..][0..2], .little));
        const hb: f16 = @bitCast(std.mem.readInt(u16, b[i * 2 ..][0..2], .little));
        const diff = @as(f32, @floatCast(ha)) - @as(f32, @floatCast(hb));
        sum += diff * diff;
    }
    return sum;
}

inline fn l2F32Int8(q: []const f32, doc_q: []const u8, sb: f32) f32 {
    const len = q.len;
    const vsb: @Vector(8, f32) = @splat(sb);
    var acc0: @Vector(8, f32) = @splat(0.0);
    var i: usize = 0;
    while (i + 8 <= len) : (i += 8) {
        const raw: @Vector(8, i8) = @bitCast(doc_q[i..][0..8].*);
        const vq: @Vector(8, f32) = q[i..][0..8].*;
        const diff = vq - (@as(@Vector(8, f32), @floatFromInt(raw)) * vsb);
        acc0 = @mulAdd(@Vector(8, f32), diff, diff, acc0);
    }
    var sum: f32 = @reduce(.Add, acc0);
    while (i < len) : (i += 1) {
        const di: i8 = @bitCast(doc_q[i]);
        const diff = q[i] - (@as(f32, @floatFromInt(di)) * sb);
        sum += diff * diff;
    }
    return sum;
}

inline fn asymmetricDistanceF16(q_norm: []const f32, q_norm_sq: f32, doc_bytes: []const u8, dims: u16, metric: Metric) f32 {
    _ = q_norm_sq;
    if (metric == .l2) return l2F32F16(q_norm, doc_bytes[4..][0 .. @as(usize, dims) * 2]);
    const dot = dotF32F16(q_norm, doc_bytes[4..][0 .. @as(usize, dims) * 2]);
    return switch (metric) {
        .cosine => 1.0 - dot,
        .dot => -dot,
        .l2 => unreachable,
    };
}

inline fn asymmetricDistanceF32(q_norm: []const f32, q_norm_sq: f32, doc_bytes: []const u8, dims: u16, metric: Metric) f32 {
    _ = q_norm_sq;
    if (metric == .l2) return l2F32Bytes(q_norm, doc_bytes[4..][0 .. @as(usize, dims) * 4]);
    const dot = dotF32Bytes(q_norm, doc_bytes[4..][0 .. @as(usize, dims) * 4]);
    return switch (metric) {
        .cosine => 1.0 - dot,
        .dot => -dot,
        .l2 => unreachable,
    };
}

/// Asymmetric distance from a prepared f32 query (`q_norm` normalized for cosine, `q_norm_sq` raw norm^2)
/// to a quantized stored vector `doc_bytes`.
inline fn asymmetricDistanceInt8(q_norm: []const f32, q_norm_sq: f32, doc_bytes: []const u8, dims: u16, metric: Metric) f32 {
    _ = q_norm_sq;
    const sb: f32 = @bitCast(std.mem.readInt(u32, doc_bytes[0..4], .little));
    if (metric == .l2) return l2F32Int8(q_norm, doc_bytes[8..][0..dims], sb);
    const dot = dotF32Int8(q_norm, doc_bytes[8..][0..dims]) * sb;
    return switch (metric) {
        .cosine => 1.0 - dot,
        .dot => -dot,
        .l2 => unreachable,
    };
}

inline fn asymmetricDistanceSq4(q_norm: []const f32, doc_bytes: []const u8, dims: u16, metric: Metric) f32 {
    const min_v: f32 = @bitCast(std.mem.readInt(u32, doc_bytes[0..4], .little));
    const scale: f32 = @bitCast(std.mem.readInt(u32, doc_bytes[4..8], .little));
    const nibs = doc_bytes[12..];
    const len: usize = dims;
    if (metric == .l2) {
        var acc: f32 = 0.0;
        var i: usize = 0;
        while (i + 1 < len) : (i += 2) {
            const packed_byte = nibs[i / 2];
            const d0 = q_norm[i] - (min_v + @as(f32, @floatFromInt(packed_byte & 0x0F)) * scale);
            const d1 = q_norm[i + 1] - (min_v + @as(f32, @floatFromInt(packed_byte >> 4)) * scale);
            acc += d0 * d0 + d1 * d1;
        }
        if (i < len) {
            const d0 = q_norm[i] - (min_v + @as(f32, @floatFromInt(nibs[i / 2] & 0x0F)) * scale);
            acc += d0 * d0;
        }
        return acc;
    }
    var sum_q: f32 = 0.0;
    var sum_qn: f32 = 0.0;
    var i: usize = 0;
    while (i + 1 < len) : (i += 2) {
        const packed_byte = nibs[i / 2];
        const q0 = q_norm[i];
        const q1 = q_norm[i + 1];
        sum_q += q0 + q1;
        sum_qn += q0 * @as(f32, @floatFromInt(packed_byte & 0x0F)) + q1 * @as(f32, @floatFromInt(packed_byte >> 4));
    }
    if (i < len) {
        const q0 = q_norm[i];
        sum_q += q0;
        sum_qn += q0 * @as(f32, @floatFromInt(nibs[i / 2] & 0x0F));
    }
    const dot = min_v * sum_q + scale * sum_qn;
    return if (metric == .cosine) 1.0 - dot else -dot;
}

inline fn quantizedDistanceSq4(a: []const u8, b: []const u8, dims: u16, metric: Metric) f32 {
    const min_a: f32 = @bitCast(std.mem.readInt(u32, a[0..4], .little));
    const scale_a: f32 = @bitCast(std.mem.readInt(u32, a[4..8], .little));
    const min_b: f32 = @bitCast(std.mem.readInt(u32, b[0..4], .little));
    const scale_b: f32 = @bitCast(std.mem.readInt(u32, b[4..8], .little));
    const na = a[12..];
    const nb = b[12..];
    const len: usize = dims;
    var acc: f32 = 0.0;
    var i: usize = 0;
    while (i + 1 < len) : (i += 2) {
        const pa = na[i / 2];
        const pb = nb[i / 2];
        const va0 = min_a + @as(f32, @floatFromInt(pa & 0x0F)) * scale_a;
        const vb0 = min_b + @as(f32, @floatFromInt(pb & 0x0F)) * scale_b;
        const va1 = min_a + @as(f32, @floatFromInt(pa >> 4)) * scale_a;
        const vb1 = min_b + @as(f32, @floatFromInt(pb >> 4)) * scale_b;
        if (metric == .l2) {
            const d0 = va0 - vb0;
            const d1 = va1 - vb1;
            acc += d0 * d0 + d1 * d1;
        } else {
            acc += va0 * vb0 + va1 * vb1;
        }
    }
    if (i < len) {
        const va0 = min_a + @as(f32, @floatFromInt(na[i / 2] & 0x0F)) * scale_a;
        const vb0 = min_b + @as(f32, @floatFromInt(nb[i / 2] & 0x0F)) * scale_b;
        if (metric == .l2) {
            const d0 = va0 - vb0;
            acc += d0 * d0;
        } else {
            acc += va0 * vb0;
        }
    }
    return switch (metric) {
        .cosine => 1.0 - acc,
        .dot => -acc,
        .l2 => acc,
    };
}

/// Distance between two quantized vectors (lower is closer).
pub inline fn quantizedDistance(a: []const u8, b: []const u8, dims: u16, metric: Metric, quant: Quantization) f32 {
    switch (quant) {
        .int8 => {
            const sa: f32 = @bitCast(std.mem.readInt(u32, a[0..4], .little));
            const sb: f32 = @bitCast(std.mem.readInt(u32, b[0..4], .little));
            const dot: f32 = @as(f32, @floatFromInt(dotInt8(a[8..][0..dims], b[8..][0..dims]))) * sa * sb;
            return switch (metric) {
                .cosine => 1.0 - dot,
                .dot => -dot,
                .l2 => blk: {
                    const na: f32 = @bitCast(std.mem.readInt(u32, a[4..8], .little));
                    const nb: f32 = @bitCast(std.mem.readInt(u32, b[4..8], .little));
                    break :blk @max(0.0, na + nb - 2.0 * dot);
                },
            };
        },
        .binary => {
            return @floatFromInt(hammingBytes(a, b));
        },
        .f16 => {
            if (metric == .l2) return l2F16F16(a[4..], b[4..], dims);
            const dot = dotF16F16(a[4..], b[4..], dims);
            return switch (metric) {
                .cosine => 1.0 - dot,
                .dot => -dot,
                .l2 => unreachable,
            };
        },
        .f32 => {
            if (metric == .l2) return l2F32F32Bytes(a[4..], b[4..], dims);
            const dot = dotF32F32Bytes(a[4..], b[4..], dims);
            return switch (metric) {
                .cosine => 1.0 - dot,
                .dot => -dot,
                .l2 => unreachable,
            };
        },
        .sq4 => return quantizedDistanceSq4(a, b, dims, metric),
    }
}

/// Exact f32 distance (used as ground-truth oracle in tests and benchmarks).
pub fn exactF32Distance(a: []const f32, b: []const f32, metric: Metric) f32 {
    var dot: f32 = 0;
    var na: f32 = 0;
    var nb: f32 = 0;
    var l2: f32 = 0;
    for (a, b) |x, y| {
        dot += x * y;
        na += x * x;
        nb += y * y;
        const d = x - y;
        l2 += d * d;
    }
    return switch (metric) {
        .cosine => if (na > 0 and nb > 0) 1.0 - (dot / @sqrt(na * nb)) else 1.0,
        .dot => -dot,
        .l2 => l2,
    };
}

// ---- HNSW Builder ----

const Candidate = struct {
    node: u32,
    dist: f32,

    fn closer(_: void, a: Candidate, b: Candidate) bool {
        if (a.dist != b.dist) return a.dist < b.dist;
        return a.node < b.node;
    }

    fn orderMin(_: void, a: Candidate, b: Candidate) std.math.Order {
        if (a.dist < b.dist) return .lt;
        if (a.dist > b.dist) return .gt;
        return std.math.order(a.node, b.node);
    }

    fn orderMax(_: void, a: Candidate, b: Candidate) std.math.Order {
        if (a.dist > b.dist) return .lt;
        if (a.dist < b.dist) return .gt;
        return std.math.order(b.node, a.node);
    }

    inline fn closerThan(a: Candidate, b: Candidate) bool {
        return if (a.dist != b.dist) a.dist < b.dist else a.node < b.node;
    }

    inline fn worseThan(a: Candidate, b: Candidate) bool {
        return if (a.dist != b.dist) a.dist > b.dist else a.node > b.node;
    }
};

/// A candidate as one number, for distances that are whole numbers: the distance above, the
/// node below. Two of them are in the same order as the same two `Candidate`s, in one comparison.
inline fn packedCandidate(distance: u32, node: u32) u64 {
    return @as(u64, distance) << 32 | node;
}

inline fn closer(a: anytype, b: @TypeOf(a)) bool {
    return if (@TypeOf(a) == u64) a < b else Candidate.closerThan(a, b);
}

/// Inline min-heap over an `ArrayList` of `Candidate` or of packed ones.
inline fn minHeapPush(allocator: Allocator, heap: anytype, item: @typeInfo(@TypeOf(heap.items)).pointer.child) Allocator.Error!void {
    try heap.append(allocator, item);
    const items = heap.items;
    var at = items.len - 1;
    while (at > 0) {
        const parent = (at - 1) >> 1;
        if (!closer(item, items[parent])) break;
        items[at] = items[parent];
        at = parent;
    }
    items[at] = item;
}

inline fn minHeapPop(heap: anytype) ?@typeInfo(@TypeOf(heap.items)).pointer.child {
    const items = heap.items;
    if (items.len == 0) return null;
    const top = items[0];
    const last = items[items.len - 1];
    heap.items.len -= 1;
    const n = heap.items.len;
    if (n > 0) {
        var at: usize = 0;
        while (true) {
            const l = (at << 1) + 1;
            if (l >= n) break;
            const r = l + 1;
            const child = if (r < n and closer(items[r], items[l])) r else l;
            if (!closer(items[child], last)) break;
            items[at] = items[child];
            at = child;
        }
        items[at] = last;
    }
    return top;
}

inline fn maxHeapPush(allocator: Allocator, heap: anytype, item: @typeInfo(@TypeOf(heap.items)).pointer.child) Allocator.Error!void {
    try heap.append(allocator, item);
    const items = heap.items;
    var at = items.len - 1;
    while (at > 0) {
        const parent = (at - 1) >> 1;
        if (!closer(items[parent], item)) break;
        items[at] = items[parent];
        at = parent;
    }
    items[at] = item;
}

inline fn maxHeapPop(heap: anytype) ?@typeInfo(@TypeOf(heap.items)).pointer.child {
    const items = heap.items;
    if (items.len == 0) return null;
    const top = items[0];
    const last = items[items.len - 1];
    heap.items.len -= 1;
    const n = heap.items.len;
    if (n > 0) {
        var at: usize = 0;
        while (true) {
            const l = (at << 1) + 1;
            if (l >= n) break;
            const r = l + 1;
            const child = if (r < n and closer(items[l], items[r])) r else l;
            if (!closer(last, items[child])) break;
            items[at] = items[child];
            at = child;
        }
        items[at] = last;
    }
    return top;
}

inline fn maxHeapReplaceTop(items: anytype, item: @typeInfo(@TypeOf(items)).pointer.child) void {
    const n = items.len;
    var at: usize = 0;
    while (true) {
        const l = (at << 1) + 1;
        if (l >= n) break;
        const r = l + 1;
        const child = if (r < n and closer(items[l], items[r])) r else l;
        if (!closer(item, items[child])) break;
        items[at] = items[child];
        at = child;
    }
    items[at] = item;
}

/// Replaces the root (worst element) of a max-heap (`Candidate.orderMax`) with `item`
/// in a single downward sift, avoiding separate `pop()` + `push()`.
inline fn replaceMaxTop(heap: *std.PriorityQueue(Candidate, void, Candidate.orderMax), item: Candidate) void {
    maxHeapReplaceTop(heap.items, item);
}

pub const Builder = struct {
    allocator: Allocator,
    dims: u16,
    metric: Metric,
    quantization: Quantization,
    m: u16,
    m0: u16,
    /// Layer-0 slack capacity (`m0 + 16`): defers `shrinkLayer0` by ~15x during construction,
    /// with a single final shrink pass down to `m0` in `finish()`.
    l0_cap: u16,
    l0_stride: usize,
    ef_construction: u16,
    stride: usize,
    prng: std.Random.DefaultPrng,
    ml: f64,

    node_to_doc: std.ArrayList(u32) = .empty,
    vectors: std.ArrayList(u8) = .empty,
    levels: std.ArrayList(u8) = .empty,
    /// Flat contiguous layer-0 adjacency (`count * (m0 + 1)`), eliminating N heap allocs & pointer chasing.
    layer0: std.ArrayList(u32) = .empty,
    layer0_len: std.ArrayList(u16) = .empty,
    /// Upper-layer adjacency (layers 1..=level), stored only for the ~6% of nodes with `level > 0`.
    upper: std.AutoHashMapUnmanaged(u32, std.ArrayList(std.ArrayList(u32))) = .empty,
    entry_point: u32 = 0,
    max_level: u8 = 0,
    /// When set, vectors are only kept as they are added, and `connect` makes the graph of
    /// them all. It is the same graph. Set before the first vector.
    deferred: bool = false,

    // Reusable visited-stamp table and scratch buffers during construction.
    visited: std.ArrayList(u16) = .empty,
    stamp: u16 = 0,
    scratch: std.ArrayList(Candidate) = .empty,
    selected: std.ArrayList(u32) = .empty,
    pruned: std.ArrayList(u32) = .empty,
    shrink_cands: std.ArrayList(Candidate) = .empty,
    shrink_kept: std.ArrayList(u32) = .empty,
    cand_q: std.ArrayList(Candidate) = .empty,
    res_q: std.ArrayList(Candidate) = .empty,
    /// The same two for binary vectors, packed.
    cand_packed: std.ArrayList(u64) = .empty,
    res_packed: std.ArrayList(u64) = .empty,

    pub fn init(allocator: Allocator, spec: Spec) Builder {
        const m: u16 = std.math.clamp(spec.m, min_hnsw_m, max_hnsw_m);
        const m0: u16 = m * 2;
        const l0_cap: u16 = m0 + 16;
        return .{
            .allocator = allocator,
            .dims = spec.dims,
            .metric = spec.metric,
            .quantization = spec.quantization,
            .m = m,
            .m0 = m0,
            .l0_cap = l0_cap,
            .l0_stride = @as(usize, l0_cap) + 1,
            .ef_construction = std.math.clamp(@max(m0, spec.ef_construction), m0, max_ef_construction),
            .stride = vectorStride(spec.dims, spec.quantization),
            .prng = std.Random.DefaultPrng.init(0x9e3779b97f4a7c15),
            .ml = 1.0 / @log(@as(f64, @floatFromInt(m))),
        };
    }

    pub fn deinit(self: *Builder) void {
        self.node_to_doc.deinit(self.allocator);
        self.vectors.deinit(self.allocator);
        self.levels.deinit(self.allocator);
        self.layer0.deinit(self.allocator);
        self.layer0_len.deinit(self.allocator);
        var it = self.upper.valueIterator();
        while (it.next()) |layers| {
            for (layers.items) |*list| list.deinit(self.allocator);
            layers.deinit(self.allocator);
        }
        self.upper.deinit(self.allocator);
        self.visited.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
        self.selected.deinit(self.allocator);
        self.pruned.deinit(self.allocator);
        self.shrink_cands.deinit(self.allocator);
        self.shrink_kept.deinit(self.allocator);
        self.cand_q.deinit(self.allocator);
        self.res_q.deinit(self.allocator);
        self.cand_packed.deinit(self.allocator);
        self.res_packed.deinit(self.allocator);
    }

    pub fn count(self: *const Builder) u32 {
        return @intCast(self.node_to_doc.items.len);
    }

    inline fn vecAt(self: *const Builder, node: u32) []const u8 {
        const start = @as(usize, node) * self.stride;
        return self.vectors.items[start..][0..self.stride];
    }

    inline fn layer0Slice(self: *const Builder, node: u32) []const u32 {
        const base = @as(usize, node) * self.l0_stride;
        return self.layer0.items[base..][0..self.layer0_len.items[node]];
    }

    inline fn upperSlice(self: *const Builder, node: u32, layer: usize) []const u32 {
        return self.upper.get(node).?.items[layer - 1].items;
    }

    inline fn distNodes(self: *const Builder, a: u32, b: u32) f32 {
        return quantizedDistance(self.vecAt(a), self.vecAt(b), self.dims, self.metric, self.quantization);
    }

    inline fn distQuery(self: *const Builder, q: []const u8, node: u32) f32 {
        return quantizedDistance(q, self.vecAt(node), self.dims, self.metric, self.quantization);
    }

    fn nextStamp(self: *Builder) !u16 {
        const n = self.node_to_doc.items.len;
        if (self.visited.items.len < n) {
            const old = self.visited.items.len;
            try self.visited.resize(self.allocator, n);
            @memset(self.visited.items[old..], 0);
        }
        self.stamp +%= 1;
        if (self.stamp == 0) {
            @memset(self.visited.items, 0);
            self.stamp = 1;
        }
        return self.stamp;
    }

    fn sampleLevel(self: *Builder) u8 {
        const u = @max(1e-9, self.prng.random().float(f64));
        const raw: i64 = @intFromFloat(@floor(-@log(u) * self.ml));
        return @intCast(std.math.clamp(raw, 0, 15));
    }

    /// Inserts a vector for segment document `doc_id`.
    pub fn add(self: *Builder, doc_id: u32, values: []const f32) !void {
        if (values.len != self.dims) return error.DimensionMismatch;
        const a = self.allocator;
        const vec_start = self.vectors.items.len;
        try self.vectors.resize(a, vec_start + self.stride);
        quantize(values, self.metric, self.quantization, self.vectors.items[vec_start..][0..self.stride]);
        errdefer self.vectors.shrinkRetainingCapacity(vec_start);
        try self.insertAppended(doc_id);
    }

    /// Inserts an already-quantized vector payload (of length `self.stride`) directly into
    /// the HNSW graph — used by `merge.zig` to merge vector sections without JSON re-parsing
    /// or re-quantization loss.
    pub fn addRawQuantized(self: *Builder, doc_id: u32, raw_bytes: []const u8) !void {
        if (raw_bytes.len != self.stride) return error.DimensionMismatch;
        const a = self.allocator;
        const vec_start = self.vectors.items.len;
        try self.vectors.appendSlice(a, raw_bytes);
        errdefer self.vectors.shrinkRetainingCapacity(vec_start);
        try self.insertAppended(doc_id);
    }

    /// Makes room for this many vectors in all.
    pub fn reserve(self: *Builder, vectors: usize) !void {
        try self.vectors.ensureTotalCapacityPrecise(self.allocator, vectors * self.stride);
        try self.node_to_doc.ensureTotalCapacityPrecise(self.allocator, vectors);
    }

    fn insertAppended(self: *Builder, doc_id: u32) !void {
        try self.node_to_doc.append(self.allocator, doc_id);
        if (!self.deferred) try self.insertNext();
    }

    /// Makes the graph of the vectors that were added with `deferred`.
    pub fn connect(self: *Builder) !void {
        const n = self.node_to_doc.items.len;
        try self.layer0.ensureTotalCapacityPrecise(self.allocator, n * self.l0_stride);
        try self.layer0_len.ensureTotalCapacityPrecise(self.allocator, n);
        try self.levels.ensureTotalCapacityPrecise(self.allocator, n);
        while (self.levels.items.len < n) try self.insertNext();
        self.deferred = false;
    }

    /// Puts the first vector that is not in the graph yet in it.
    fn insertNext(self: *Builder) !void {
        const a = self.allocator;
        const node_id: u32 = @intCast(self.levels.items.len);
        const level = self.sampleLevel();

        try self.levels.append(a, level);

        try self.layer0.resize(a, (@as(usize, node_id) + 1) * self.l0_stride);
        try self.layer0_len.append(a, 0);
        if (level > 0) {
            var layers: std.ArrayList(std.ArrayList(u32)) = .empty;
            try layers.ensureTotalCapacity(a, level);
            for (0..level) |_| layers.appendAssumeCapacity(.empty);
            try self.upper.put(a, node_id, layers);
        }

        if (node_id == 0) {
            self.entry_point = 0;
            self.max_level = level;
            return;
        }

        const q = self.vecAt(node_id);
        var curr = self.entry_point;
        var curr_dist = self.distQuery(q, curr);

        // Greedy descent from max_level down to level + 1.
        var lc: i32 = self.max_level;
        while (lc > @as(i32, level)) : (lc -= 1) {
            const layer: usize = @intCast(lc);
            var improved = true;
            while (improved) {
                improved = false;
                const nbs = if (layer == 0) self.layer0Slice(curr) else self.upperSlice(curr, layer);
                for (nbs) |nb| {
                    const d = self.distQuery(q, nb);
                    if (d < curr_dist) {
                        curr_dist = d;
                        curr = nb;
                        improved = true;
                    }
                }
            }
        }

        // Insert on layers min(level, max_level) down to 0.
        var top: i32 = @min(@as(i32, level), @as(i32, self.max_level));

        while (top >= 0) : (top -= 1) {
            const layer: usize = @intCast(top);
            self.scratch.clearRetainingCapacity();
            try self.searchLayer(q, curr, self.ef_construction, layer);
            if (self.scratch.items.len > 0) {
                curr = self.scratch.items[0].node;
            }
            const max_m: usize = if (layer == 0) self.m0 else self.m;
            self.selected.clearRetainingCapacity();
            try self.selectNeighborsHeuristic(self.scratch.items, max_m, &self.selected);

            if (layer == 0) {
                // Write node_id's layer-0 neighbors directly into flat buffer.
                const dst = self.layer0.items[@as(usize, node_id) * self.l0_stride ..];
                @memcpy(dst[0..self.selected.items.len], self.selected.items);
                self.layer0_len.items[node_id] = @intCast(self.selected.items.len);

                // Bidirectional links on layer 0: inline append into pre-sized `l0_cap + 1` slot.
                // Defer `shrinkLayer0` until slack capacity `l0_cap` overflows (~15x fewer shrinks).
                for (self.selected.items) |nb| {
                    const nb_base = @as(usize, nb) * self.l0_stride;
                    const nb_len = self.layer0_len.items[nb];
                    self.layer0.items[nb_base + nb_len] = node_id;
                    const new_len = nb_len + 1;
                    self.layer0_len.items[nb] = new_len;
                    if (new_len > self.l0_cap) {
                        try self.shrinkLayer0(nb, max_m);
                    }
                }
            } else {
                try self.upper.getPtr(node_id).?.items[layer - 1].appendSlice(a, self.selected.items);
                for (self.selected.items) |nb| {
                    const nb_list = &self.upper.getPtr(nb).?.items[layer - 1];
                    try nb_list.append(a, node_id);
                    if (nb_list.items.len > max_m) {
                        try self.shrinkUpper(nb, layer, max_m);
                    }
                }
            }
        }

        if (level > self.max_level) {
            self.max_level = level;
            self.entry_point = node_id;
        }
    }

    /// `searchLayer` of the bottom layer for binary vectors.
    fn searchBottomBinary(self: *Builder, q: []const u8, entry: u32, ef: usize) !void {
        const a = self.allocator;
        const mark = try self.nextStamp();
        const visited = self.visited.items;
        const vecs = self.vectors.items;
        const stride = self.stride;
        const candidates = &self.cand_packed;
        const best = &self.res_packed;
        candidates.clearRetainingCapacity();
        best.clearRetainingCapacity();

        visited[entry] = mark;
        const first = packedCandidate(hammingBytes(q, vecs[@as(usize, entry) * stride ..][0..stride]), entry);
        try minHeapPush(a, candidates, first);
        try maxHeapPush(a, best, first);
        while (minHeapPop(candidates)) |c| {
            if (c >> 32 > best.items[0] >> 32 and best.items.len >= ef) break;
            const node: u32 = @truncate(c);
            for (self.layer0.items[@as(usize, node) * self.l0_stride ..][0..self.layer0_len.items[node]]) |nb| {
                if (visited[nb] == mark) continue;
                visited[nb] = mark;
                const d = hammingBytes(q, vecs[@as(usize, nb) * stride ..][0..stride]);
                const one = packedCandidate(d, nb);
                if (best.items.len < ef) {
                    try minHeapPush(a, candidates, one);
                    try maxHeapPush(a, best, one);
                } else if (d < best.items[0] >> 32) {
                    try minHeapPush(a, candidates, one);
                    maxHeapReplaceTop(best.items, one);
                }
            }
        }

        try self.scratch.resize(a, best.items.len);
        var at = best.items.len;
        while (maxHeapPop(best)) |item| {
            at -= 1;
            self.scratch.items[at] = .{ .node = @truncate(item), .dist = @floatFromInt(item >> 32) };
        }
    }

    fn searchLayer(self: *Builder, q: []const u8, entry: u32, ef: usize, layer: usize) !void {
        if (layer == 0 and self.quantization == .binary) return self.searchBottomBinary(q, entry, ef);
        const a = self.allocator;
        const mark = try self.nextStamp();

        self.cand_q.clearRetainingCapacity();
        self.res_q.clearRetainingCapacity();

        self.visited.items[entry] = mark;
        const entry_dist = self.distQuery(q, entry);
        try minHeapPush(a, &self.cand_q, .{ .node = entry, .dist = entry_dist });
        try maxHeapPush(a, &self.res_q, .{ .node = entry, .dist = entry_dist });

        if (layer == 0) {
            const l0 = self.layer0.items;
            const l0_len = self.layer0_len.items;
            const l0_stride = self.l0_stride;
            const visited = self.visited.items;
            const vecs = self.vectors.items;
            const stride = self.stride;
            const dims = self.dims;
            if (self.quantization == .int8) {
                const sa: f32 = @bitCast(std.mem.readInt(u32, q[0..4], .little));
                const na: f32 = @bitCast(std.mem.readInt(u32, q[4..8], .little));
                const qa = q[8..][0..dims];
                const metric = self.metric;
                var unvisited: [64]u32 = undefined;
                while (minHeapPop(&self.cand_q)) |c| {
                    var worst_dist = self.res_q.items[0].dist;
                    if (c.dist > worst_dist and self.res_q.items.len >= ef) break;

                    const base = @as(usize, c.node) * l0_stride;
                    const nbs = l0[base..][0..l0_len[c.node]];
                    var ulen: usize = 0;
                    for (nbs) |nb| {
                        if (visited[nb] == mark) continue;
                        visited[nb] = mark;
                        if (ulen < unvisited.len) {
                            unvisited[ulen] = nb;
                            ulen += 1;
                            @prefetch(vecs.ptr + @as(usize, nb) * stride, .{ .rw = .read, .locality = 1, .cache = .data });
                        } else {
                            const vb = vecs[@as(usize, nb) * stride ..][0..stride];
                            const sb: f32 = @bitCast(std.mem.readInt(u32, vb[0..4], .little));
                            const dot: f32 = @as(f32, @floatFromInt(dotInt8(qa, vb[8..][0..dims]))) * sa * sb;
                            const d: f32 = switch (metric) {
                                .cosine => 1.0 - dot,
                                .dot => -dot,
                                .l2 => @max(0.0, na + @as(f32, @bitCast(std.mem.readInt(u32, vb[4..8], .little))) - 2.0 * dot),
                            };
                            if (self.res_q.items.len < ef) {
                                try minHeapPush(a, &self.cand_q, .{ .node = nb, .dist = d });
                                try maxHeapPush(a, &self.res_q, .{ .node = nb, .dist = d });
                                worst_dist = self.res_q.items[0].dist;
                            } else if (d < worst_dist) {
                                try minHeapPush(a, &self.cand_q, .{ .node = nb, .dist = d });
                                maxHeapReplaceTop(self.res_q.items, .{ .node = nb, .dist = d });
                                worst_dist = self.res_q.items[0].dist;
                            }
                        }
                    }
                    for (unvisited[0..ulen]) |nb| {
                        const vb = vecs[@as(usize, nb) * stride ..][0..stride];
                        const sb: f32 = @bitCast(std.mem.readInt(u32, vb[0..4], .little));
                        const dot: f32 = @as(f32, @floatFromInt(dotInt8(qa, vb[8..][0..dims]))) * sa * sb;
                        const d: f32 = switch (metric) {
                            .cosine => 1.0 - dot,
                            .dot => -dot,
                            .l2 => @max(0.0, na + @as(f32, @bitCast(std.mem.readInt(u32, vb[4..8], .little))) - 2.0 * dot),
                        };
                        if (self.res_q.items.len < ef) {
                            try minHeapPush(a, &self.cand_q, .{ .node = nb, .dist = d });
                            try maxHeapPush(a, &self.res_q, .{ .node = nb, .dist = d });
                            worst_dist = self.res_q.items[0].dist;
                        } else if (d < worst_dist) {
                            try minHeapPush(a, &self.cand_q, .{ .node = nb, .dist = d });
                            maxHeapReplaceTop(self.res_q.items, .{ .node = nb, .dist = d });
                            worst_dist = self.res_q.items[0].dist;
                        }
                    }
                }
            } else {
                while (minHeapPop(&self.cand_q)) |c| {
                    const worst = self.res_q.items[0];
                    if (c.dist > worst.dist and self.res_q.items.len >= ef) break;

                    const base = @as(usize, c.node) * l0_stride;
                    const nbs = l0[base..][0..l0_len[c.node]];
                    for (nbs) |nb| {
                        if (visited[nb] == mark) continue;
                        visited[nb] = mark;
                        const d = quantizedDistance(q, vecs[@as(usize, nb) * stride ..][0..stride], dims, self.metric, self.quantization);
                        if (self.res_q.items.len < ef) {
                            try minHeapPush(a, &self.cand_q, .{ .node = nb, .dist = d });
                            try maxHeapPush(a, &self.res_q, .{ .node = nb, .dist = d });
                        } else if (d < self.res_q.items[0].dist) {
                            try minHeapPush(a, &self.cand_q, .{ .node = nb, .dist = d });
                            maxHeapReplaceTop(self.res_q.items, .{ .node = nb, .dist = d });
                        }
                    }
                }
            }
        } else {
            const visited = self.visited.items;
            while (minHeapPop(&self.cand_q)) |c| {
                const worst = self.res_q.items[0];
                if (c.dist > worst.dist and self.res_q.items.len >= ef) break;

                for (self.upperSlice(c.node, layer)) |nb| {
                    if (visited[nb] == mark) continue;
                    visited[nb] = mark;
                    const d = self.distQuery(q, nb);
                    if (self.res_q.items.len < ef) {
                        try minHeapPush(a, &self.cand_q, .{ .node = nb, .dist = d });
                        try maxHeapPush(a, &self.res_q, .{ .node = nb, .dist = d });
                    } else if (d < self.res_q.items[0].dist) {
                        try minHeapPush(a, &self.cand_q, .{ .node = nb, .dist = d });
                        maxHeapReplaceTop(self.res_q.items, .{ .node = nb, .dist = d });
                    }
                }
            }
        }

        const n = self.res_q.items.len;
        try self.scratch.resize(a, n);
        var idx = n;
        while (maxHeapPop(&self.res_q)) |item| {
            idx -= 1;
            self.scratch.items[idx] = item;
        }
    }

    /// Algorithm 4 (HNSW diversity heuristic): prefer neighbors that are closer to the
    /// target than to any already-selected neighbor, keeping pruned backups to fill `max_m`.
    fn selectNeighborsHeuristic(self: *Builder, sorted_candidates: []const Candidate, max_m: usize, out: *std.ArrayList(u32)) !void {
        const a = self.allocator;
        self.pruned.clearRetainingCapacity();
        const vecs = self.vectors.items;
        const stride = self.stride;
        const dims = self.dims;

        if (self.quantization == .int8) {
            const metric = self.metric;
            var chosen_ptrs: [64][*]const u8 = undefined;
            var chosen_scales: [64]f32 = undefined;
            var chosen_norms: [64]f32 = undefined;
            const use_cache = max_m <= chosen_ptrs.len;
            for (sorted_candidates) |cand| {
                if (out.items.len >= max_m) break;
                const va = vecs[@as(usize, cand.node) * stride ..][0..stride];
                const sa: f32 = @bitCast(std.mem.readInt(u32, va[0..4], .little));
                const na: f32 = @bitCast(std.mem.readInt(u32, va[4..8], .little));
                const qa = va[8..][0..dims];
                var good = true;
                if (use_cache) {
                    const n_chosen = out.items.len;
                    if (metric == .cosine and sa > 0) {
                        const thresh = (1.0 - cand.dist) / sa;
                        for (0..n_chosen) |ci| {
                            const dot_b: f32 = @as(f32, @floatFromInt(dotInt8(qa, chosen_ptrs[ci][0..dims]))) * chosen_scales[ci];
                            if (dot_b > thresh) {
                                good = false;
                                break;
                            }
                        }
                    } else {
                        for (0..n_chosen) |ci| {
                            const dot: f32 = @as(f32, @floatFromInt(dotInt8(qa, chosen_ptrs[ci][0..dims]))) * sa * chosen_scales[ci];
                            const d: f32 = switch (metric) {
                                .cosine => 1.0 - dot,
                                .dot => -dot,
                                .l2 => @max(0.0, na + chosen_norms[ci] - 2.0 * dot),
                            };
                            if (d < cand.dist) {
                                good = false;
                                break;
                            }
                        }
                    }
                } else {
                    for (out.items) |chosen| {
                        const vb = vecs[@as(usize, chosen) * stride ..][0..stride];
                        const sb: f32 = @bitCast(std.mem.readInt(u32, vb[0..4], .little));
                        const dot: f32 = @as(f32, @floatFromInt(dotInt8(qa, vb[8..][0..dims]))) * sa * sb;
                        const d: f32 = switch (metric) {
                            .cosine => 1.0 - dot,
                            .dot => -dot,
                            .l2 => @max(0.0, na + @as(f32, @bitCast(std.mem.readInt(u32, vb[4..8], .little))) - 2.0 * dot),
                        };
                        if (d < cand.dist) {
                            good = false;
                            break;
                        }
                    }
                }
                if (good) {
                    if (use_cache) {
                        const idx = out.items.len;
                        chosen_ptrs[idx] = qa.ptr;
                        chosen_scales[idx] = sa;
                        chosen_norms[idx] = na;
                    }
                    try out.append(a, cand.node);
                } else {
                    try self.pruned.append(a, cand.node);
                }
            }
        } else if (self.quantization == .binary) {
            var chosen_ptrs: [64][*]const u8 = undefined;
            const use_cache = max_m <= chosen_ptrs.len;
            for (sorted_candidates) |cand| {
                if (out.items.len >= max_m) break;
                const va = vecs[@as(usize, cand.node) * stride ..][0..stride];
                var good = true;
                const distance: u32 = @intFromFloat(cand.dist);
                if (use_cache) {
                    const n_chosen = out.items.len;
                    for (0..n_chosen) |ci| {
                        if (hammingBytes(va, chosen_ptrs[ci][0..stride]) < distance) {
                            good = false;
                            break;
                        }
                    }
                } else {
                    for (out.items) |chosen| {
                        const vb = vecs[@as(usize, chosen) * stride ..][0..stride];
                        if (hammingBytes(va, vb) < distance) {
                            good = false;
                            break;
                        }
                    }
                }
                if (good) {
                    if (use_cache) chosen_ptrs[out.items.len] = va.ptr;
                    try out.append(a, cand.node);
                } else {
                    try self.pruned.append(a, cand.node);
                }
            }
        } else {
            for (sorted_candidates) |cand| {
                if (out.items.len >= max_m) break;
                const va = vecs[@as(usize, cand.node) * stride ..][0..stride];
                var good = true;
                for (out.items) |chosen| {
                    const vb = vecs[@as(usize, chosen) * stride ..][0..stride];
                    if (quantizedDistance(va, vb, dims, self.metric, self.quantization) < cand.dist) {
                        good = false;
                        break;
                    }
                }
                if (good) {
                    try out.append(a, cand.node);
                } else {
                    try self.pruned.append(a, cand.node);
                }
            }
        }
        // Keep pruned candidates if we have fewer than max_m.
        for (self.pruned.items) |p| {
            if (out.items.len >= max_m) break;
            try out.append(a, p);
        }
    }

    fn shrinkLayer0(self: *Builder, node: u32, max_m: usize) !void {
        const a = self.allocator;
        const base = @as(usize, node) * self.l0_stride;
        const nbs = self.layer0.items[base..][0..self.layer0_len.items[node]];
        self.shrink_cands.clearRetainingCapacity();
        try self.shrink_cands.ensureTotalCapacity(a, nbs.len);
        const vecs = self.vectors.items;
        const stride = self.stride;
        const dims = self.dims;
        const va = vecs[@as(usize, node) * stride ..][0..stride];
        if (self.quantization == .int8) {
            const sa: f32 = @bitCast(std.mem.readInt(u32, va[0..4], .little));
            const na: f32 = @bitCast(std.mem.readInt(u32, va[4..8], .little));
            const qa = va[8..][0..dims];
            const metric = self.metric;
            for (nbs) |nb| {
                const vb = vecs[@as(usize, nb) * stride ..][0..stride];
                const sb: f32 = @bitCast(std.mem.readInt(u32, vb[0..4], .little));
                const dot: f32 = @as(f32, @floatFromInt(dotInt8(qa, vb[8..][0..dims]))) * sa * sb;
                const d: f32 = switch (metric) {
                    .cosine => 1.0 - dot,
                    .dot => -dot,
                    .l2 => @max(0.0, na + @as(f32, @bitCast(std.mem.readInt(u32, vb[4..8], .little))) - 2.0 * dot),
                };
                self.shrink_cands.appendAssumeCapacity(.{ .node = nb, .dist = d });
            }
        } else if (self.quantization == .binary) {
            for (nbs) |nb| {
                const vb = vecs[@as(usize, nb) * stride ..][0..stride];
                self.shrink_cands.appendAssumeCapacity(.{ .node = nb, .dist = @floatFromInt(hammingBytes(va, vb)) });
            }
        } else {
            for (nbs) |nb| {
                const vb = vecs[@as(usize, nb) * stride ..][0..stride];
                self.shrink_cands.appendAssumeCapacity(.{ .node = nb, .dist = quantizedDistance(va, vb, dims, self.metric, self.quantization) });
            }
        }
        std.sort.pdq(Candidate, self.shrink_cands.items, {}, Candidate.closer);

        self.shrink_kept.clearRetainingCapacity();
        try self.selectNeighborsHeuristic(self.shrink_cands.items, max_m, &self.shrink_kept);
        @memcpy(self.layer0.items[base..][0..self.shrink_kept.items.len], self.shrink_kept.items);
        self.layer0_len.items[node] = @intCast(self.shrink_kept.items.len);
    }

    fn shrinkUpper(self: *Builder, node: u32, layer: usize, max_m: usize) !void {
        const a = self.allocator;
        const list = &self.upper.getPtr(node).?.items[layer - 1];
        self.shrink_cands.clearRetainingCapacity();
        try self.shrink_cands.ensureTotalCapacity(a, list.items.len);
        for (list.items) |nb| {
            self.shrink_cands.appendAssumeCapacity(.{ .node = nb, .dist = self.distNodes(node, nb) });
        }
        std.sort.pdq(Candidate, self.shrink_cands.items, {}, Candidate.closer);

        self.shrink_kept.clearRetainingCapacity();
        try self.selectNeighborsHeuristic(self.shrink_cands.items, max_m, &self.shrink_kept);
        list.clearRetainingCapacity();
        try list.appendSlice(a, self.shrink_kept.items);
    }

    /// Serializes the HNSW graph into a flat, aligned, memory-mappable byte slice.
    pub fn finish(self: *Builder, allocator: Allocator) ![]u8 {
        const len = try self.finishLen();
        var out = std.Io.Writer.Allocating.init(allocator);
        defer out.deinit();
        try out.ensureTotalCapacityPrecise(len);
        try self.finishTo(&out.writer);
        std.debug.assert(out.written().len == len);
        return out.toOwnedSlice();
    }

    /// How many bytes `finishTo` writes. No vector is added after this. Of vectors that were
    /// `deferred` and not connected, what is written has them all and no graph: it is for
    /// `addRawQuantized` to take them from, and not for searching.
    pub fn finishLen(self: *Builder) !usize {
        const n: usize = self.node_to_doc.items.len;
        if (self.deferred) {
            self.levels.clearRetainingCapacity();
            try self.levels.appendNTimes(self.allocator, 0, n);
            return header_len + n * 4 + n * self.stride + std.mem.alignForward(usize, n, 4) + (n + 1) * 4 * 2;
        }
        // Finalize any layer-0 neighbor lists that used slack capacity during construction.
        for (0..n) |i| {
            if (self.layer0_len.items[i] > self.m0) {
                try self.shrinkLayer0(@intCast(i), self.m0);
            }
        }
        var slots: usize = 0;
        var edges: usize = 0;
        for (0..n) |i| {
            const lvl = self.levels.items[i];
            slots += @as(usize, lvl) + 1;
            for (0..@as(usize, lvl) + 1) |layer| edges += self.neighbours(@intCast(i), layer).len;
        }
        return header_len + n * 4 + n * self.stride + std.mem.alignForward(usize, n, 4) + (n + 1) * 4 + (slots + 1) * 4 + edges * 4;
    }

    const header_len = 32;

    /// Writes the index. Call `finishLen` first. Beside the graph it needs no memory: what is
    /// written is gone through twice, the first time for its checksum.
    pub fn finishTo(self: *const Builder, out: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [4096]u8 = undefined;
        var hashing = std.Io.Writer.Hashing(std.hash.Crc32).initHasher(.init(), &buf);
        try self.writeBody(&hashing.writer);
        try hashing.writer.flush();

        // ZVEC0002: adds ef_construction, two reserved bytes and the CRC32 of the body.
        var header: [header_len]u8 = @splat(0);
        header[0..8].* = magic_v2.*;
        std.mem.writeInt(u16, header[8..10], self.dims, .little);
        header[10] = @backingInt(self.metric);
        header[11] = @backingInt(self.quantization);
        std.mem.writeInt(u16, header[12..14], self.m, .little);
        std.mem.writeInt(u16, header[14..16], self.max_level, .little);
        std.mem.writeInt(u32, header[16..20], self.entry_point, .little);
        std.mem.writeInt(u32, header[20..24], self.count(), .little);
        std.mem.writeInt(u16, header[24..26], self.ef_construction, .little);
        std.mem.writeInt(u32, header[28..32], hashing.hasher.final(), .little);
        try out.writeAll(&header);
        try self.writeBody(out);
    }

    fn neighbours(self: *const Builder, node: u32, layer: usize) []const u32 {
        if (self.deferred) return &.{};
        return if (layer == 0) self.layer0Slice(node) else self.upperSlice(node, layer);
    }

    fn writeBody(self: *const Builder, out: *std.Io.Writer) std.Io.Writer.Error!void {
        const n = self.node_to_doc.items.len;
        try out.writeSliceEndian(u32, self.node_to_doc.items, .little);
        try out.writeAll(self.vectors.items);
        try out.writeAll(self.levels.items);
        try out.splatByteAll(0, std.mem.alignForward(usize, n, 4) - n);
        // Where the layers of each node start among all layers, then where the neighbours of
        // each layer start among all neighbours, then those.
        var slot: u32 = 0;
        for (self.levels.items) |lvl| {
            try out.writeInt(u32, slot, .little);
            slot += @as(u32, lvl) + 1;
        }
        try out.writeInt(u32, slot, .little);
        var edge: u32 = 0;
        for (self.levels.items, 0..) |lvl, i| {
            for (0..@as(usize, lvl) + 1) |layer| {
                try out.writeInt(u32, edge, .little);
                edge += @intCast(self.neighbours(@intCast(i), layer).len);
            }
        }
        try out.writeInt(u32, edge, .little);
        for (self.levels.items, 0..) |lvl, i| {
            for (0..@as(usize, lvl) + 1) |layer| try out.writeSliceEndian(u32, self.neighbours(@intCast(i), layer), .little);
        }
    }
};

// ---- Zero-Copy Memory-Mapped HNSW Reader ----

pub const Index = struct {
    data: []const u8,
    dims: u16,
    metric: Metric,
    quantization: Quantization,
    m: u16,
    ef_construction: u16 = 128,
    max_level: u16,
    entry_point: u32,
    count: u32,
    stride: usize,
    off_node_to_doc: usize,
    off_vectors: usize,
    off_levels: usize,
    off_level_offsets: usize,
    off_adj_offsets: usize,
    off_adj_nodes: usize,
    total_slots: u32,
    total_edges: u32,
    /// Of the bytes after the header as they were written; null in the first version, which
    /// had none. See `verify`.
    crc: ?u32,
    /// Every document is below this.
    docs_end: u32,

    /// Reads nothing of the vectors, which are most of an index: only what leads from one to
    /// another is looked at, so that no index, however damaged, is read past its end. `verify`
    /// tells whether it is what was written.
    pub fn open(data: []const u8) Error!Index {
        if (data.len < 24) return error.InvalidVectorIndex;
        const is_v2 = std.mem.eql(u8, data[0..8], magic_v2);
        const is_v1 = !is_v2 and std.mem.eql(u8, data[0..8], magic);
        if (!is_v1 and !is_v2) return error.InvalidVectorIndex;
        const header_len: usize = if (is_v2) 32 else 24;
        if (data.len < header_len) return error.InvalidVectorIndex;

        const dims = std.mem.readInt(u16, data[8..10], .little);
        const metric = std.enums.fromInt(Metric, data[10]) orelse return error.InvalidVectorIndex;
        const quant = std.enums.fromInt(Quantization, data[11]) orelse return error.InvalidVectorIndex;
        const m = std.mem.readInt(u16, data[12..14], .little);
        const max_level = std.mem.readInt(u16, data[14..16], .little);
        const entry_point = std.mem.readInt(u32, data[16..20], .little);
        const n = std.mem.readInt(u32, data[20..24], .little);
        const ef_construction: u16 = if (is_v2) std.mem.readInt(u16, data[24..26], .little) else 128;
        if (dims == 0 or dims > max_dims or m < min_hnsw_m or m > max_hnsw_m or max_level > 32) return error.InvalidVectorIndex;
        if (n > 0 and entry_point >= n) return error.InvalidVectorIndex;

        const stride = vectorStride(dims, quant);
        const n_usize: usize = @intCast(n);
        const off_node_to_doc: usize = header_len;
        const off_vectors = std.math.add(usize, off_node_to_doc, std.math.mul(usize, n_usize, 4) catch return error.InvalidVectorIndex) catch return error.InvalidVectorIndex;
        const off_levels = std.math.add(usize, off_vectors, std.math.mul(usize, n_usize, stride) catch return error.InvalidVectorIndex) catch return error.InvalidVectorIndex;
        const aligned_n = std.mem.alignForward(usize, n_usize, 4);
        const off_level_offsets = std.math.add(usize, off_levels, aligned_n) catch return error.InvalidVectorIndex;
        const off_adj_offsets = std.math.add(usize, off_level_offsets, std.math.mul(usize, n_usize + 1, 4) catch return error.InvalidVectorIndex) catch return error.InvalidVectorIndex;
        if (off_adj_offsets > data.len) return error.InvalidVectorIndex;

        const total_slots = std.mem.readInt(u32, data[off_level_offsets + n_usize * 4 ..][0..4], .little);
        const off_adj_nodes = std.math.add(usize, off_adj_offsets, std.math.mul(usize, @as(usize, total_slots) + 1, 4) catch return error.InvalidVectorIndex) catch return error.InvalidVectorIndex;
        if (off_adj_nodes > data.len) return error.InvalidVectorIndex;

        const total_edges = std.mem.readInt(u32, data[off_adj_offsets + @as(usize, total_slots) * 4 ..][0..4], .little);
        const expected_end = std.math.add(usize, off_adj_nodes, std.math.mul(usize, @as(usize, total_edges), 4) catch return error.InvalidVectorIndex) catch return error.InvalidVectorIndex;
        if (expected_end != data.len) return error.InvalidVectorIndex;

        const level_of = data[off_levels..][0..n_usize];
        const docs_end = checkGraph(
            data[off_node_to_doc..][0 .. n_usize * 4],
            level_of,
            data[off_level_offsets..][0 .. (n_usize + 1) * 4],
            data[off_adj_offsets..][0 .. (@as(usize, total_slots) + 1) * 4],
            data[off_adj_nodes..],
            n,
            max_level,
        ) orelse return error.InvalidVectorIndex;
        // The search goes down from the top at this one.
        if (n > 0 and level_of[entry_point] != max_level) return error.InvalidVectorIndex;

        return .{
            .data = data,
            .dims = dims,
            .metric = metric,
            .quantization = quant,
            .m = m,
            .ef_construction = if (ef_construction >= m) ef_construction else @max(m * 2, 128),
            .max_level = max_level,
            .entry_point = entry_point,
            .count = n,
            .stride = stride,
            .off_node_to_doc = off_node_to_doc,
            .off_vectors = off_vectors,
            .off_levels = off_levels,
            .off_level_offsets = off_level_offsets,
            .off_adj_offsets = off_adj_offsets,
            .off_adj_nodes = off_adj_nodes,
            .total_slots = total_slots,
            .total_edges = total_edges,
            .crc = if (is_v2) std.mem.readInt(u32, data[28..32], .little) else null,
            .docs_end = docs_end,
        };
    }

    /// Reads all of it: whether it is what was written, or null when that is not known.
    pub fn verify(self: *const Index) ?bool {
        return std.hash.Crc32.hash(self.data[self.off_node_to_doc..]) == (self.crc orelse return null);
    }

    /// Whether the tables of the graph lead nowhere but to one another. Gives the number after
    /// the last document's, or null when they do not.
    fn checkGraph(docs: []const u8, level_of: []const u8, slots: []const u8, starts: []const u8, edges: []const u8, n: u32, max_level: u16) ?u32 {
        const at = struct {
            inline fn at(bytes: []const u8, index: usize) u32 {
                return std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little);
            }
        }.at;
        // Without a branch in them, these are done many at a time.
        var last_doc: u32 = 0;
        for (0..docs.len / 4) |node| last_doc = @max(last_doc, at(docs, node));
        if (last_doc == std.math.maxInt(u32)) return null;

        const total_edges = edges.len / 4;
        var bad: u32 = 0;
        for (0..total_edges) |edge| bad |= @intFromBool(at(edges, edge) >= n);
        if (bad != 0) return null;

        const total_slots = starts.len / 4 - 1;
        if (at(starts, 0) != 0 or at(starts, total_slots) != total_edges) return null;
        for (1..total_slots + 1) |slot| bad |= @intFromBool(at(starts, slot) < at(starts, slot - 1));
        if (bad != 0) return null;

        var slot: u32 = 0;
        for (level_of, 0..) |level, node| {
            if (at(slots, node) != slot or level > max_level) return null;
            // A neighbour on a layer has to be on it itself.
            for (1..@as(usize, level) + 1) |layer| {
                if (slot + layer >= total_slots) return null;
                for (at(starts, slot + layer)..at(starts, slot + layer + 1)) |edge| {
                    if (level_of[at(edges, edge)] < layer) return null;
                }
            }
            slot += @as(u32, level) + 1;
            if (slot > total_slots) return null;
        }
        if (slot != total_slots or at(slots, level_of.len) != slot) return null;
        return if (n > 0) last_doc + 1 else 0;
    }

    inline fn readU32(self: *const Index, byte_offset: usize) u32 {
        return std.mem.readInt(u32, self.data[byte_offset..][0..4], .little);
    }

    pub inline fn docOf(self: *const Index, node: u32) u32 {
        return self.readU32(self.off_node_to_doc + @as(usize, node) * 4);
    }

    pub inline fn vecAt(self: *const Index, node: u32) []const u8 {
        return self.data[self.off_vectors + @as(usize, node) * self.stride ..][0..self.stride];
    }

    const PreparedQuery = struct {
        f32_vec: []const f32,
        norm_sq: f32,
        bin_bytes: []const u8,
    };

    fn prepareQuery(self: *const Index, arena: Allocator, query: []const f32, stack_f32: *[256]f32, stack_bin: *[64]u8) Allocator.Error!PreparedQuery {
        if (self.quantization == .binary) {
            const q_buf = if (self.stride <= stack_bin.len) stack_bin[0..self.stride] else try arena.alloc(u8, self.stride);
            quantize(query, self.metric, .binary, q_buf);
            return .{ .f32_vec = query, .norm_sq = 0, .bin_bytes = q_buf };
        }
        // Sanitize NaN/±Inf and compute norm in f64 with max_abs scaling so extreme floats
        // never overflow to Inf or underflow to 0 and poison heap ordering.
        var max_abs: f32 = 0.0;
        var has_non_finite = false;
        for (query) |v| {
            if (!std.math.isFinite(v)) {
                has_non_finite = true;
                continue;
            }
            const a = @abs(v);
            if (a > max_abs) max_abs = a;
        }
        if (max_abs == 0.0) {
            if (has_non_finite) {
                const zeroed = if (query.len <= stack_f32.len) stack_f32[0..query.len] else try arena.alloc(f32, query.len);
                @memset(zeroed, 0.0);
                return .{ .f32_vec = zeroed, .norm_sq = 0.0, .bin_bytes = &.{} };
            }
            return .{ .f32_vec = query, .norm_sq = 0.0, .bin_bytes = &.{} };
        }
        const inv_max: f64 = 1.0 / @as(f64, max_abs);
        var scaled_norm_sq: f64 = 0.0;
        for (query) |v| {
            if (!std.math.isFinite(v)) continue;
            const sv = @as(f64, v) * inv_max;
            scaled_norm_sq += sv * sv;
        }
        const norm_f64 = @sqrt(scaled_norm_sq) * @as(f64, max_abs);
        const norm_sq_f64 = norm_f64 * norm_f64;
        const norm_sq: f32 = if (norm_sq_f64 > std.math.floatMax(f32)) std.math.floatMax(f32) else @floatCast(norm_sq_f64);

        if (self.metric == .cosine and norm_f64 > 0.0) {
            const inv_norm: f64 = 1.0 / norm_f64;
            const normed = if (query.len <= stack_f32.len) stack_f32[0..query.len] else try arena.alloc(f32, query.len);
            for (query, normed) |v, *dst| {
                dst.* = if (std.math.isFinite(v)) @floatCast(@as(f64, v) * inv_norm) else 0.0;
            }
            return .{ .f32_vec = normed, .norm_sq = 1.0, .bin_bytes = &.{} };
        }
        if (has_non_finite) {
            const clean = if (query.len <= stack_f32.len) stack_f32[0..query.len] else try arena.alloc(f32, query.len);
            for (query, clean) |v, *dst| dst.* = if (std.math.isFinite(v)) v else 0.0;
            return .{ .f32_vec = clean, .norm_sq = norm_sq, .bin_bytes = &.{} };
        }
        return .{ .f32_vec = query, .norm_sq = norm_sq, .bin_bytes = &.{} };
    }

    inline fn distPrepared(self: *const Index, pq: PreparedQuery, node: u32) f32 {
        return switch (self.quantization) {
            .int8 => asymmetricDistanceInt8(pq.f32_vec, pq.norm_sq, self.vecAt(node), self.dims, self.metric),
            .binary => @floatFromInt(hammingBytes(pq.bin_bytes, self.vecAt(node))),
            .f16 => asymmetricDistanceF16(pq.f32_vec, pq.norm_sq, self.vecAt(node), self.dims, self.metric),
            .f32 => asymmetricDistanceF32(pq.f32_vec, pq.norm_sq, self.vecAt(node), self.dims, self.metric),
            .sq4 => asymmetricDistanceSq4(pq.f32_vec, self.vecAt(node), self.dims, self.metric),
        };
    }

    inline fn neighborSlice(self: *const Index, node: u32, layer: usize) struct { start: u32, len: u32 } {
        const slot = self.readU32(self.off_level_offsets + @as(usize, node) * 4) + @as(u32, @intCast(layer));
        const start = self.readU32(self.off_adj_offsets + @as(usize, slot) * 4);
        const end = self.readU32(self.off_adj_offsets + (@as(usize, slot) + 1) * 4);
        return .{ .start = start, .len = end - start };
    }

    inline fn neighborAt(self: *const Index, idx: u32) u32 {
        return self.readU32(self.off_adj_nodes + @as(usize, idx) * 4);
    }

    /// Searches for the `k` nearest documents matching `options.allow`.
    pub fn search(self: *const Index, arena: Allocator, query: []const f32, most: usize, options: SearchOptions) (Error || Allocator.Error)![]Hit {
        if (query.len != self.dims) return error.DimensionMismatch;
        // There are no more than that, whatever is asked for.
        const k: usize = @min(most, self.count);
        if (k == 0) return &.{};

        var stack_f32: [256]f32 = undefined;
        var stack_bin: [64]u8 = undefined;
        const pq = try self.prepareQuery(arena, query, &stack_f32, &stack_bin);

        // For very small indexes, an exact SIMD scan is both faster and 100% recall.
        const ef: usize = @min(@max(options.ef, k), self.count);
        if (self.count <= ef * 2) {
            return self.exactScanPrepared(arena, pq, k, options.allow, options.max_distance, options.stop);
        }
        // Selectivity-aware filtered HNSW: sample 32 evenly spaced nodes in O(1). If < 6%
        // pass the filter, go straight to exact SIMD scan instead of paying HNSW + fallback.
        if (options.allow != null and options.fallback_scan and self.count > 256) {
            const step = self.count / 32;
            var passed: usize = 0;
            var s_node: u32 = 0;
            for (0..32) |_| {
                if (Allow.ok(options.allow, self.docOf(s_node))) passed += 1;
                s_node += step;
            }
            if (passed < 2) {
                return self.exactScanPrepared(arena, pq, k, options.allow, options.max_distance, options.stop);
            }
        }

        // Greedy descent from max_level down to 1.
        var curr = self.entry_point;
        var curr_dist = self.distPrepared(pq, curr);
        var lc: i32 = self.max_level;
        while (lc > 0) : (lc -= 1) {
            const layer: usize = @intCast(lc);
            var improved = true;
            while (improved) {
                improved = false;
                const slice = self.neighborSlice(curr, layer);
                for (0..slice.len) |j| {
                    const nb = self.neighborAt(slice.start + @as(u32, @intCast(j)));
                    const d = self.distPrepared(pq, nb);
                    if (d < curr_dist) {
                        curr_dist = d;
                        curr = nb;
                        improved = true;
                    }
                }
            }
        }

        const bitset_words = (@as(usize, self.count) + 63) / 64;
        var stack_visited: [256]u64 = undefined;
        const visited = if (bitset_words <= stack_visited.len)
            stack_visited[0..bitset_words]
        else
            try arena.alloc(u64, bitset_words);
        @memset(visited, 0);

        const effective_ef = if (options.allow != null) @max(ef * 2, k * 4) else ef;
        var candidates: std.ArrayList(Candidate) = .empty;
        var beam: std.ArrayList(Candidate) = .empty;
        try candidates.ensureTotalCapacity(arena, effective_ef * 2);
        try beam.ensureTotalCapacity(arena, effective_ef + 1);

        visited[curr / 64] |= @as(u64, 1) << @intCast(curr % 64);
        try minHeapPush(arena, &candidates, .{ .node = curr, .dist = curr_dist });
        try maxHeapPush(arena, &beam, .{ .node = curr, .dist = curr_dist });

        if (options.allow == null) {
            // Unfiltered fast path: inline heaps, unvisited-only batch prefetch, and
            // SDOT int8 traversal + asymmetric f32 beam rerank on ARMv8.2+ dotprod CPUs.
            const data = self.data;
            const off_vecs = self.off_vectors;
            const stride = self.stride;
            var unvisited: [64]u32 = undefined;
            if (self.quantization == .int8) {
                const q_vec = pq.f32_vec;
                const q_norm_sq = pq.norm_sq;
                const dims = self.dims;
                const metric = self.metric;
                if (useSymmetricInt8Traversal()) {
                    var stack_q8: [8 + 256]u8 = undefined;
                    const q8 = if (stride <= stack_q8.len) stack_q8[0..stride] else try arena.alloc(u8, stride);
                    quantize(query, metric, .int8, q8);
                    const sa: f32 = @bitCast(std.mem.readInt(u32, q8[0..4], .little));
                    const na: f32 = @bitCast(std.mem.readInt(u32, q8[4..8], .little));
                    const qa = q8[8..][0..dims];
                    // Re-seed entry distance in quantized int8 space for consistent traversal.
                    const entry_vb = data[off_vecs + @as(usize, curr) * stride ..][0..stride];
                    const entry_sb: f32 = @bitCast(std.mem.readInt(u32, entry_vb[0..4], .little));
                    const entry_dot: f32 = @as(f32, @floatFromInt(dotInt8(qa, entry_vb[8..][0..dims]))) * sa * entry_sb;
                    const entry_qd: f32 = switch (metric) {
                        .cosine => 1.0 - entry_dot,
                        .dot => -entry_dot,
                        .l2 => @max(0.0, na + @as(f32, @bitCast(std.mem.readInt(u32, entry_vb[4..8], .little))) - 2.0 * entry_dot),
                    };
                    candidates.items[0].dist = entry_qd;
                    beam.items[0].dist = entry_qd;

                    while (minHeapPop(&candidates)) |c| {
                        if (options.stop) |s| if (s.now()) break;
                        var worst_dist = beam.items[0].dist;
                        if (beam.items.len >= effective_ef and c.dist > worst_dist) break;
                        const slice = self.neighborSlice(c.node, 0);
                        var ulen: usize = 0;
                        var j: u32 = 0;
                        while (j < slice.len) : (j += 1) {
                            const nb = self.neighborAt(slice.start + j);
                            const w = nb / 64;
                            const bit = @as(u64, 1) << @intCast(nb % 64);
                            if (visited[w] & bit != 0) continue;
                            visited[w] |= bit;
                            if (ulen < unvisited.len) {
                                unvisited[ulen] = nb;
                                ulen += 1;
                                prefetchVec(data.ptr + off_vecs + @as(usize, nb) * stride, stride);
                            } else {
                                const vb = data[off_vecs + @as(usize, nb) * stride ..][0..stride];
                                const sb: f32 = @bitCast(std.mem.readInt(u32, vb[0..4], .little));
                                const dot: f32 = @as(f32, @floatFromInt(dotInt8(qa, vb[8..][0..dims]))) * sa * sb;
                                const d: f32 = switch (metric) {
                                    .cosine => 1.0 - dot,
                                    .dot => -dot,
                                    .l2 => @max(0.0, na + @as(f32, @bitCast(std.mem.readInt(u32, vb[4..8], .little))) - 2.0 * dot),
                                };
                                if (beam.items.len < effective_ef) {
                                    try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                                    try maxHeapPush(arena, &beam, .{ .node = nb, .dist = d });
                                    worst_dist = beam.items[0].dist;
                                } else if (d < worst_dist) {
                                    try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                                    maxHeapReplaceTop(beam.items, .{ .node = nb, .dist = d });
                                    worst_dist = beam.items[0].dist;
                                }
                            }
                        }
                        // 4-way batched neighbor scoring: loads `qa` once per 4 neighbors.
                        var ui: usize = 0;
                        while (ui + 4 <= ulen) : (ui += 4) {
                            const nb0 = unvisited[ui];
                            const nb1 = unvisited[ui + 1];
                            const nb2 = unvisited[ui + 2];
                            const nb3 = unvisited[ui + 3];
                            const vb0 = data[off_vecs + @as(usize, nb0) * stride ..][0..stride];
                            const vb1 = data[off_vecs + @as(usize, nb1) * stride ..][0..stride];
                            const vb2 = data[off_vecs + @as(usize, nb2) * stride ..][0..stride];
                            const vb3 = data[off_vecs + @as(usize, nb3) * stride ..][0..stride];
                            const dots = dotInt8x4(qa, vb0[8..][0..dims], vb1[8..][0..dims], vb2[8..][0..dims], vb3[8..][0..dims]);
                            const nbs = [4]u32{ nb0, nb1, nb2, nb3 };
                            const vbs = [4][]const u8{ vb0, vb1, vb2, vb3 };
                            inline for (0..4) |lane| {
                                const nb = nbs[lane];
                                const vb = vbs[lane];
                                const sb: f32 = @bitCast(std.mem.readInt(u32, vb[0..4], .little));
                                const dot: f32 = @as(f32, @floatFromInt(dots[lane])) * sa * sb;
                                const d: f32 = switch (metric) {
                                    .cosine => 1.0 - dot,
                                    .dot => -dot,
                                    .l2 => @max(0.0, na + @as(f32, @bitCast(std.mem.readInt(u32, vb[4..8], .little))) - 2.0 * dot),
                                };
                                if (beam.items.len < effective_ef) {
                                    try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                                    try maxHeapPush(arena, &beam, .{ .node = nb, .dist = d });
                                    worst_dist = beam.items[0].dist;
                                } else if (d < worst_dist) {
                                    try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                                    maxHeapReplaceTop(beam.items, .{ .node = nb, .dist = d });
                                    worst_dist = beam.items[0].dist;
                                }
                            }
                        }
                        while (ui < ulen) : (ui += 1) {
                            const nb = unvisited[ui];
                            const vb = data[off_vecs + @as(usize, nb) * stride ..][0..stride];
                            const sb: f32 = @bitCast(std.mem.readInt(u32, vb[0..4], .little));
                            const dot: f32 = @as(f32, @floatFromInt(dotInt8(qa, vb[8..][0..dims]))) * sa * sb;
                            const d: f32 = switch (metric) {
                                .cosine => 1.0 - dot,
                                .dot => -dot,
                                .l2 => @max(0.0, na + @as(f32, @bitCast(std.mem.readInt(u32, vb[4..8], .little))) - 2.0 * dot),
                            };
                            if (beam.items.len < effective_ef) {
                                try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                                try maxHeapPush(arena, &beam, .{ .node = nb, .dist = d });
                                worst_dist = beam.items[0].dist;
                            } else if (d < worst_dist) {
                                try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                                maxHeapReplaceTop(beam.items, .{ .node = nb, .dist = d });
                                worst_dist = beam.items[0].dist;
                            }
                        }
                    }
                    // Trim beam to top rerank_n before asymmetric f32 rerank (3x fewer f32 dot products).
                    const rerank_n = @max(k * 3, 32);
                    while (beam.items.len > rerank_n) _ = maxHeapPop(&beam);
                    for (beam.items) |*item| {
                        item.dist = asymmetricDistanceInt8(q_vec, q_norm_sq, data[off_vecs + @as(usize, item.node) * stride ..][0..stride], dims, metric);
                    }
                    std.sort.pdq(Candidate, beam.items, {}, Candidate.closer);
                    var take = @min(k, beam.items.len);
                    if (options.max_distance) |md| {
                        var keep: usize = 0;
                        while (keep < take and beam.items[keep].dist <= md) : (keep += 1) {}
                        take = keep;
                    }
                    const out = try arena.alloc(Hit, take);
                    for (beam.items[0..take], out) |item, *slot| {
                        slot.* = .{ .doc = self.docOf(item.node), .distance = item.dist };
                    }
                    return out;
                }
                while (minHeapPop(&candidates)) |c| {
                    if (options.stop) |s| if (s.now()) break;
                    var worst_dist = beam.items[0].dist;
                    if (beam.items.len >= effective_ef and c.dist > worst_dist) break;
                    const slice = self.neighborSlice(c.node, 0);
                    var ulen: usize = 0;
                    var j: u32 = 0;
                    while (j < slice.len) : (j += 1) {
                        const nb = self.neighborAt(slice.start + j);
                        const w = nb / 64;
                        const bit = @as(u64, 1) << @intCast(nb % 64);
                        if (visited[w] & bit != 0) continue;
                        visited[w] |= bit;
                        if (ulen < unvisited.len) {
                            unvisited[ulen] = nb;
                            ulen += 1;
                            @prefetch(data.ptr + off_vecs + @as(usize, nb) * stride, .{ .rw = .read, .locality = 1, .cache = .data });
                        } else {
                            const d = asymmetricDistanceInt8(q_vec, q_norm_sq, data[off_vecs + @as(usize, nb) * stride ..][0..stride], dims, metric);
                            if (beam.items.len < effective_ef) {
                                try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                                try maxHeapPush(arena, &beam, .{ .node = nb, .dist = d });
                                worst_dist = beam.items[0].dist;
                            } else if (d < worst_dist) {
                                try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                                maxHeapReplaceTop(beam.items, .{ .node = nb, .dist = d });
                                worst_dist = beam.items[0].dist;
                            }
                        }
                    }
                    for (unvisited[0..ulen]) |nb| {
                        const d = asymmetricDistanceInt8(q_vec, q_norm_sq, data[off_vecs + @as(usize, nb) * stride ..][0..stride], dims, metric);
                        if (beam.items.len < effective_ef) {
                            try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                            try maxHeapPush(arena, &beam, .{ .node = nb, .dist = d });
                            worst_dist = beam.items[0].dist;
                        } else if (d < worst_dist) {
                            try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                            maxHeapReplaceTop(beam.items, .{ .node = nb, .dist = d });
                            worst_dist = beam.items[0].dist;
                        }
                    }
                }
            } else if (self.quantization == .binary) {
                const q_bin = pq.bin_bytes;
                var next: std.ArrayList(u64) = .empty;
                var best: std.ArrayList(u64) = .empty;
                try next.ensureTotalCapacity(arena, effective_ef * 2);
                try best.ensureTotalCapacity(arena, effective_ef + 1);
                const first = packedCandidate(@intFromFloat(curr_dist), curr);
                try minHeapPush(arena, &next, first);
                try maxHeapPush(arena, &best, first);
                while (minHeapPop(&next)) |c| {
                    if (options.stop) |s| if (s.now()) break;
                    if (best.items.len >= effective_ef and c >> 32 > best.items[0] >> 32) break;
                    const slice = self.neighborSlice(@truncate(c), 0);
                    for (0..slice.len) |j| {
                        const nb = self.neighborAt(slice.start + @as(u32, @intCast(j)));
                        const bit = @as(u64, 1) << @intCast(nb % 64);
                        if (visited[nb / 64] & bit != 0) continue;
                        visited[nb / 64] |= bit;
                        const d = hammingBytes(q_bin, data[off_vecs + @as(usize, nb) * stride ..][0..stride]);
                        const one = packedCandidate(d, nb);
                        if (best.items.len < effective_ef) {
                            try minHeapPush(arena, &next, one);
                            try maxHeapPush(arena, &best, one);
                        } else if (d < best.items[0] >> 32) {
                            try minHeapPush(arena, &next, one);
                            maxHeapReplaceTop(best.items, one);
                        }
                    }
                }
                beam.clearRetainingCapacity();
                for (best.items) |item| try maxHeapPush(arena, &beam, .{ .node = @truncate(item), .dist = @floatFromInt(item >> 32) });
            } else {
                while (minHeapPop(&candidates)) |c| {
                    if (options.stop) |s| if (s.now()) break;
                    var worst_dist = beam.items[0].dist;
                    if (beam.items.len >= effective_ef and c.dist > worst_dist) break;
                    const slice = self.neighborSlice(c.node, 0);
                    var ulen: usize = 0;
                    var j: u32 = 0;
                    while (j < slice.len) : (j += 1) {
                        const nb = self.neighborAt(slice.start + j);
                        const w = nb / 64;
                        const bit = @as(u64, 1) << @intCast(nb % 64);
                        if (visited[w] & bit != 0) continue;
                        visited[w] |= bit;
                        if (ulen < unvisited.len) {
                            unvisited[ulen] = nb;
                            ulen += 1;
                            @prefetch(data.ptr + off_vecs + @as(usize, nb) * stride, .{ .rw = .read, .locality = 1, .cache = .data });
                        } else {
                            const d = self.distPrepared(pq, nb);
                            if (beam.items.len < effective_ef) {
                                try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                                try maxHeapPush(arena, &beam, .{ .node = nb, .dist = d });
                                worst_dist = beam.items[0].dist;
                            } else if (d < worst_dist) {
                                try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                                maxHeapReplaceTop(beam.items, .{ .node = nb, .dist = d });
                                worst_dist = beam.items[0].dist;
                            }
                        }
                    }
                    for (unvisited[0..ulen]) |nb| {
                        const d = self.distPrepared(pq, nb);
                        if (beam.items.len < effective_ef) {
                            try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                            try maxHeapPush(arena, &beam, .{ .node = nb, .dist = d });
                            worst_dist = beam.items[0].dist;
                        } else if (d < worst_dist) {
                            try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                            maxHeapReplaceTop(beam.items, .{ .node = nb, .dist = d });
                            worst_dist = beam.items[0].dist;
                        }
                    }
                }
            }
            while (beam.items.len > k) _ = maxHeapPop(&beam);
            if (options.max_distance) |md| {
                while (beam.items.len > 0 and beam.items[0].dist > md) _ = maxHeapPop(&beam);
            }
            const out = try arena.alloc(Hit, beam.items.len);
            var i = out.len;
            while (maxHeapPop(&beam)) |item| {
                i -= 1;
                out[i] = .{ .doc = self.docOf(item.node), .distance = item.dist };
            }
            return out;
        }

        // Filtered path with reachable expansion budget guard + unvisited batch prefetch + symmetric int8 traversal.
        var allowed_hits: std.ArrayList(Candidate) = .empty;
        const use_sym_int8 = self.quantization == .int8 and useSymmetricInt8Traversal();
        const rerank_k = if (use_sym_int8) @max(k * 2, 16) else k;
        try allowed_hits.ensureTotalCapacity(arena, rerank_k + 1);
        const data = self.data;
        const off_vecs = self.off_vectors;
        const stride = self.stride;
        var unvisited: [64]u32 = undefined;

        if (use_sym_int8) {
            if (self.quantization == .int8) {
                const dims = self.dims;
                const metric = self.metric;
                var stack_q8: [8 + 256]u8 = undefined;
                const q8 = if (stride <= stack_q8.len) stack_q8[0..stride] else try arena.alloc(u8, stride);
                quantize(query, metric, .int8, q8);
                const sa: f32 = @bitCast(std.mem.readInt(u32, q8[0..4], .little));
                const na: f32 = @bitCast(std.mem.readInt(u32, q8[4..8], .little));
                const qa = q8[8..][0..dims];
                const entry_vb = data[off_vecs + @as(usize, curr) * stride ..][0..stride];
                const entry_sb: f32 = @bitCast(std.mem.readInt(u32, entry_vb[0..4], .little));
                const entry_dot: f32 = @as(f32, @floatFromInt(dotInt8(qa, entry_vb[8..][0..dims]))) * sa * entry_sb;
                const entry_qd: f32 = switch (metric) {
                    .cosine => 1.0 - entry_dot,
                    .dot => -entry_dot,
                    .l2 => @max(0.0, na + @as(f32, @bitCast(std.mem.readInt(u32, entry_vb[4..8], .little))) - 2.0 * entry_dot),
                };
                candidates.items[0].dist = entry_qd;
                beam.items[0].dist = entry_qd;
                if (Allow.ok(options.allow, self.docOf(curr))) {
                    try maxHeapPush(arena, &allowed_hits, .{ .node = curr, .dist = entry_qd });
                }

                var expansions: usize = 0;
                const max_expansions = effective_ef * 4;
                while (minHeapPop(&candidates)) |c| {
                    if (options.stop) |s| if (s.now()) break;
                    const have_enough = allowed_hits.items.len >= rerank_k;
                    const target_ef = if (have_enough) ef else effective_ef;
                    if (have_enough and beam.items.len > ef) {
                        while (beam.items.len > ef) _ = maxHeapPop(&beam);
                    }
                    if (beam.items.len >= target_ef and c.dist > beam.items[0].dist) {
                        if (expansions >= max_expansions) break;
                        if (have_enough and c.dist > allowed_hits.items[0].dist) break;
                    }
                    expansions += 1;

                    const slice = self.neighborSlice(c.node, 0);
                    var ulen: usize = 0;
                    var j: u32 = 0;
                    while (j < slice.len) : (j += 1) {
                        const nb = self.neighborAt(slice.start + j);
                        const w = nb / 64;
                        const bit = @as(u64, 1) << @intCast(nb % 64);
                        if (visited[w] & bit != 0) continue;
                        visited[w] |= bit;
                        if (ulen < unvisited.len) {
                            unvisited[ulen] = nb;
                            ulen += 1;
                            @prefetch(data.ptr + off_vecs + @as(usize, nb) * stride, .{ .rw = .read, .locality = 1, .cache = .data });
                        } else {
                            const vb = data[off_vecs + @as(usize, nb) * stride ..][0..stride];
                            const sb: f32 = @bitCast(std.mem.readInt(u32, vb[0..4], .little));
                            const dot: f32 = @as(f32, @floatFromInt(dotInt8(qa, vb[8..][0..dims]))) * sa * sb;
                            const d: f32 = switch (metric) {
                                .cosine => 1.0 - dot,
                                .dot => -dot,
                                .l2 => @max(0.0, na + @as(f32, @bitCast(std.mem.readInt(u32, vb[4..8], .little))) - 2.0 * dot),
                            };
                            if (beam.items.len < target_ef) {
                                try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                                try maxHeapPush(arena, &beam, .{ .node = nb, .dist = d });
                            } else if (d < beam.items[0].dist) {
                                try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                                maxHeapReplaceTop(beam.items, .{ .node = nb, .dist = d });
                            }
                            if (allowed_hits.items.len < rerank_k) {
                                if (Allow.ok(options.allow, self.docOf(nb))) {
                                    try maxHeapPush(arena, &allowed_hits, .{ .node = nb, .dist = d });
                                }
                            } else if (d < allowed_hits.items[0].dist) {
                                if (Allow.ok(options.allow, self.docOf(nb))) {
                                    maxHeapReplaceTop(allowed_hits.items, .{ .node = nb, .dist = d });
                                }
                            }
                        }
                    }
                    for (unvisited[0..ulen]) |nb| {
                        const vb = data[off_vecs + @as(usize, nb) * stride ..][0..stride];
                        const sb: f32 = @bitCast(std.mem.readInt(u32, vb[0..4], .little));
                        const dot: f32 = @as(f32, @floatFromInt(dotInt8(qa, vb[8..][0..dims]))) * sa * sb;
                        const d: f32 = switch (metric) {
                            .cosine => 1.0 - dot,
                            .dot => -dot,
                            .l2 => @max(0.0, na + @as(f32, @bitCast(std.mem.readInt(u32, vb[4..8], .little))) - 2.0 * dot),
                        };
                        if (beam.items.len < target_ef) {
                            try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                            try maxHeapPush(arena, &beam, .{ .node = nb, .dist = d });
                        } else if (d < beam.items[0].dist) {
                            try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                            maxHeapReplaceTop(beam.items, .{ .node = nb, .dist = d });
                        }
                        if (allowed_hits.items.len < rerank_k) {
                            if (Allow.ok(options.allow, self.docOf(nb))) {
                                try maxHeapPush(arena, &allowed_hits, .{ .node = nb, .dist = d });
                            }
                        } else if (d < allowed_hits.items[0].dist) {
                            if (Allow.ok(options.allow, self.docOf(nb))) {
                                maxHeapReplaceTop(allowed_hits.items, .{ .node = nb, .dist = d });
                            }
                        }
                    }
                }
                const stopped = if (options.stop) |s| s.hit else false;
                for (allowed_hits.items) |*item| {
                    item.dist = asymmetricDistanceInt8(pq.f32_vec, pq.norm_sq, data[off_vecs + @as(usize, item.node) * stride ..][0..stride], dims, metric);
                }
                std.sort.pdq(Candidate, allowed_hits.items, {}, Candidate.closer);
                var take = @min(k, allowed_hits.items.len);
                if (options.max_distance) |md| {
                    var keep: usize = 0;
                    while (keep < take and allowed_hits.items[keep].dist <= md) : (keep += 1) {}
                    take = keep;
                }
                // Not when it is the distance that keeps them out: a scan would find as few.
                if (!stopped and options.fallback_scan and allowed_hits.items.len < k) {
                    return self.exactScanPrepared(arena, pq, k, options.allow, options.max_distance, options.stop);
                }
                const out = try arena.alloc(Hit, take);
                for (allowed_hits.items[0..take], out) |item, *slot| {
                    slot.* = .{ .doc = self.docOf(item.node), .distance = item.dist };
                }
                return out;
            }
        }

        if (Allow.ok(options.allow, self.docOf(curr))) {
            try maxHeapPush(arena, &allowed_hits, .{ .node = curr, .dist = curr_dist });
        }

        var expansions: usize = 0;
        const max_expansions = effective_ef * 4;
        while (minHeapPop(&candidates)) |c| {
            if (options.stop) |s| if (s.now()) break;
            const have_enough = allowed_hits.items.len >= k;
            const target_ef = if (have_enough) ef else effective_ef;
            if (have_enough and beam.items.len > ef) {
                while (beam.items.len > ef) _ = maxHeapPop(&beam);
            }
            if (beam.items.len >= target_ef and c.dist > beam.items[0].dist) {
                if (expansions >= max_expansions) break;
                if (have_enough and c.dist > allowed_hits.items[0].dist) break;
            }
            expansions += 1;

            const slice = self.neighborSlice(c.node, 0);
            var ulen: usize = 0;
            var j: u32 = 0;
            while (j < slice.len) : (j += 1) {
                const nb = self.neighborAt(slice.start + j);
                const w = nb / 64;
                const bit = @as(u64, 1) << @intCast(nb % 64);
                if (visited[w] & bit != 0) continue;
                visited[w] |= bit;
                if (ulen < unvisited.len) {
                    unvisited[ulen] = nb;
                    ulen += 1;
                    @prefetch(data.ptr + off_vecs + @as(usize, nb) * stride, .{ .rw = .read, .locality = 1, .cache = .data });
                } else {
                    const d = self.distPrepared(pq, nb);
                    if (beam.items.len < target_ef) {
                        try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                        try maxHeapPush(arena, &beam, .{ .node = nb, .dist = d });
                    } else if (d < beam.items[0].dist) {
                        try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                        maxHeapReplaceTop(beam.items, .{ .node = nb, .dist = d });
                    }
                    if (allowed_hits.items.len < k) {
                        if (Allow.ok(options.allow, self.docOf(nb))) {
                            try maxHeapPush(arena, &allowed_hits, .{ .node = nb, .dist = d });
                        }
                    } else if (d < allowed_hits.items[0].dist) {
                        if (Allow.ok(options.allow, self.docOf(nb))) {
                            maxHeapReplaceTop(allowed_hits.items, .{ .node = nb, .dist = d });
                        }
                    }
                }
            }
            for (unvisited[0..ulen]) |nb| {
                const d = self.distPrepared(pq, nb);
                if (beam.items.len < target_ef) {
                    try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                    try maxHeapPush(arena, &beam, .{ .node = nb, .dist = d });
                } else if (d < beam.items[0].dist) {
                    try minHeapPush(arena, &candidates, .{ .node = nb, .dist = d });
                    maxHeapReplaceTop(beam.items, .{ .node = nb, .dist = d });
                }
                if (allowed_hits.items.len < k) {
                    if (Allow.ok(options.allow, self.docOf(nb))) {
                        try maxHeapPush(arena, &allowed_hits, .{ .node = nb, .dist = d });
                    }
                } else if (d < allowed_hits.items[0].dist) {
                    if (Allow.ok(options.allow, self.docOf(nb))) {
                        maxHeapReplaceTop(allowed_hits.items, .{ .node = nb, .dist = d });
                    }
                }
            }
        }

        const stopped = if (options.stop) |s| s.hit else false;
        if (!stopped and options.fallback_scan and allowed_hits.items.len < k) {
            return self.exactScanPrepared(arena, pq, k, options.allow, options.max_distance, options.stop);
        }
        if (options.max_distance) |md| {
            while (allowed_hits.items.len > 0 and allowed_hits.items[0].dist > md) _ = maxHeapPop(&allowed_hits);
        }
        const out = try arena.alloc(Hit, allowed_hits.items.len);
        var i = out.len;
        while (maxHeapPop(&allowed_hits)) |item| {
            i -= 1;
            out[i] = .{ .doc = self.docOf(item.node), .distance = item.dist };
        }
        return out;
    }

    /// Exact brute-force scan over all quantized vectors (oracle & selective-filter fallback).
    pub fn exactSearch(self: *const Index, arena: Allocator, query: []const f32, most: usize, allow: ?Allow) (Error || Allocator.Error)![]Hit {
        if (query.len != self.dims) return error.DimensionMismatch;
        const k: usize = @min(most, self.count);
        if (k == 0) return &.{};
        var stack_f32: [256]f32 = undefined;
        var stack_bin: [64]u8 = undefined;
        const pq = try self.prepareQuery(arena, query, &stack_f32, &stack_bin);
        return self.exactScanPrepared(arena, pq, k, allow, null, null);
    }

    inline fn allowed(self: *const Index, allow: ?Allow, whole: ?[]const u64, node: u32) bool {
        const one = allow orelse return true;
        const doc = self.docOf(node);
        if (whole) |bits| return bits[doc / 64] & (@as(u64, 1) << @intCast(doc % 64)) != 0;
        return one.passes(one.context, doc);
    }

    fn exactScanPrepared(self: *const Index, arena: Allocator, pq: PreparedQuery, k: usize, allow: ?Allow, max_distance: ?f32, stop: ?*Stop) Allocator.Error![]Hit {
        var top: std.ArrayList(Candidate) = .empty;
        try top.ensureTotalCapacity(arena, k + 1);
        const data = self.data;
        const off_vecs = self.off_vectors;
        const stride = self.stride;
        const whole: ?[]const u64 = if (allow) |a| if (a.whole) |all| try all(a.context, arena) else null else null;
        switch (self.quantization) {
            .int8 => {
                const q_vec = pq.f32_vec;
                const q_norm_sq = pq.norm_sq;
                const dims = self.dims;
                const metric = self.metric;
                for (0..self.count) |idx| {
                    if (stop) |s| if (s.now()) break;
                    const node: u32 = @intCast(idx);
                    if (!self.allowed(allow, whole, node)) continue;
                    const d = asymmetricDistanceInt8(q_vec, q_norm_sq, data[off_vecs + @as(usize, node) * stride ..][0..stride], dims, metric);
                    if (max_distance) |md| if (d > md) continue;
                    if (top.items.len < k) {
                        try maxHeapPush(arena, &top, .{ .node = node, .dist = d });
                    } else if (d < top.items[0].dist) {
                        maxHeapReplaceTop(top.items, .{ .node = node, .dist = d });
                    }
                }
            },
            .binary => {
                const q_bin = pq.bin_bytes;
                for (0..self.count) |idx| {
                    if (stop) |s| if (s.now()) break;
                    const node: u32 = @intCast(idx);
                    if (!self.allowed(allow, whole, node)) continue;
                    const d: f32 = @floatFromInt(hammingBytes(q_bin, data[off_vecs + @as(usize, node) * stride ..][0..stride]));
                    if (max_distance) |md| if (d > md) continue;
                    if (top.items.len < k) {
                        try maxHeapPush(arena, &top, .{ .node = node, .dist = d });
                    } else if (d < top.items[0].dist) {
                        maxHeapReplaceTop(top.items, .{ .node = node, .dist = d });
                    }
                }
            },
            .f16, .f32, .sq4 => {
                for (0..self.count) |idx| {
                    if (stop) |s| if (s.now()) break;
                    const node: u32 = @intCast(idx);
                    if (!self.allowed(allow, whole, node)) continue;
                    const d = self.distPrepared(pq, node);
                    if (max_distance) |md| if (d > md) continue;
                    if (top.items.len < k) {
                        try maxHeapPush(arena, &top, .{ .node = node, .dist = d });
                    } else if (d < top.items[0].dist) {
                        maxHeapReplaceTop(top.items, .{ .node = node, .dist = d });
                    }
                }
            },
        }
        const out = try arena.alloc(Hit, top.items.len);
        var i = out.len;
        while (maxHeapPop(&top)) |item| {
            i -= 1;
            out[i] = .{ .doc = self.docOf(item.node), .distance = item.dist };
        }
        return out;
    }
};

// ---- Hybrid Search (RRF, Linear Min-Max, DBSF) ----

pub const FusionMethod = enum {
    rrf,
    linear_minmax,
    dbsf,
};

pub const FusionOptions = struct {
    /// Weight given to vector/semantic ranking in `[0.0, 1.0]`. Lexical weight is `1.0 - alpha`.
    alpha: f32 = 0.5,
    /// RRF smoothing constant (standard default: 60).
    rrf_k: f32 = 60.0,
    /// Score combination method: Reciprocal Rank Fusion (default), Min-Max linear, or DBSF.
    method: FusionMethod = .rrf,
};

pub const FusedEntry = struct {
    id: []const u8,
    document: []const u8,
    score: f32,
    vector_distance: ?f32 = null,
    lexical_rank: ?usize = null,
    vector_rank: ?usize = null,
};

pub const RankedDoc = struct {
    id: []const u8,
    document: []const u8,
    distance: ?f32 = null,
};

/// Normalizes a slice of raw scores (higher = better) into `[0.0, 1.0]` using either
/// min-max scaling or Distribution-Based Score Fusion (3-sigma clamping around the mean).
pub fn normalizeScores(arena: Allocator, raw: []const f32, method: FusionMethod) ![]f32 {
    const out = try arena.alloc(f32, raw.len);
    if (raw.len == 0) return out;
    if (raw.len == 1) {
        out[0] = 1.0;
        return out;
    }
    switch (method) {
        .rrf => {
            for (raw, out) |v, *slot| slot.* = v;
        },
        .linear_minmax => {
            var lo = raw[0];
            var hi = raw[0];
            for (raw[1..]) |v| {
                if (v < lo) lo = v;
                if (v > hi) hi = v;
            }
            const span = hi - lo;
            if (span <= 1e-12) {
                @memset(out, 1.0);
            } else {
                for (raw, out) |v, *slot| slot.* = std.math.clamp((v - lo) / span, 0.0, 1.0);
            }
        },
        .dbsf => {
            var sum: f64 = 0;
            for (raw) |v| sum += v;
            const mean = sum / @as(f64, @floatFromInt(raw.len));
            var var_sum: f64 = 0;
            for (raw) |v| {
                const d = @as(f64, v) - mean;
                var_sum += d * d;
            }
            const std_dev = @sqrt(var_sum / @as(f64, @floatFromInt(raw.len)));
            if (std_dev <= 1e-12) {
                @memset(out, 0.5);
            } else {
                const lo = mean - 3.0 * std_dev;
                const inv_span = 1.0 / (6.0 * std_dev);
                for (raw, out) |v, *slot| {
                    slot.* = @floatCast(std.math.clamp((@as(f64, v) - lo) * inv_span, 0.0, 1.0));
                }
            }
        },
    }
    return out;
}

/// Combines a lexical ranking and a vector kNN ranking via RRF, min-max linear fusion, or DBSF.
pub fn hybridFuse(
    arena: Allocator,
    lexical: []const RankedDoc,
    semantic: []const RankedDoc,
    options: FusionOptions,
    offset: usize,
    limit: usize,
) !struct { hits: []FusedEntry, total: usize } {
    const alpha = std.math.clamp(options.alpha, 0.0, 1.0);
    const lex_w = 1.0 - alpha;
    const vec_w = alpha;
    const rrf_k = @max(1.0, options.rrf_k);

    var lex_norm: []f32 = &.{};
    var vec_norm: []f32 = &.{};
    if (options.method != .rrf) {
        const lex_raw = try arena.alloc(f32, lexical.len);
        for (lex_raw, 0..) |*slot, rank| {
            slot.* = 1.0 / @as(f32, @floatFromInt(rank + 1));
        }
        lex_norm = try normalizeScores(arena, lex_raw, options.method);

        const vec_raw = try arena.alloc(f32, semantic.len);
        for (semantic, vec_raw, 0..) |doc, *slot, rank| {
            slot.* = if (doc.distance) |d| -d else 1.0 / @as(f32, @floatFromInt(rank + 1));
        }
        vec_norm = try normalizeScores(arena, vec_raw, options.method);
    }

    var by_id: std.StringHashMapUnmanaged(usize) = .empty;
    var entries: std.ArrayList(FusedEntry) = .empty;
    const est_cap = lexical.len + semantic.len;
    try by_id.ensureTotalCapacity(arena, @intCast(est_cap));
    try entries.ensureTotalCapacity(arena, est_cap);

    for (lexical, 0..) |doc, rank| {
        const contrib = if (options.method == .rrf)
            lex_w / (rrf_k + @as(f32, @floatFromInt(rank + 1)))
        else
            lex_w * lex_norm[rank];
        const gop = by_id.getOrPutAssumeCapacity(doc.id);
        if (gop.found_existing) {
            const idx = gop.value_ptr.*;
            entries.items[idx].score += contrib;
            if (entries.items[idx].lexical_rank == null) entries.items[idx].lexical_rank = rank;
        } else {
            const idx = entries.items.len;
            gop.value_ptr.* = idx;
            entries.appendAssumeCapacity(.{
                .id = doc.id,
                .document = doc.document,
                .score = contrib,
                .lexical_rank = rank,
            });
        }
    }

    for (semantic, 0..) |doc, rank| {
        const contrib = if (options.method == .rrf)
            vec_w / (rrf_k + @as(f32, @floatFromInt(rank + 1)))
        else
            vec_w * vec_norm[rank];
        const gop = by_id.getOrPutAssumeCapacity(doc.id);
        if (gop.found_existing) {
            const idx = gop.value_ptr.*;
            entries.items[idx].score += contrib;
            entries.items[idx].vector_distance = doc.distance;
            if (entries.items[idx].vector_rank == null) entries.items[idx].vector_rank = rank;
        } else {
            const idx = entries.items.len;
            gop.value_ptr.* = idx;
            entries.appendAssumeCapacity(.{
                .id = doc.id,
                .document = doc.document,
                .score = contrib,
                .vector_distance = doc.distance,
                .vector_rank = rank,
            });
        }
    }

    std.sort.pdq(FusedEntry, entries.items, {}, struct {
        fn better(_: void, a: FusedEntry, b: FusedEntry) bool {
            if (a.score != b.score) return a.score > b.score;
            return std.mem.order(u8, a.id, b.id) == .lt;
        }
    }.better);

    const total = entries.items.len;
    const start = @min(offset, total);
    const end = @min(start +| limit, total);
    return .{ .hits = entries.items[start..end], .total = total };
}

// ---- Unit Tests ----

const testing = std.testing;

test "int8 and binary quantization preserve distances and serialize cleanly" {
    const gpa = testing.allocator;
    var b = Builder.init(gpa, .{ .name = "emb", .dims = 16, .metric = .cosine, .quantization = .int8, .m = 8, .ef_construction = 32 });
    defer b.deinit();

    var v0: [16]f32 = @splat(0);
    v0[0] = 1.0;
    var v1: [16]f32 = @splat(0);
    v1[0] = 0.9;
    v1[1] = 0.435;
    var v2: [16]f32 = @splat(0);
    v2[8] = 1.0;

    try b.add(10, &v0);
    try b.add(20, &v1);
    try b.add(30, &v2);

    const bytes = try b.finish(gpa);
    defer gpa.free(bytes);

    const idx = try Index.open(bytes);
    try testing.expectEqual(@as(u32, 3), idx.count);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const hits = try idx.search(arena_state.allocator(), &v0, 3, .{});
    try testing.expectEqual(@as(usize, 3), hits.len);
    try testing.expectEqual(@as(u32, 10), hits[0].doc);
    try testing.expectEqual(@as(u32, 20), hits[1].doc);
    try testing.expectEqual(@as(u32, 30), hits[2].doc);
    try testing.expect(hits[0].distance < 0.01);
    try testing.expect(hits[2].distance > 0.95);
}

test "HNSW int8 achieves recall@10 >= 0.95 on clustered 64-dim ANN dataset and supports filtered kNN" {
    const gpa = testing.allocator;
    const dims: usize = 64;
    const n_docs: usize = 2500;
    const n_clusters: usize = 32;
    const n_queries: usize = 50;
    const k: usize = 10;

    var prng = std.Random.DefaultPrng.init(42);
    const rng = prng.random();

    // Generate clustered Gaussian centers + points (realistic ANN distribution).
    const centers = try gpa.alloc([dims]f32, n_clusters);
    defer gpa.free(centers);
    for (centers) |*c| {
        for (c) |*x| x.* = rng.floatNorm(f32);
    }

    const raw_vecs = try gpa.alloc([dims]f32, n_docs);
    defer gpa.free(raw_vecs);

    var builder = Builder.init(gpa, .{
        .name = "vec",
        .dims = dims,
        .metric = .cosine,
        .quantization = .int8,
        .m = 16,
        .ef_construction = 128,
    });
    defer builder.deinit();

    for (0..n_docs) |i| {
        const center = centers[i % n_clusters];
        for (0..dims) |d| {
            raw_vecs[i][d] = center[d] + rng.floatNorm(f32) * 0.35;
        }
        try builder.add(@intCast(i), &raw_vecs[i]);
    }

    const bytes = try builder.finish(gpa);
    defer gpa.free(bytes);
    const idx = try Index.open(bytes);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();

    var total_hits: usize = 0;
    for (0..n_queries) |qi| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();

        var q: [dims]f32 = undefined;
        const center = centers[qi % n_clusters];
        for (0..dims) |d| q[d] = center[d] + rng.floatNorm(f32) * 0.35;

        // Exact f32 ground-truth top-k
        const truth = try arena.alloc(Hit, n_docs);
        for (0..n_docs) |i| {
            truth[i] = .{ .doc = @intCast(i), .distance = exactF32Distance(&q, &raw_vecs[i], .cosine) };
        }
        std.sort.pdq(Hit, truth, {}, struct {
            fn lt(_: void, a: Hit, b: Hit) bool {
                return a.distance < b.distance;
            }
        }.lt);

        const approx = try idx.search(arena, &q, k, .{ .ef = 64 });
        try testing.expectEqual(k, approx.len);

        for (approx) |h| {
            for (truth[0..k]) |t| {
                if (h.doc == t.doc) {
                    total_hits += 1;
                    break;
                }
            }
        }
    }

    const recall = @as(f64, @floatFromInt(total_hits)) / @as(f64, @floatFromInt(n_queries * k));
    try testing.expect(recall >= 0.95);

    // Filtered kNN: allow only docs divisible by 50 (2% selectivity!)
    _ = arena_state.reset(.retain_capacity);
    const arena = arena_state.allocator();
    const Every50 = struct {
        fn passes(_: *const anyopaque, doc: u32) bool {
            return doc % 50 == 0;
        }
    };
    const filtered = try idx.search(arena, &raw_vecs[100], 10, .{
        .ef = 64,
        .allow = .{ .context = undefined, .passes = Every50.passes },
    });
    try testing.expectEqual(@as(usize, 10), filtered.len);
    for (filtered) |h| try testing.expectEqual(@as(u32, 0), h.doc % 50);
    try testing.expectEqual(@as(u32, 100), filtered[0].doc);
}

test "binary quantization and hybrid RRF fusion" {
    const gpa = testing.allocator;
    var b = Builder.init(gpa, .{ .name = "bin", .dims = 64, .metric = .cosine, .quantization = .binary, .m = 8, .ef_construction = 32 });
    defer b.deinit();

    var pos: [64]f32 = @splat(1.0);
    var neg: [64]f32 = @splat(-1.0);
    try b.add(1, &pos);
    try b.add(2, &neg);
    const bytes = try b.finish(gpa);
    defer gpa.free(bytes);

    const idx = try Index.open(bytes);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const hits = try idx.search(arena, &pos, 2, .{});
    try testing.expectEqual(@as(u32, 1), hits[0].doc);
    try testing.expectEqual(@as(f32, 0), hits[0].distance);
    try testing.expectEqual(@as(u32, 2), hits[1].doc);
    try testing.expectEqual(@as(f32, 64), hits[1].distance);

    // Hybrid RRF: doc B appears in both lexical (#2) and vector (#1) -> should beat doc A (#1 lex only)
    const lex = [_]RankedDoc{
        .{ .id = "A", .document = "{\"id\":\"A\"}" },
        .{ .id = "B", .document = "{\"id\":\"B\"}" },
    };
    const sem = [_]RankedDoc{
        .{ .id = "B", .document = "{\"id\":\"B\"}", .distance = 0.05 },
        .{ .id = "C", .document = "{\"id\":\"C\"}", .distance = 0.12 },
    };
    const fused = try hybridFuse(arena, &lex, &sem, .{ .alpha = 0.5, .rrf_k = 60 }, 0, 10);
    try testing.expectEqual(@as(usize, 3), fused.total);
    try testing.expectEqualStrings("B", fused.hits[0].id);
    try testing.expect(fused.hits[0].vector_distance != null);
}

test "an index opens without its vectors being read, and says whether they are damaged" {
    const gpa = testing.allocator;
    var b = Builder.init(gpa, .{ .name = "v", .dims = 8, .metric = .l2, .quantization = .f32, .m = 4 });
    defer b.deinit();
    var random = std.Random.DefaultPrng.init(5);
    var values: [8]f32 = undefined;
    for (0..600) |doc| {
        for (&values) |*x| x.* = random.random().floatNorm(f32);
        try b.add(@intCast(doc), &values);
    }
    const bytes = try b.finish(gpa);
    defer gpa.free(bytes);
    const idx = try Index.open(bytes);
    try testing.expectEqual(@as(?bool, true), idx.verify());
    try testing.expectEqual(@as(u32, 600), idx.docs_end);

    const bad = try gpa.dupe(u8, bytes);
    defer gpa.free(bad);
    bad[idx.off_vectors + 100] ^= 0x40;
    const hurt = try Index.open(bad);
    try testing.expectEqual(@as(?bool, false), hurt.verify());

    // A neighbour on a layer that it is not on itself: it would be looked for past the end.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try testing.expect(idx.max_level > 0);
    const top = idx.neighborSlice(idx.entry_point, 1);
    try testing.expect(top.len > 0);
    @memcpy(bad, bytes);
    for (0..600) |node| if (bytes[idx.off_levels + node] == 0) {
        std.mem.writeInt(u32, bad[idx.off_adj_nodes + @as(usize, top.start) * 4 ..][0..4], @intCast(node), .little);
        break;
    };
    try testing.expectError(error.InvalidVectorIndex, Index.open(bad));

    // More than there are, however many: all of them, and no more memory than for that.
    for ([_]usize{ 600, 1 << 40, std.math.maxInt(usize) }) |k| {
        try testing.expectEqual(@as(usize, 600), (try idx.search(arena_state.allocator(), &values, k, .{ .ef = k })).len);
        try testing.expectEqual(@as(usize, 600), (try idx.exactSearch(arena_state.allocator(), &values, k, null)).len);
    }
}

test "a distance that keeps documents out does not have all of them read" {
    const gpa = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const Even = struct {
        asked: usize = 0,
        fn passes(context: *const anyopaque, doc: u32) bool {
            const self: *@This() = @constCast(@as(*const @This(), @ptrCast(@alignCast(context))));
            self.asked += 1;
            return doc % 2 == 0;
        }
    };
    for ([_]Quantization{ .int8, .f32 }) |quantization| {
        var b = Builder.init(gpa, .{ .name = "v", .dims = 8, .metric = .l2, .quantization = quantization, .m = 8 });
        defer b.deinit();
        var random = std.Random.DefaultPrng.init(9);
        var values: [8]f32 = undefined;
        for (0..6000) |doc| {
            for (&values) |*x| x.* = random.random().floatNorm(f32);
            try b.add(@intCast(doc), &values);
        }
        const bytes = try b.finish(gpa);
        defer gpa.free(bytes);
        const idx = try Index.open(bytes);
        var even = Even{};
        const all = try idx.search(arena_state.allocator(), &values, 10, .{ .ef = 32, .allow = .{ .context = &even, .passes = Even.passes } });
        try testing.expectEqual(@as(usize, 10), all.len);
        even.asked = 0;
        const near = try idx.search(arena_state.allocator(), &values, 10, .{ .ef = 32, .max_distance = all[3].distance, .allow = .{ .context = &even, .passes = Even.passes } });
        try testing.expectEqual(@as(usize, 4), near.len);
        try testing.expect(even.asked < 6000);
    }
}

test "vector Index.open rejects corrupt CSR tables and quantize handles 1e25 and NaN safely" {
    const gpa = testing.allocator;
    var b = Builder.init(gpa, .{ .name = "v", .dims = 4, .metric = .cosine, .quantization = .int8 });
    defer b.deinit();

    // Large floats (> 1e19) must not overflow norm_sq to +Inf and zero out the vector.
    const huge = [_]f32{ 1e25, 0, 0, 0 };
    const nan_vec = [_]f32{ std.math.nan(f32), 1.0, std.math.inf(f32), 0.0 };
    try b.add(10, &huge);
    try b.add(20, &nan_vec);
    const bytes = try b.finish(gpa);
    defer gpa.free(bytes);

    const idx = try Index.open(bytes);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const hits = try idx.search(arena_state.allocator(), &.{ 1.0, 0, 0, 0 }, 2, .{});
    try testing.expectEqual(@as(u32, 10), hits[0].doc);
    try testing.expect(std.math.isFinite(hits[0].distance));
    try testing.expect(hits[0].distance < 0.05);

    // Corrupting an adj_nodes entry to >= count must be rejected by Index.open.
    if (idx.total_edges > 0) {
        const bad = try gpa.dupe(u8, bytes);
        defer gpa.free(bad);
        std.mem.writeInt(u32, bad[idx.off_adj_nodes..][0..4], idx.count + 5, .little);
        try testing.expectError(error.InvalidVectorIndex, Index.open(bad));
    }
    // Non-monotonic adj_offsets must be rejected.
    if (idx.total_slots > 0) {
        const bad2 = try gpa.dupe(u8, bytes);
        defer gpa.free(bad2);
        std.mem.writeInt(u32, bad2[idx.off_adj_offsets..][0..4], 1, .little);
        try testing.expectError(error.InvalidVectorIndex, Index.open(bad2));
    }
}

test "vector f16 and f32 quantization, max_distance cutoff, and Stop deadline" {
    const gpa = testing.allocator;
    inline for ([_]Quantization{ .f16, .f32 }) |quant| {
        var b = Builder.init(gpa, .{ .name = "v", .dims = 16, .metric = .cosine, .quantization = quant, .m = 8, .ef_construction = 32 });
        defer b.deinit();
        var prng = std.Random.DefaultPrng.init(42);
        const rand = prng.random();
        var target: [16]f32 = undefined;
        for (&target) |*x| x.* = rand.float(f32) * 2.0 - 1.0;
        try b.add(999, &target);
        for (0..220) |i| {
            var v: [16]f32 = undefined;
            for (&v) |*x| x.* = rand.float(f32) * 2.0 - 1.0;
            try b.add(@intCast(i), &v);
        }
        const bytes = try b.finish(gpa);
        defer gpa.free(bytes);

        const idx = try Index.open(bytes);
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const hits = try idx.search(arena, &target, 5, .{ .ef = 48 });
        try testing.expectEqual(@as(u32, 999), hits[0].doc);
        try testing.expect(hits[0].distance < 0.005);

        // max_distance filters out everything past 0.01.
        const tight = try idx.search(arena, &target, 5, .{ .ef = 48, .max_distance = 0.01 });
        try testing.expect(tight.len >= 1);
        for (tight) |h| try testing.expect(h.distance <= 0.01);

        // Stop deadline terminates search cleanly.
        const AlwaysExpired = struct {
            fn expired(_: *const anyopaque) bool {
                return true;
            }
        };
        var stop = Stop{ .context = undefined, .expired = AlwaysExpired.expired, .ticks = 63 };
        _ = try idx.search(arena, &target, 5, .{ .ef = 48, .stop = &stop });
        try testing.expect(stop.hit);
    }
}

test "wave 5.2b: spec bounds, NaN/Inf/huge query sanitization, direct L2 accuracy, ef_construction persistence" {
    const gpa = testing.allocator;

    // 1. Spec validation rejects invalid dims/m/ef_construction.
    try testing.expectError(error.InvalidVectorSpec, (Spec{ .name = "v", .dims = 0 }).validate());
    try testing.expectError(error.InvalidVectorSpec, (Spec{ .name = "v", .dims = 16385 }).validate());
    try testing.expectError(error.InvalidVectorSpec, (Spec{ .name = "v", .dims = 8, .m = 2 }).validate());
    try testing.expectError(error.InvalidVectorSpec, (Spec{ .name = "v", .dims = 8, .m = 200 }).validate());
    try testing.expectError(error.InvalidVectorSpec, (Spec{ .name = "v", .dims = 8, .m = 16, .ef_construction = 8 }).validate());
    try testing.expectError(error.InvalidVectorSpec, (Spec{ .name = "v", .dims = 8, .m = 16, .ef_construction = 4096 }).validate());
    try (Spec{ .name = "v", .dims = 8, .m = 16, .ef_construction = 200 }).validate();

    // 2. Direct L2 avoids catastrophic cancellation on large near-identical vectors, and ZVEC0002 persists ef_construction.
    var b = Builder.init(gpa, .{ .name = "v", .dims = 8, .metric = .l2, .quantization = .f32, .m = 8, .ef_construction = 177 });
    defer b.deinit();
    const base_v = [_]f32{ 10000.0, 10000.0, 10000.0, 10000.0, 10000.0, 10000.0, 10000.0, 10000.0 };
    const close_v = [_]f32{ 10000.01, 10000.0, 10000.0, 10000.0, 10000.0, 10000.0, 10000.0, 10000.0 };
    const far_v = [_]f32{ 10001.0, 10000.0, 10000.0, 10000.0, 10000.0, 10000.0, 10000.0, 10000.0 };
    try b.add(1, &close_v);
    try b.add(2, &far_v);
    const bytes = try b.finish(gpa);
    defer gpa.free(bytes);

    const idx = try Index.open(bytes);
    try testing.expectEqual(@as(u16, 177), idx.ef_construction);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const hits = try idx.search(arena, &base_v, 2, .{ .ef = 32 });
    try testing.expectEqual(@as(usize, 2), hits.len);
    try testing.expectEqual(@as(u32, 1), hits[0].doc);
    // Exact squared diff is 0.01^2 = 0.0001; na + nb - 2*dot would suffer ~64.0 cancellation error!
    try testing.expect(hits[0].distance < 0.01);
    try testing.expect(hits[1].distance > 0.9 and hits[1].distance < 1.1);

    // 3. NaN/Inf/huge queries never crash or return NaN distances.
    const nan_q = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), 1.0, 0.0, 0.0, 0.0, 0.0 };
    const nan_hits = try idx.search(arena, &nan_q, 2, .{ .ef = 16 });
    try testing.expectEqual(@as(usize, 2), nan_hits.len);
    for (nan_hits) |h| try testing.expect(!std.math.isNan(h.distance));
}

test "wave 6.1: sq4 4-bit quantization, dotInt8x4 equivalence, and runtime SIMD dispatch" {
    const gpa = testing.allocator;
    _ = activeSimdVariant();

    // 1. Verify dotInt8x4 matches dotInt8 across multiple lengths.
    var prng = std.Random.DefaultPrng.init(0x6161);
    const rand = prng.random();
    var q_bytes: [99]u8 = undefined;
    var b_bytes: [4][99]u8 = undefined;
    for (&q_bytes) |*x| x.* = @bitCast(@as(i8, rand.intRangeAtMost(i8, -127, 127)));
    for (&b_bytes) |*row| for (row) |*x| {
        x.* = @bitCast(@as(i8, rand.intRangeAtMost(i8, -127, 127)));
    };
    const batch = dotInt8x4(&q_bytes, &b_bytes[0], &b_bytes[1], &b_bytes[2], &b_bytes[3]);
    for (0..4) |k| try testing.expectEqual(dotInt8(&q_bytes, &b_bytes[k]), batch[k]);

    // 2. Verify SQ4 quantization (cosine & L2): 8x smaller than f32 and high recall.
    inline for ([_]Metric{ .cosine, .l2 }) |metric| {
        var b = Builder.init(gpa, .{ .name = "sq4v", .dims = 64, .metric = metric, .quantization = .sq4, .m = 8, .ef_construction = 48 });
        defer b.deinit();
        var target: [64]f32 = undefined;
        for (&target) |*x| x.* = rand.float(f32) * 2.0 - 1.0;
        try b.add(777, &target);
        for (0..300) |i| {
            var v: [64]f32 = undefined;
            for (&v) |*x| x.* = rand.float(f32) * 2.0 - 1.0;
            try b.add(@intCast(i), &v);
        }
        const bytes = try b.finish(gpa);
        defer gpa.free(bytes);
        const idx = try Index.open(bytes);
        try testing.expectEqual(@as(usize, 44), idx.stride); // 12B header + 32B nibbles vs 260B for f32!

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const hits = try idx.search(arena_state.allocator(), &target, 5, .{ .ef = 64 });
        try testing.expectEqual(@as(u32, 777), hits[0].doc);
    }
}
