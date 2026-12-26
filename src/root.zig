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

const diagram_agentflow = @import("diagrams/agentflow.zig");
const diagram_architecture = @import("diagrams/architecture.zig");
const diagram_block = @import("diagrams/block.zig");
const diagram_c4 = @import("diagrams/c4.zig");
const diagram_class = @import("diagrams/class.zig");
const diagram_cynefin = @import("diagrams/cynefin.zig");
const diagram_er = @import("diagrams/er.zig");
const diagram_eventmodeling = @import("diagrams/eventmodeling.zig");
const diagram_flowchart = @import("diagrams/flowchart.zig");
const diagram_gantt = @import("diagrams/gantt.zig");
const diagram_git = @import("diagrams/git.zig");
const diagram_info = @import("diagrams/info.zig");
const diagram_ishikawa = @import("diagrams/ishikawa.zig");
const diagram_journey = @import("diagrams/journey.zig");
const diagram_kanban = @import("diagrams/kanban.zig");
const diagram_mindmap = @import("diagrams/mindmap.zig");
const diagram_packet = @import("diagrams/packet.zig");
const diagram_pie = @import("diagrams/pie.zig");
const diagram_quadrant = @import("diagrams/quadrant.zig");
const diagram_radar = @import("diagrams/radar.zig");
const diagram_railroad = @import("diagrams/railroad.zig");
const diagram_requirement = @import("diagrams/requirement.zig");
const diagram_sankey = @import("diagrams/sankey.zig");
const diagram_sequence = @import("diagrams/sequence.zig");
const diagram_state = @import("diagrams/state.zig");
const diagram_swimlane = @import("diagrams/swimlane.zig");
const diagram_timeline = @import("diagrams/timeline.zig");
const diagram_treemap = @import("diagrams/treemap.zig");
const diagram_treeview = @import("diagrams/treeview.zig");
const diagram_usecase = @import("diagrams/usecase.zig");
const diagram_venn = @import("diagrams/venn.zig");
const diagram_wardley = @import("diagrams/wardley.zig");
const diagram_xychart = @import("diagrams/xychart.zig");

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

/// Per-diagram modules, exposed for in-repo phase benchmarks and tests.
/// Consumers should use `render` / `renderTo`; these entry points are not a
/// stability promise.
pub const diagrams = struct {
    pub const agentflow = diagram_agentflow;
    pub const architecture = diagram_architecture;
    pub const block = diagram_block;
    pub const c4 = diagram_c4;
    pub const class = diagram_class;
    pub const cynefin = diagram_cynefin;
    pub const er = diagram_er;
    pub const eventmodeling = diagram_eventmodeling;
    pub const flowchart = diagram_flowchart;
    pub const gantt = diagram_gantt;
    pub const git = diagram_git;
    pub const info = diagram_info;
    pub const ishikawa = diagram_ishikawa;
    pub const journey = diagram_journey;
    pub const kanban = diagram_kanban;
    pub const mindmap = diagram_mindmap;
    pub const packet = diagram_packet;
    pub const pie = diagram_pie;
    pub const quadrant = diagram_quadrant;
    pub const radar = diagram_radar;
    pub const railroad = diagram_railroad;
    pub const requirement = diagram_requirement;
    pub const sankey = diagram_sankey;
    pub const sequence = diagram_sequence;
    pub const state = diagram_state;
    pub const swimlane = diagram_swimlane;
    pub const timeline = diagram_timeline;
    pub const treemap = diagram_treemap;
    pub const treeview = diagram_treeview;
    pub const usecase = diagram_usecase;
    pub const venn = diagram_venn;
    pub const wardley = diagram_wardley;
    pub const xychart = diagram_xychart;
};

test {
    _ = text;
    _ = scene;
    _ = theme;
    _ = svg;
    _ = preprocess;
    _ = detect;
    _ = options;
    _ = @import("render.zig");
    _ = diagram_pie;
    _ = @import("diagrams/flowchart.zig");
    _ = @import("diagrams/flowchart/model.zig");
    _ = @import("diagrams/flowchart/parser.zig");
    _ = @import("diagrams/sequence.zig");
    _ = @import("diagrams/sequence/model.zig");
    _ = @import("diagrams/sequence/parser.zig");
    _ = @import("diagrams/sequence/colors.zig");
    _ = @import("diagrams/sequence/config.zig");
    _ = @import("diagrams/agentflow.zig");
    _ = @import("diagrams/architecture.zig");
    _ = @import("diagrams/block.zig");
    _ = @import("diagrams/c4.zig");
    _ = @import("diagrams/class.zig");
    _ = @import("diagrams/cynefin.zig");
    _ = @import("diagrams/er.zig");
    _ = @import("diagrams/eventmodeling.zig");
    _ = @import("diagrams/gantt.zig");
    _ = @import("diagrams/git.zig");
    _ = @import("diagrams/info.zig");
    _ = @import("diagrams/ishikawa.zig");
    _ = @import("diagrams/journey.zig");
    _ = @import("diagrams/kanban.zig");
    _ = @import("diagrams/mindmap.zig");
    _ = @import("diagrams/packet.zig");
    _ = @import("diagrams/quadrant.zig");
    _ = @import("diagrams/radar.zig");
    _ = @import("diagrams/railroad.zig");
    _ = @import("diagrams/requirement.zig");
    _ = @import("diagrams/sankey.zig");
    _ = @import("diagrams/state.zig");
    _ = @import("diagrams/swimlane.zig");
    _ = @import("diagrams/timeline.zig");
    _ = @import("diagrams/treemap.zig");
    _ = @import("diagrams/treeview.zig");
    _ = @import("diagrams/usecase.zig");
    _ = @import("diagrams/venn.zig");
    _ = @import("diagrams/wardley.zig");
    _ = @import("diagrams/xychart.zig");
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
    const sc = try diagram_pie.renderScene(arena, pre.text, opts);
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
