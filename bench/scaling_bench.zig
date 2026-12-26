//! Generated scaling rows: larger inputs whose cost should stay linear.
//! Flowchart and sequence sweep several sizes to expose O(n^2) behavior; the
//! remaining rows give one larger chart, tree, and git input each.

const std = @import("std");
const Allocator = std.mem.Allocator;

const testingx = @import("testingx");

const fixtures = @import("fixtures.zig");
const render_bench = @import("render_bench.zig");

const Gen = enum { flowchart, sequence, pie, mindmap, treeview, git, timeline, xychart };

const ScalingSpec = struct {
    gen: Gen,
    n: usize,
    name: []const u8,
};

const scaling_rows = [_]ScalingSpec{
    .{ .gen = .flowchart, .n = 10, .name = "flowchart/N10" },
    .{ .gen = .flowchart, .n = 50, .name = "flowchart/N50" },
    .{ .gen = .flowchart, .n = 100, .name = "flowchart/N100" },
    .{ .gen = .flowchart, .n = 500, .name = "flowchart/N500" },
    .{ .gen = .sequence, .n = 10, .name = "sequence/N10" },
    .{ .gen = .sequence, .n = 50, .name = "sequence/N50" },
    .{ .gen = .sequence, .n = 100, .name = "sequence/N100" },
    .{ .gen = .pie, .n = 50, .name = "pie/N50" },
    .{ .gen = .mindmap, .n = 100, .name = "mindmap/N100" },
    .{ .gen = .treeview, .n = 100, .name = "treeview/N100" },
    .{ .gen = .git, .n = 100, .name = "git/N100" },
    .{ .gen = .timeline, .n = 50, .name = "timeline/N50" },
    .{ .gen = .xychart, .n = 60, .name = "xychart/N60" },
};

pub fn register(b: *testingx.B) !void {
    inline for (scaling_rows) |spec| {
        try b.add("Render/scaling/" ++ spec.name, ScalingRow(spec.gen, spec.n).run);
    }
}

fn ScalingRow(comptime gen: Gen, comptime n: usize) type {
    return struct {
        fn run(b: *testingx.B) anyerror!void {
            var setup_state: std.heap.ArenaAllocator = .init(b.allocator);
            defer setup_state.deinit();
            const setup_arena = setup_state.allocator();
            const source = try generate(gen, n, setup_arena);
            const buffer = try setup_arena.alloc(u8, fixtures.render_buffer_bytes);
            const label = "Render/scaling/" ++ @tagName(gen) ++ "/N";
            if (!try fixtures.probeRenderable(setup_arena, buffer, label, source)) {
                return b.skip();
            }
            b.setBytes(@intCast(source.len));
            const hidden_source = b.blackBox(source);
            const sources = [_][]const u8{hidden_source};
            try render_bench.sweep(b, &sources, buffer);
        }
    };
}

fn generate(comptime gen: Gen, comptime n: usize, arena: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (gen) {
        .flowchart => try genFlowchart(arena, &out, n),
        .sequence => try genSequence(arena, &out, n),
        .pie => try genPie(arena, &out, n),
        .mindmap => try genMindmap(arena, &out, n),
        .treeview => try genTreeview(arena, &out, n),
        .git => try genGit(arena, &out, n),
        .timeline => try genTimeline(arena, &out, n),
        .xychart => try genXychart(arena, &out, n),
    }
    return out.items;
}

/// N nodes and N edges: a chain for the first half, a fan from `n0` to the
/// second half, and a back edge that forces cycle breaking.
fn genFlowchart(arena: Allocator, out: *std.ArrayList(u8), n: usize) !void {
    try out.appendSlice(arena, "flowchart TB\n");
    for (0..n) |i| {
        try out.print(arena, "  n{d}[\"Node {d}\"]\n", .{ i, i });
    }
    const half = n / 2;
    for (0..half - 1) |i| {
        try out.print(arena, "  n{d} --> n{d}\n", .{ i, i + 1 });
    }
    for (half..n) |i| {
        try out.print(arena, "  n0 --> n{d}\n", .{i});
    }
    try out.print(arena, "  n{d} --> n0\n", .{n - 1});
}

fn genSequence(arena: Allocator, out: *std.ArrayList(u8), n: usize) !void {
    try out.appendSlice(arena, "sequenceDiagram\n  participant A\n  participant B\n");
    for (0..n) |i| {
        if (i % 2 == 0) {
            try out.print(arena, "  A->>B: Message {d}\n", .{i});
        } else {
            try out.print(arena, "  B->>A: Message {d}\n", .{i});
        }
    }
}

fn genPie(arena: Allocator, out: *std.ArrayList(u8), n: usize) !void {
    try out.print(arena, "pie title {d} slices\n", .{n});
    for (0..n) |i| {
        try out.print(arena, "    \"Slice {d}\" : {d}\n", .{ i, i + 1 });
    }
}

/// Exactly N nodes: one root, 20 branches, and the remaining leaves spread
/// four per branch.
fn genMindmap(arena: Allocator, out: *std.ArrayList(u8), n: usize) !void {
    try out.appendSlice(arena, "mindmap\n  root((Root))\n");
    const branches: usize = 20;
    const leaves = n - 1 - branches;
    var placed: usize = 0;
    for (0..branches) |b| {
        try out.print(arena, "    Branch {d}\n", .{b});
        const take = @min(4, leaves - placed);
        for (0..take) |l| {
            try out.print(arena, "      Leaf {d}-{d}\n", .{ b, l });
            placed += 1;
        }
    }
}

/// Exactly N nodes: 10 directories, each with N/10 - 1 files.
fn genTreeview(arena: Allocator, out: *std.ArrayList(u8), n: usize) !void {
    try out.appendSlice(arena, "treeView-beta\n");
    const dirs: usize = 10;
    const files_per = n / dirs - 1;
    for (0..dirs) |d| {
        const last_dir = d + 1 == dirs;
        try out.print(arena, "{s} dir{d}/\n", .{ if (last_dir) "└──" else "├──", d });
        const prefix = if (last_dir) "    " else "│   ";
        for (0..files_per) |f| {
            const last_file = f + 1 == files_per;
            try out.print(
                arena,
                "{s}{s} file{d}_{d}.txt\n",
                .{ prefix, if (last_file) "└──" else "├──", d, f },
            );
        }
    }
}

fn genGit(arena: Allocator, out: *std.ArrayList(u8), n: usize) !void {
    try out.appendSlice(arena, "gitGraph\n");
    const half = n / 2;
    for (0..half) |_| try out.appendSlice(arena, "   commit\n");
    try out.appendSlice(arena, "   branch feature\n   checkout feature\n");
    for (half..n) |_| try out.appendSlice(arena, "   commit\n");
    try out.appendSlice(arena, "   checkout main\n   commit\n   merge feature\n");
}

fn genTimeline(arena: Allocator, out: *std.ArrayList(u8), n: usize) !void {
    try out.appendSlice(arena, "timeline\n");
    for (0..n) |i| {
        try out.print(arena, "    19{d:0>2} : Event {d}\n", .{ 50 + i, i });
    }
}

fn genXychart(arena: Allocator, out: *std.ArrayList(u8), n: usize) !void {
    try out.appendSlice(arena, "xychart\n    title \"Generated bars\"\n    x-axis [");
    for (0..n) |i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.print(arena, "c{d}", .{i});
    }
    try out.print(arena, "]\n    y-axis \"Value\" 0 --> {d}\n    bar [", .{n});
    for (0..n) |i| {
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.print(arena, "{d}", .{i + 1});
    }
    try out.appendSlice(arena, "]\n");
}
