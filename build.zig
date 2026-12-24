const std = @import("std");
const zon = @import("build.zig.zon");

/// The package name used for the libraries, the executable and the C header.
const name = "zig-search";

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info from release artifacts") orelse (optimize == .fast or optimize == .small);
    const lto = b.option(bool, "lto", "Enable full link-time optimization") orelse false;

    // The version lives in build.zig.zon only; the library reads it from here.
    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);

    const unwind_tables = unwindTables(target, strip);
    const error_tracing: ?bool = if (strip) false else null;
    const omit_frame_pointer: ?bool = if (strip) true else null;

    // The library module other Zig packages import as `search`.
    const lib_mod = b.addModule("search", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwind_tables,
        .error_tracing = error_tracing,
        .omit_frame_pointer = omit_frame_pointer,
    });
    lib_mod.addOptions("build_options", options);

    // The server's HTTP layer: only the executable uses it, the library does not.
    const http_mod = b.dependency("http", .{ .target = target, .optimize = optimize }).module("http");
    if (strip) {
        http_mod.strip = true;
        http_mod.unwind_tables = unwind_tables;
        http_mod.error_tracing = false;
        http_mod.omit_frame_pointer = true;
    }

    // Executable.
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .unwind_tables = unwind_tables,
            .error_tracing = error_tracing,
            .omit_frame_pointer = omit_frame_pointer,
            .imports = &.{ .{ .name = "search", .module = lib_mod }, .{ .name = "http", .module = http_mod } },
        }),
    });
    if (lto) exe.lto = .full;
    b.installArtifact(exe);

    // What asks a running server so many searches a second: `zig build load -- <port> ...`.
    const load_exe = b.addExecutable(.{
        .name = "zig-search-load",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/load.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .unwind_tables = unwind_tables,
            .error_tracing = error_tracing,
            .omit_frame_pointer = omit_frame_pointer,
            .imports = &.{.{ .name = "http", .module = http_mod }},
        }),
    });
    if (lto) load_exe.lto = .full;
    const run_load = b.addRunArtifact(load_exe);
    run_load.addPassthruArgs();
    b.step("load", "Ask a running server so many searches a second").dependOn(&run_load.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the executable").dependOn(&run_cmd.step);

    // C ABI: a static and a shared library built from src/capi.zig, plus the header.
    const static_lib = b.addLibrary(.{
        .linkage = .static,
        .name = name,
        .root_module = capiModule(b, target, optimize, lib_mod, strip),
    });
    const shared_lib = b.addLibrary(.{
        .linkage = .dynamic,
        .name = name,
        .root_module = capiModule(b, target, optimize, lib_mod, strip),
    });
    if (lto) shared_lib.lto = .full;
    const lib_step = b.step("lib", "Build the static and shared C ABI libraries and install the header");
    lib_step.dependOn(&b.addInstallArtifact(static_lib, .{}).step);
    lib_step.dependOn(&b.addInstallArtifact(shared_lib, .{}).step);
    lib_step.dependOn(&b.addInstallHeaderFile(b.path("include/zig_search.h"), "zig_search.h").step);

    // Tests: every Zig module, plus a C program that links the static library through the header.
    const test_step = b.step("test", "Run all tests");
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose name has this in it (may be given more than once)") orelse &.{};
    // The library's own tests run in the module itself, so files under src/ see each other.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lib_mod, .filters = test_filters })).step);
    for ([_][]const u8{ "src/capi.zig", "src/main.zig" }) |path| {
        const mod = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "search", .module = lib_mod }, .{ .name = "http", .module = http_mod } },
        });
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod, .filters = test_filters })).step);
    }

    const c_smoke = b.addExecutable(.{
        .name = "c-smoke",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    c_smoke.root_module.addCSourceFile(.{ .file = b.path("tests/c/smoke.c"), .flags = &.{ "-std=c99", "-Wall", "-Wextra", "-Werror" } });
    c_smoke.root_module.addIncludePath(b.path("include"));
    c_smoke.root_module.linkLibrary(static_lib);
    test_step.dependOn(&b.addRunArtifact(c_smoke).step);

    // Deterministic fuzzing: `zig build fuzz -Dfuzz-iterations=100000 -Dfuzz-seed=1`.
    // The same target also runs under Zig's coverage-guided fuzzer: `zig build test --fuzz`.
    const fuzz_optimize: std.lang.Optimize = if (optimize == .debug) .safe else optimize;
    const fuzz_lib_mod = if (fuzz_optimize == optimize) lib_mod else blk: {
        const m = b.createModule(.{
            .root_source_file = b.path("src/lib.zig"),
            .target = target,
            .optimize = fuzz_optimize,
        });
        m.addOptions("build_options", options);
        break :blk m;
    };
    const fuzz_exe = b.addExecutable(.{
        .name = "fuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/fuzz.zig"),
            .target = target,
            .optimize = fuzz_optimize,
            .imports = &.{.{ .name = "search", .module = fuzz_lib_mod }},
        }),
    });
    const run_fuzz = b.addRunArtifact(fuzz_exe);
    const fuzz_iterations = b.option(usize, "fuzz-iterations", "Deterministic fuzz case count") orelse 10_000;
    const fuzz_seed = b.option(u64, "fuzz-seed", "Deterministic fuzz seed") orelse 0x5eed_5eed;
    run_fuzz.addArgs(&.{ b.fmt("{d}", .{fuzz_iterations}), b.fmt("{d}", .{fuzz_seed}) });
    b.step("fuzz", "Run deterministic fuzz cases").dependOn(&run_fuzz.step);

    // Benchmarks with zig-bench: `zig build bench -- zig-out/bench.json`. The dependency is lazy,
    // so it is only fetched when this step runs.
    const bench_step = b.step("bench", "Run benchmarks and write a JSON result file");
    if (b.lazyDependency("bench", .{ .target = target, .optimize = .fast })) |bench_dep| {
        const bench_lib_mod = if (optimize == .fast) lib_mod else blk: {
            const m = b.createModule(.{
                .root_source_file = b.path("src/lib.zig"),
                .target = target,
                .optimize = .fast,
                .strip = true,
                .unwind_tables = .none,
                .error_tracing = false,
                .omit_frame_pointer = true,
            });
            m.addOptions("build_options", options);
            break :blk m;
        };
        // One setting for all modules of the program: Zig 0.17 crashes on a program in which
        // some are stripped and others are not.
        const bench_mod = bench_dep.module("bench");
        bench_mod.strip = bench_lib_mod.strip;
        const bench_exe = b.addExecutable(.{
            .name = "bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("bench/main.zig"),
                .target = target,
                .optimize = .fast,
                .strip = bench_lib_mod.strip,
                .imports = &.{
                    .{ .name = "search", .module = bench_lib_mod },
                    .{ .name = "bench", .module = bench_mod },
                },
            }),
        });
        const run_bench = b.addRunArtifact(bench_exe);
        run_bench.addPassthruArgs();
        bench_step.dependOn(&run_bench.step);
    }
}

fn capiModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, lib_mod: *std.Build.Module, strip: bool) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/capi.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .unwind_tables = unwindTables(target, strip),
        .error_tracing = if (strip) false else null,
        .omit_frame_pointer = if (strip) true else null,
        .imports = &.{.{ .name = "search", .module = lib_mod }},
    });
}

/// None in what is stripped, but for Windows on ARM: Zig's C runtime does not compile there
/// without them.
fn unwindTables(target: std.Build.ResolvedTarget, strip: bool) ?std.builtin.UnwindTables {
    const needed = target.result.os.tag == .windows and target.result.cpu.arch == .aarch64;
    return if (strip and !needed) .none else null;
}
