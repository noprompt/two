//! zig build          the `two` command, in zig-out/bin
//! zig build test     the unit tests, and the C interface test
//! zig build lib      libtwo.a and two.h, for linking extensions statically

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // the runtime as a module: every layer, from src/two.zig
    const two = b.addModule("two", .{
        .root_source_file = b.path("src/two.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    two.addIncludePath(b.path("include"));
    two.linkSystemLibrary("m", .{});
    two.addCSourceFiles(.{
        .files = &.{ "src/lib/standard.c", "src/lib/io.c", "src/lib/fs.c" },
        .flags = &.{ "-Wall", "-Wextra", "-Werror" },
    });

    const exe = b.addExecutable(.{
        .name = "two",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "two", .module = two }},
        }),
    });
    b.installArtifact(exe);

    // the runtime as a C library
    const lib = b.addLibrary(.{ .name = "two", .linkage = .static, .root_module = two });
    const lib_step = b.step("lib", "Build libtwo.a and install two.h");
    lib_step.dependOn(&b.addInstallArtifact(lib, .{}).step);
    lib_step.dependOn(&b.addInstallHeaderFile(b.path("include/two.h"), "two.h").step);

    const test_step = b.step("test", "Run the tests");

    const unit = b.addTest(.{ .root_module = two });
    test_step.dependOn(&b.addRunArtifact(unit).step);

    // a C program that uses the runtime only through two.h
    const c_test = b.addExecutable(.{
        .name = "abi_test",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    c_test.root_module.addCSourceFile(.{ .file = b.path("test/c/abi_test.c"), .flags = &.{ "-Wall", "-Wextra", "-Werror" } });
    c_test.root_module.addIncludePath(b.path("include"));
    c_test.root_module.linkLibrary(lib);
    const run_c = b.addRunArtifact(c_test);
    run_c.expectExitCode(0);
    test_step.dependOn(&run_c.step);
}
