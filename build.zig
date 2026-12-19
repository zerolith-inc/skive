const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip_release: ?bool = if (optimize != .Debug) true else null;

    const mod = b.addModule("skive", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const abi_mod = b.createModule(.{
        .root_source_file = b.path("bench/abi.zig"),
        .target = target,
        .optimize = optimize,
    });

    const c_api_mod = b.createModule(.{
        .root_source_file = b.path("src/c_api.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
        .link_libc = true,
        .imports = &.{
            .{ .name = "skive", .module = mod },
            .{ .name = "skive_abi", .module = abi_mod },
        },
    });

    const oracle_mod = b.createModule(.{
        .root_source_file = b.path("bench/oracle.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "skive_abi", .module = abi_mod },
        },
    });
    // `libutf8proc.pc` is provided under Nix/pkg-config, while minimal systems without
    // pkg-config only expose `libutf8proc.so` (`-lutf8proc`).
    var pc_code: u8 = 1;
    const has_utf8proc_pc = if (b.runAllowFail(&.{ "pkg-config", "--exists", "libutf8proc" }, &pc_code, .ignore)) |_|
        pc_code == 0
    else |_|
        false;
    if (has_utf8proc_pc) {
        oracle_mod.linkSystemLibrary("libutf8proc", .{});
    } else {
        oracle_mod.linkSystemLibrary("utf8proc", .{ .use_pkg_config = .no });
    }

    const exe = b.addExecutable(.{
        .name = "skive",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_release,
                .imports = &.{
                .{ .name = "skive", .module = mod },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Run the skive CLI");
    run_step.dependOn(&run_cmd.step);

    // Static C-ABI library: zig-out/lib/libskive.a
    const static_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "skive",
        .root_module = c_api_mod,
    });
    static_lib.bundle_compiler_rt = true;
    const install_lib = b.addInstallArtifact(static_lib, .{});
    const install_header = b.addInstallFile(b.path("include/skive.h"), "include/skive.h");
    const lib_step = b.step("lib", "Build static C-ABI library (libskive.a)");
    lib_step.dependOn(&install_lib.step);
    lib_step.dependOn(&install_header.step);

    // Deterministic benchmark + oracle harness: zig-out/bin/skive-bench
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/runner.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "skive", .module = mod },
            .{ .name = "skive_abi", .module = abi_mod },
            .{ .name = "oracle", .module = oracle_mod },
            .{ .name = "c_api", .module = c_api_mod },
        },
    });
    const bench_exe = b.addExecutable(.{
        .name = "skive-bench",
        .root_module = bench_mod,
    });
    const install_bench = b.addInstallArtifact(bench_exe, .{});
    const bench_step = b.step("bench", "Build skive-bench harness");
    bench_step.dependOn(&install_bench.step);

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const c_api_tests = b.addTest(.{
        .root_module = c_api_mod,
    });
    const run_c_api_tests = b.addRunArtifact(c_api_tests);

    const abi_tests = b.addTest(.{
        .root_module = abi_mod,
    });
    const run_abi_tests = b.addRunArtifact(abi_tests);

    const oracle_tests = b.addTest(.{
        .root_module = oracle_mod,
    });
    const run_oracle_tests = b.addRunArtifact(oracle_tests);

    const bench_tests = b.addTest(.{
        .root_module = bench_mod,
    });
    const run_bench_tests = b.addRunArtifact(bench_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_c_api_tests.step);
    test_step.dependOn(&run_abi_tests.step);
    test_step.dependOn(&run_oracle_tests.step);
    test_step.dependOn(&run_bench_tests.step);

    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .cpu_features_add = std.Target.wasm.featureSet(&.{
            .simd128,
            .bulk_memory,
            .sign_ext,
            .mutable_globals,
        }),
    });
    const wasm_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSmall,
        .strip = true,
    });
    const wasm_exe = b.addExecutable(.{
        .name = "skive",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/wasm.zig"),
            .target = wasm_target,
            .optimize = .ReleaseSmall,
            .strip = true,
            .imports = &.{
                .{ .name = "skive", .module = wasm_mod },
            },
        }),
    });
    wasm_exe.entry = .disabled;
    wasm_exe.rdynamic = true;

    const install_wasm = b.addInstallArtifact(wasm_exe, .{});
    const wasm_step = b.step("wasm", "Build wasm32-freestanding module");
    wasm_step.dependOn(&install_wasm.step);
}
