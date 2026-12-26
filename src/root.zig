//! Mermaid diagrams to SVG in Zig, with no browser and no Node.
//!
//! The pipeline is `preprocess` -> `detect` -> per-diagram parse and layout
//! into an allocator-free `scene` -> `svg.write`. `render` / `renderTo` are
//! thin calls over those layers. The rendering design is documented in
//! `docs/slop/design.md`.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

const pie = @import("diagrams/pie.zig");

pub const detect = @import("detect.zig");
pub const options = @import("options.zig");
pub const Limits = options.Limits;
pub const Options = options.Options;
pub const preprocess = @import("preprocess.zig");
pub const render = @import("render.zig").render;
pub const renderTo = @import("render.zig").renderTo;
pub const scene = @import("scene.zig");
pub const svg = @import("svg.zig");
pub const text = @import("text.zig");
pub const theme = @import("theme.zig");

test {
    _ = text;
    _ = scene;
    _ = theme;
    _ = svg;
    _ = preprocess;
    _ = detect;
    _ = options;
    _ = @import("render.zig");
    _ = pie;
    _ = @import("diagrams/flowchart.zig");
    _ = @import("diagrams/flowchart/model.zig");
    _ = @import("diagrams/flowchart/parser.zig");
    _ = @import("diagrams/sequence.zig");
    _ = @import("diagrams/sequence/model.zig");
    _ = @import("diagrams/sequence/parser.zig");
}

test "render equals the hand-composed scene written through svg" {
    const source = "pie title Pets adopted by volunteers\n" ++
        "    \"Dogs\" : 386\n    \"Cats\" : 85\n    \"Rats\" : 15\n";
    const opts: Options = .{};
    const gpa = testing.allocator;

    // The public path: one call over an internal arena.
    const rendered = try render(gpa, source, opts);
    defer gpa.free(rendered);

    // The hand-composed path: each layer called explicitly, in order.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pre = try preprocess.run(arena, source);
    const kind = switch (detect.detect(pre.text)) {
        .diagram => |kind| kind,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(detect.Kind.pie, kind);
    const sc = try pie.renderScene(arena, pre.text, opts);
    try testing.expect(sc.view_box.isFinite());
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try svg.write(&sc, &out.writer);

    try testing.expectEqualStrings(out.written(), rendered);
}

test "both pie docs examples render end to end" {
    const gpa = testing.allocator;
    const docs = [_][]const u8{
        "pie title Pets adopted by volunteers\n" ++
            "    \"Dogs\" : 386\n    \"Cats\" : 85\n    \"Rats\" : 15\n",
        "---\n" ++
            "config:\n" ++
            "  pie:\n" ++
            "    textPosition: 0.5\n" ++
            "    donutHole: 0.2\n" ++
            "    highlightSlice: Potassium\n" ++
            "  themeVariables:\n" ++
            "    pieOuterStrokeWidth: \"5px\"\n" ++
            "---\n" ++
            "pie showData\n" ++
            "    title Key elements in Product X\n" ++
            "    \"Calcium\" : 42.96\n" ++
            "    \"Potassium\" : 50.05\n" ++
            "    \"Magnesium\" : 10.01\n" ++
            "    \"Iron\" :  5\n",
    };
    const expected = [_][]const u8{
        ">Dogs</text>",
        ">Calcium: 42.96 (40%)</text>",
    };
    for (docs, expected) |source, needle| {
        const bytes = try render(gpa, source, .{});
        defer gpa.free(bytes);
        try testing.expectStringStartsWith(bytes, "<svg xmlns=\"http://www.w3.org/2000/svg\" ");
        try testing.expectStringEndsWith(bytes, "</g></svg>");
        try testing.expect(mem.find(u8, bytes, needle) != null);
        try testing.expect(mem.find(u8, bytes, "NaN") == null);
        try testing.expect(mem.find(u8, bytes, "inf") == null);

        // Deterministic across calls.
        const again = try render(gpa, source, .{});
        defer gpa.free(again);
        try testing.expectEqualStrings(bytes, again);
    }
}

test "renderTo applies to a caller-owned fixed buffer" {
    var buffer: [4096]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try renderTo(
        arena_state.allocator(),
        &writer,
        "pie\n\"a\" : 1\n",
        .{},
    );
    try testing.expectStringStartsWith(writer.buffered(), "<svg ");
}
