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

    // zig build conformance: differential test against upstream ikcp.c
    {
        const conformance = b.createModule(.{
            .root_source_file = b.path("conformance/conformance.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .link_libc = true,
            // ikcp.c is the reference oracle, not code under test. Its
            // container_of macro (`&((T*)0)->member`) is technically UB and
            // trips UBSan, so don't sanitize the C side. Zig safety stays on.
            .sanitize_c = .off,
            .imports = &.{.{ .name = "kcp", .module = b.createModule(.{
                .root_source_file = b.path("src/root.zig"),
                .target = target,
                .optimize = .ReleaseSafe,
            }) }},
        });
        conformance.addIncludePath(b.path("vendor/ikcp"));
        conformance.addCSourceFiles(.{
            .root = b.path("."),
            .files = &.{ "vendor/ikcp/ikcp.c", "conformance/shim.c" },
            .flags = &.{"-std=c99"},
        });
        const exe = b.addExecutable(.{ .name = "conformance", .root_module = conformance });
        b.step(
            "conformance",
            "Check bit-for-bit equivalence with upstream ikcp.c",
        ).dependOn(&b.addRunArtifact(exe).step);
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
