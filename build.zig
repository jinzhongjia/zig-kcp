const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The library module, importable by dependents as `@import("kcp")`.
    const kcp = b.addModule("kcp", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // zig build test [--fuzz]
    const tests = b.addTest(.{ .root_module = kcp });
    const test_step = b.step("test", "Run unit tests (add --fuzz to fuzz)");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
