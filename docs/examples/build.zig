const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mermaid_dep = b.dependency("mermaid", .{ .target = target, .optimize = optimize });
    const examples_mod = b.createModule(.{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "mermaid", .module = mermaid_dep.module("mermaid") },
        },
    });

    const tests = b.addTest(.{ .root_module = examples_mod });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run the guide examples as a separate consumer");
    test_step.dependOn(&run_tests.step);
}
