//! Runtime CPU-variant dispatch, the pattern libraries use to ship one binary that runs the fastest
//! kernels the machine supports. Zig only uses instruction-set extensions the target enables at
//! compile time (std.crypto picks SHA-NI or ARMv8 SHA2 that way), so a portable baseline build gets
//! software paths. The fix: compile the hot code once per variant and pick one at startup.
const std = @import("std");
const builtin = @import("builtin");

pub const Variant = enum {
    baseline,
    x86_64_v2,
    x86_64_v3,
    x86_64_v3_sha,
    x86_64_v4_vnni,
    aarch64_dotprod,
    aarch64_crypto,
    aarch64_crypto_dotprod,
};

/// The best variant the running CPU supports.
pub fn detect() Variant {
    return switch (builtin.cpu.arch) {
        .x86_64 => detectX86(),
        .aarch64 => blk: {
            const has_sha = aarch64HasSha2();
            const has_dp = aarch64HasDotProd();
            if (has_sha and has_dp) break :blk .aarch64_crypto_dotprod;
            if (has_sha) break :blk .aarch64_crypto;
            if (has_dp) break :blk .aarch64_dotprod;
            break :blk .baseline;
        },
        else => .baseline,
    };
}

/// True when the running ARM64 CPU supports hardware `SDOT`/`UDOT` (`FEAT_DotProd`).
pub fn hasArmDotProd() bool {
    return aarch64HasDotProd();
}

/// True when the running x86_64 CPU supports OS-enabled AVX2 + FMA + F16C.
pub fn hasX86Avx2() bool {
    if (builtin.cpu.arch != .x86_64) return false;
    const v = detectX86();
    return v == .x86_64_v3 or v == .x86_64_v3_sha or v == .x86_64_v4_vnni;
}

/// True when the running x86_64 CPU supports OS-enabled AVX-512F + BW + VL + VNNI.
pub fn hasX86Avx512Vnni() bool {
    if (builtin.cpu.arch != .x86_64) return false;
    return detectX86() == .x86_64_v4_vnni;
}

fn xgetbv(index: u32) u64 {
    var eax: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("xgetbv"
        : [eax] "={eax}" (eax),
          [edx] "={edx}" (edx),
        : [idx] "{ecx}" (index),
    );
    return (@as(u64, edx) << 32) | eax;
}

fn cpuid(leaf: u32, subleaf: u32) [4]u32 {
    var eax: u32 = undefined;
    var ebx: u32 = undefined;
    var ecx: u32 = undefined;
    var edx: u32 = undefined;
    asm volatile ("cpuid"
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [leaf] "{eax}" (leaf),
          [subleaf] "{ecx}" (subleaf),
    );
    return .{ eax, ebx, ecx, edx };
}

fn detectX86() Variant {
    if (builtin.cpu.arch != .x86_64) return .baseline;
    const max_leaf = cpuid(0, 0)[0];
    if (max_leaf < 1) return .baseline;
    const leaf1 = cpuid(1, 0);
    const ecx1 = leaf1[2];
    const has_v2 = (ecx1 >> 0) & 1 == 1 and // sse3
        (ecx1 >> 9) & 1 == 1 and // ssse3
        (ecx1 >> 19) & 1 == 1 and // sse4.1
        (ecx1 >> 20) & 1 == 1 and // sse4.2
        (ecx1 >> 23) & 1 == 1; // popcnt
    if (!has_v2 or max_leaf < 7) return if (has_v2) .x86_64_v2 else .baseline;
    // Check OSXSAVE and XCR0 YMM state (bits 1 and 2) before advertising AVX/AVX2/FMA/AVX-512.
    const has_osxsave = (ecx1 >> 27) & 1 == 1;
    const has_avx = (ecx1 >> 28) & 1 == 1;
    const has_fma = (ecx1 >> 12) & 1 == 1;
    const has_f16c = (ecx1 >> 29) & 1 == 1;
    if (!has_osxsave or !has_avx or !has_fma or !has_f16c) return .x86_64_v2;
    const xcr0 = xgetbv(0);
    if ((xcr0 & 0x6) != 0x6) return .x86_64_v2;
    const leaf7 = cpuid(7, 0);
    const ebx7 = leaf7[1];
    const ecx7 = leaf7[2];
    const has_v3 = (ebx7 >> 5) & 1 == 1 and // avx2
        (ebx7 >> 3) & 1 == 1 and // bmi1
        (ebx7 >> 8) & 1 == 1; // bmi2
    if (!has_v3) return .x86_64_v2;
    // Check OS ZMM state (bits 5,6,7 + XMM/YMM = 0xE6) and AVX-512F + BW + VL + VNNI.
    if ((xcr0 & 0xE6) == 0xE6 and
        (ebx7 >> 16) & 1 == 1 and // avx512f
        (ebx7 >> 30) & 1 == 1 and // avx512bw
        (ebx7 >> 31) & 1 == 1 and // avx512vl
        (ecx7 >> 11) & 1 == 1) // avx512vnni
    {
        return .x86_64_v4_vnni;
    }
    const has_sha = (ebx7 >> 29) & 1 == 1;
    return if (has_sha) .x86_64_v3_sha else .x86_64_v3;
}

/// `AT_HWCAP` of the Linux kernel's auxiliary vector: where the standard library has it differs
/// between Zig releases.
const at_hwcap = 16;

fn aarch64HasSha2() bool {
    if (builtin.cpu.arch != .aarch64) return false;
    switch (builtin.os.tag) {
        // Every Apple silicon CPU implements the ARMv8 crypto extensions.
        .macos, .ios, .tvos, .watchos, .visionos => return true,
        .linux => {
            const HWCAP_SHA2: usize = 1 << 6;
            return std.os.linux.getauxval(at_hwcap) & HWCAP_SHA2 != 0;
        },
        else => return std.Target.aarch64.featureSetHas(builtin.cpu.features, .sha2),
    }
}

fn aarch64HasDotProd() bool {
    if (builtin.cpu.arch != .aarch64) return false;
    switch (builtin.os.tag) {
        // Every Apple silicon CPU (M1+) implements FEAT_DotProd.
        .macos, .ios, .tvos, .watchos, .visionos => return true,
        .linux => {
            const HWCAP_ASIMDDP: usize = 1 << 20;
            return std.os.linux.getauxval(at_hwcap) & HWCAP_ASIMDDP != 0;
        },
        else => return std.Target.aarch64.featureSetHas(builtin.cpu.features, .dotprod),
    }
}

test detect {
    // What this was compiled for, the machine it runs on must have.
    const variant = detect();
    if (builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2)) {
        try std.testing.expect(hasX86Avx2());
        try std.testing.expect(variant == .x86_64_v3 or variant == .x86_64_v3_sha or variant == .x86_64_v4_vnni);
    }
}
