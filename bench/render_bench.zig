//! End-to-end render rows: the ten official corpus diagrams, every docs
//! example per diagram kind, and the aggregate rows over both. Setup reads
//! fixtures and probes each row once; the timed loop runs `renderTo` into a
//! fixed 1 MiB buffer with a fresh arena per diagram, mirroring `render`.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const mermaid = @import("mermaid");
const testingx = @import("testingx");

const diagram_table = @import("diagram_table.zig");
const fixtures = @import("fixtures.zig");

pub const official_names = [_][]const u8{
    "flowchart_basic",
    "flowchart_edges",
    "flowchart_labels",
    "flowchart_shapes",
    "flowchart_styles",
    "flowchart_subgraph",
    "sequence_basic",
    "sequence_frames",
    "class_basic",
    "state_basic",
};

pub fn register(b: *testingx.B) !void {
    inline for (official_names) |name| {
        try b.add("Render/official/" ++ name, OfficialRow(name).run);
    }
    try b.add("Render/all-official", runAllOfficial);
    inline for (diagram_table.all) |d| {
        try b.add("Render/docs/" ++ d.name, DocsRow(d.name).run);
    }
    try b.add("Render/docs-all", runAllDocs);
}

/// Timed body shared by every render row: each diagram gets its own arena
/// over the counting allocator (so `--benchmem` sees one render's
/// allocations) and writes into the reused fixed buffer.
pub fn sweep(b: *testingx.B, sources: []const []const u8, buffer: []u8) !void {
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        for (sources) |source| {
            var arena_state: std.heap.ArenaAllocator = .init(b.allocator);
            defer arena_state.deinit();
            var writer: Io.Writer = .fixed(buffer);
            const result = mermaid.renderTo(arena_state.allocator(), &writer, source, .{});
            result catch |err| {
                if (fixtures.isUnsupported(err)) return b.skip();
                print(
                    "bench: {s}: render failed: {s}\n",
                    .{ b.name, @errorName(err) },
                );
                return err;
            };
            sink +%= writer.end;
        }
    }
}

fn OfficialRow(comptime name: []const u8) type {
    return struct {
        fn run(b: *testingx.B) anyerror!void {
            var setup_state: std.heap.ArenaAllocator = .init(b.allocator);
            defer setup_state.deinit();
            const setup_arena = setup_state.allocator();
            const source = try fixtures.loadOfficial(b, setup_arena, name);
            const buffer = try setup_arena.alloc(u8, fixtures.render_buffer_bytes);
            const label = "Render/official/" ++ name;
            if (!try fixtures.probeRenderable(setup_arena, buffer, label, source)) {
                return b.skip();
            }
            b.setBytes(@intCast(source.len));
            const hidden_source = b.blackBox(source);
            const sources = [_][]const u8{hidden_source};
            try sweep(b, &sources, buffer);
        }
    };
}

fn DocsRow(comptime name: []const u8) type {
    return struct {
        fn run(b: *testingx.B) anyerror!void {
            var setup_state: std.heap.ArenaAllocator = .init(b.allocator);
            defer setup_state.deinit();
            const setup_arena = setup_state.allocator();
            const examples = try fixtures.loadDocs(b, setup_arena, name);
            if (examples.len == 0) {
                print("bench: docs fixture for {s} has no examples\n", .{name});
                return error.EmptyDocsFixture;
            }
            const buffer = try setup_arena.alloc(u8, fixtures.render_buffer_bytes);
            const label = "Render/docs/" ++ name;
            if (!try fixtures.probeRenderable(setup_arena, buffer, label, examples[0])) {
                return b.skip();
            }
            var total: usize = 0;
            for (examples) |example| total += example.len;
            b.setBytes(@intCast(total));
            const hidden = b.blackBox(examples);
            try sweep(b, hidden, buffer);
        }
    };
}

fn runAllOfficial(b: *testingx.B) anyerror!void {
    var setup_state: std.heap.ArenaAllocator = .init(b.allocator);
    defer setup_state.deinit();
    const setup_arena = setup_state.allocator();
    const buffer = try setup_arena.alloc(u8, fixtures.render_buffer_bytes);

    var supported: std.ArrayList([]const u8) = .empty;
    var total: usize = 0;
    inline for (official_names) |name| {
        const source = try fixtures.loadOfficial(b, setup_arena, name);
        const label = "Render/all-official/" ++ name;
        if (try fixtures.probeRenderable(setup_arena, buffer, label, source)) {
            try supported.append(setup_arena, source);
            total += source.len;
        }
    }
    if (supported.items.len == 0) return b.skip();
    b.setBytes(@intCast(total));
    const hidden = b.blackBox(supported.items);
    try sweep(b, hidden, buffer);
}

fn runAllDocs(b: *testingx.B) anyerror!void {
    var setup_state: std.heap.ArenaAllocator = .init(b.allocator);
    defer setup_state.deinit();
    const setup_arena = setup_state.allocator();
    const buffer = try setup_arena.alloc(u8, fixtures.render_buffer_bytes);

    var sources: std.ArrayList([]const u8) = .empty;
    var total: usize = 0;
    inline for (diagram_table.all) |d| {
        const examples = try fixtures.loadDocs(b, setup_arena, d.name);
        if (examples.len == 0) {
            print("bench: docs fixture for {s} has no examples\n", .{d.name});
            return error.EmptyDocsFixture;
        }
        const label = "Render/docs-all/" ++ d.name;
        if (try fixtures.probeRenderable(setup_arena, buffer, label, examples[0])) {
            try sources.appendSlice(setup_arena, examples);
            for (examples) |example| total += example.len;
        }
    }
    if (sources.items.len == 0) return b.skip();
    b.setBytes(@intCast(total));
    const hidden = b.blackBox(sources.items);
    try sweep(b, hidden, buffer);
}
