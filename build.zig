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

    // Benchmarks and network simulation always run optimized.
    const Tool = struct {
        name: []const u8,
        path: []const u8,
        step: []const u8,
        desc: []const u8,
    };
    const tools = [_]Tool{
        .{
            .name = "bench",
            .path = "bench/bench.zig",
            .step = "bench",
            .desc = "Run micro benchmarks",
        },
        .{
            .name = "sim",
            .path = "bench/sim.zig",
            .step = "sim",
            .desc = "Simulate KCP modes over a lossy network",
        },
    };
    inline for (tools) |tool| {
        const exe = b.addExecutable(.{
            .name = tool.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(tool.path),
                .target = target,
                .optimize = .ReleaseFast,
                .imports = &.{.{ .name = "kcp", .module = b.createModule(.{
                    .root_source_file = b.path("src/root.zig"),
                    .target = target,
                    .optimize = .ReleaseFast,
                }) }},
            }),
        });
        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step(tool.step, tool.desc).dependOn(&run.step);
    }

    // UDP chat examples: zig build server -- [port] / zig build client -- [host] [port]
    const Example = struct {
        name: []const u8,
        step: []const u8,
        desc: []const u8,
    };
    const examples = [_]Example{
        .{
            .name = "udp_server",
            .step = "server",
            .desc = "Run the UDP chat server example",
        },
        .{
            .name = "udp_client",
            .step = "client",
            .desc = "Run the UDP chat client example",
        },
    };
    const examples_step = b.step("examples", "Build the examples");
    inline for (examples) |example| {
        const exe = b.addExecutable(.{
            .name = example.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/" ++ example.name ++ ".zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "kcp", .module = kcp }},
            }),
        });
        const install = b.addInstallArtifact(exe, .{});
        examples_step.dependOn(&install.step);

        const run = b.addRunArtifact(exe);
        run.addPassthruArgs();
        b.step(example.step, example.desc).dependOn(&run.step);
    }
}
