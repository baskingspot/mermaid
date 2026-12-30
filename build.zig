const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The only exported module. Everything below is developer-only: returning
    // early for a consumer keeps cli, testingx, and the bench graph out of its
    // fetch path.
    const mod = b.addModule("mermaid", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    if (b.pkg_hash.len != 0) return;

    // The CLI and the test runner are lazy dependencies. On the first configure
    // pass they are not fetched yet, `dependencyLazy` reports that they are
    // needed, and the build runner fetches them and reruns this script. Every
    // use that needs a value stays inside its own optional block.
    const cli_dep = b.dependencyLazy("cli", .{
        .target = target,
        .optimize = optimize,
    }) catch return;

    // testingx provides the test runner and the bench engine. It is lazy
    // because only the root build uses it; a consumer never fetches it.
    const testingx_dep = b.dependencyLazy("testingx", .{ .target = target }) catch null;
    const test_runner: ?std.Build.Step.Compile.TestRunner = if (testingx_dep) |dep|
        .{ .path = dep.path("src/runner.zig"), .mode = .simple }
    else
        null;

    const tests = b.addTest(.{
        .root_module = mod,
        .test_runner = test_runner,
    });
    const run_tests = b.addRunArtifact(tests);
    run_tests.addPassthruArgs();
    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&run_tests.step);

    // The corpus suite imports the public module and renders the docs
    // examples at runtime from the repository root.
    const corpus_mod = b.createModule(.{
        .root_source_file = b.path("tests/corpus.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "mermaid", .module = mod }},
    });
    const corpus_tests = b.addTest(.{
        .root_module = corpus_mod,
        .test_runner = test_runner,
    });
    const run_corpus = b.addRunArtifact(corpus_tests);
    run_corpus.addPassthruArgs();
    test_step.dependOn(&run_corpus.step);

    // The official corpus visual comparison: label parity against Mermaid's
    // own render plus rasterization by the pinned resvg and controlled font.
    const official_mod = b.createModule(.{
        .root_source_file = b.path("tests/official.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "mermaid", .module = mod }},
    });
    const official_tests = b.addTest(.{
        .root_module = official_mod,
        .test_runner = test_runner,
    });
    const run_official = b.addRunArtifact(official_tests);
    run_official.addPassthruArgs();
    test_step.dependOn(&run_official.step);

    // The command-line front end. `cli` builds and installs it; `run` runs it
    // with passthrough arguments: `zig build run -- --help`.
    const exe = b.addExecutable(.{
        .name = "mermaid",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "mermaid", .module = mod },
                .{ .name = "cli", .module = cli_dep.module("cli") },
            },
        }),
    });
    const install_cli = b.addInstallArtifact(exe, .{});
    const cli_step = b.step("cli", "Build and install the mermaid CLI");
    cli_step.dependOn(&install_cli.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    run_cmd.step.dependOn(&install_cli.step);
    const run_step = b.step("run", "Run the mermaid CLI");
    run_step.dependOn(&run_cmd.step);

    // Separate consumer check for the released svg+font packages. The option
    // keeps the extra packages out of a default `zig build test`; `just ci`
    // enables it explicitly.
    const svg_consumer_step = b.step(
        "svg-consumer",
        "Run the pinned baskingspot/svg + DejaVu consumer check",
    );
    if (b.option(bool, "svg-consumer", "Run the pinned svg+font consumer check") orelse false) {
        if (b.dependencyLazy("svg", .{
            .target = target,
            .optimize = optimize,
            .text = true,
        }) catch null) |svg_dep| {
            const svg_consumer_mod = b.createModule(.{
                .root_source_file = b.path("tests/svg_consumer.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "mermaid", .module = mod },
                    .{ .name = "svg", .module = svg_dep.module("svg") },
                },
            });
            const svg_consumer_tests = b.addTest(.{
                .root_module = svg_consumer_mod,
                .test_runner = test_runner,
            });
            const run_svg_consumer = b.addRunArtifact(svg_consumer_tests);
            run_svg_consumer.addPassthruArgs();
            svg_consumer_step.dependOn(&run_svg_consumer.step);
        }
    }

    if (b.lazyImport(@This(), "testingx")) |testingx| {
        const dep = testingx_dep orelse unreachable;
        // testingx builds the suite in ReleaseFast and keeps each imported
        // module's own optimize mode. The exported `mod` follows `-Doptimize`
        // (Debug by default), so the suite gets its own ReleaseFast copy;
        // sharing `mod` would measure safety-checked code.
        const bench_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .fast,
        });
        const bench_options: testingx.BenchOptions = .{
            .name = "bench-mermaid",
            .module = dep.module("testingx"),
            .root_source_file = b.path("bench/bench.zig"),
            .imports = &.{.{ .name = "mermaid", .module = bench_mod }},
            .target = target,
        };
        const run_bench = testingx.addBench(b, bench_options);
        run_bench.addPassthruArgs();
        const bench_step = b.step("bench", "Run mermaid benchmarks");
        bench_step.dependOn(&run_bench.step);

        // A stable binary for profiling: `zig build bench-bin` installs
        // zig-out/bin/bench-mermaid.
        const bench_bin = b.addInstallArtifact(testingx.addBenchExe(b, bench_options), .{});
        const bench_bin_step = b.step("bench-bin", "Install the benchmark binary for profiling");
        bench_bin_step.dependOn(&bench_bin.step);
    }
}
