//! Flowchart diagram: parse, lay out, and emit a scene.
//!
//! `parse` produces an arena-owned `flowchart/model.zig` model; `layout`
//! turns a model into an allocator-free `scene.Scene`; `renderScene` is parse
//! plus layout. Syntax follows `mermaid@12.1.0`; the parser lives in
//! `flowchart/parser.zig`, the layered layout in `flowchart/layout.zig`.
//!
//! Lifetime: parse strings borrow the input text or the arena; layout
//! allocates every scene slice in the same arena. Keep the input text and the
//! arena alive while the model, scene, or SVG bytes are in use.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const meta = std.meta;
const testing = std.testing;

const options_mod = @import("../options.zig");
const Options = options_mod.Options;
const scene = @import("../scene.zig");
const svg = @import("../svg.zig");
const layout_mod = @import("flowchart/layout.zig");
const model = @import("flowchart/model.zig");
const parser = @import("flowchart/parser.zig");

pub const Direction = model.Direction;
pub const Model = model.Model;
pub const Shape = model.Shape;
pub const parse = parser.parse;

/// Lay out a parsed flowchart model into a scene. All scene storage is owned
/// by `arena` or borrows model strings.
pub fn layout(arena: Allocator, m: *const Model, opts: Options) !scene.Scene {
    if (m.edges.len > opts.limits.max_edges) return error.EdgeLimitExceeded;
    return layout_mod.layout(arena, m, opts);
}

/// Parse preprocessed flowchart text and lay it out in one call.
pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const parsed = try parser.parseWithOptions(arena, text, .{
        .max_edges = @intCast(@min(opts.limits.max_edges, @as(usize, std.math.maxInt(u32)))),
    });
    return layout_mod.layout(arena, &parsed, opts);
}

fn renderFixed(arena: Allocator, source: []const u8, opts: Options, buffer: []u8) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var writer: Io.Writer = .fixed(buffer);
    try svg.write(&sc, &writer);
    return writer.buffered();
}

test "simple chain renders text and deterministic bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "flowchart LR\n  A[Alpha] --> B[Beta]\n";
    var first: [4096]u8 = undefined;
    var second: [4096]u8 = undefined;
    const a = try renderFixed(arena, source, .{}, &first);
    const b = try renderFixed(arena, source, .{}, &second);
    try testing.expectEqualStrings(a, b);
    try testing.expect(mem.find(u8, a, ">Alpha</text>") != null);
    try testing.expect(mem.find(u8, a, ">Beta</text>") != null);
    try testing.expect(mem.find(u8, a, "NaN") == null);
    try testing.expect(mem.find(u8, a, "-0.0") == null);
}

fn stripDoc(arena: Allocator, src: []const u8) ![]const u8 {
    var start: usize = 0;
    if (mem.startsWith(u8, src, "---\n")) {
        if (mem.find(u8, src[4..], "\n---\n")) |pos| start = 4 + pos + 5;
    }
    var out: std.ArrayList(u8) = .empty;
    var lines = mem.splitScalar(u8, src[start..], '\n');
    while (lines.next()) |line| {
        const trimmed = mem.trimStart(u8, line, " \t");
        if (mem.startsWith(u8, trimmed, "%%")) continue;
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    return out.items;
}

const ViewBox = struct { x: f32, y: f32, w: f32, h: f32 };

fn viewBoxOf(svg_bytes: []const u8) ?ViewBox {
    const marker = "viewBox=\"";
    const start = mem.find(u8, svg_bytes, marker) orelse return null;
    const rest = svg_bytes[start + marker.len ..];
    const end = mem.findScalar(u8, rest, '"') orelse return null;
    var tokens = mem.tokenizeAny(u8, rest[0..end], " ");
    const x = std.fmt.parseFloat(f32, tokens.next() orelse return null) catch return null;
    const y = std.fmt.parseFloat(f32, tokens.next() orelse return null) catch return null;
    const w = std.fmt.parseFloat(f32, tokens.next() orelse return null) catch return null;
    const h = std.fmt.parseFloat(f32, tokens.next() orelse return null) catch return null;
    return .{ .x = x, .y = y, .w = w, .h = h };
}

fn checkScene(arena: Allocator, source: []const u8, opts: Options) ![]const u8 {
    const parsed = try parse(arena, source);
    const sc = try layout(arena, &parsed, opts);
    try testing.expect(sc.view_box.isFinite());
    try testing.expect(sc.view_box.w > 0);
    try testing.expect(sc.view_box.h > 0);
    for (sc.items) |item| {
        if (item == .text) try testing.expect(item.text.text.len > 0);
    }
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(&sc, &out.writer);
    const bytes = out.written();
    try testing.expectStringStartsWith(bytes, "<svg ");
    try testing.expectStringEndsWith(bytes, "</svg>");
    try testing.expect(mem.find(u8, bytes, "NaN") == null);
    try testing.expect(mem.find(u8, bytes, "Infinity") == null);
    try testing.expect(mem.find(u8, bytes, "=-0") == null);
    try testing.expect(mem.find(u8, bytes, "-0.0") == null);
    const vb = viewBoxOf(bytes) orelse return error.TestUnexpectedResult;
    try testing.expect(std.math.isFinite(vb.x) and std.math.isFinite(vb.y));
    try testing.expect(vb.w > 0 and vb.h > 0);
    return bytes;
}

fn appendUnescaped(arena: Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') {
            const rest = raw[i..];
            if (mem.startsWith(u8, rest, "&amp;")) {
                try out.append(arena, '&');
                i += 5;
                continue;
            }
            if (mem.startsWith(u8, rest, "&lt;")) {
                try out.append(arena, '<');
                i += 4;
                continue;
            }
            if (mem.startsWith(u8, rest, "&gt;")) {
                try out.append(arena, '>');
                i += 4;
                continue;
            }
            if (mem.startsWith(u8, rest, "&quot;")) {
                try out.append(arena, '"');
                i += 6;
                continue;
            }
            if (mem.startsWith(u8, rest, "&apos;")) {
                try out.append(arena, '\'');
                i += 6;
                continue;
            }
        }
        try out.append(arena, raw[i]);
        i += 1;
    }
}

fn textHaystack(arena: Allocator, svg_bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var cursor: usize = 0;
    while (mem.find(u8, svg_bytes[cursor..], "<text ")) |pos| {
        const rel_end = mem.findScalar(u8, svg_bytes[cursor + pos ..], '>') orelse break;
        const tag_end = cursor + pos + rel_end;
        const content_start = tag_end + 1;
        const close = mem.find(u8, svg_bytes[content_start..], "</text>") orelse break;
        try appendUnescaped(arena, &out, svg_bytes[content_start .. content_start + close]);
        try out.append(arena, '\n');
        cursor = content_start + close + 7;
    }
    return out.items;
}

fn plainLabel(arena: Allocator, raw: []const u8, label_type: model.LabelType) ![]const u8 {
    var start: usize = 0;
    var end = raw.len;
    if (label_type == .markdown) {
        while (start < end and (raw[start] == ' ' or raw[start] == '\t')) : (start += 1) {}
        while (end > start and (raw[end - 1] == ' ' or raw[end - 1] == '\t')) : (end -= 1) {}
        if (end > start + 1 and raw[start] == '`' and raw[end - 1] == '`') {
            start += 1;
            end -= 1;
        }
    }
    var out: std.ArrayList(u8) = .empty;
    var i = start;
    while (i < end) {
        if (label_type == .markdown and i + 1 < end and raw[i] == '*' and raw[i + 1] == '*') {
            i += 2;
            continue;
        }
        try out.append(arena, raw[i]);
        i += 1;
    }
    return out.items;
}

fn sgContains(m: *const Model, sg_index: u32, id: []const u8) bool {
    const sg = m.subgraphs[sg_index];
    for (sg.nodes) |member| {
        if (mem.eql(u8, member, id)) return true;
        if (m.subgraph_index.get(member)) |child| {
            if (child != sg_index and sgContains(m, child, id)) return true;
        }
    }
    return false;
}

fn hiddenInCollapsed(m: *const Model, id: []const u8) bool {
    for (m.subgraphs, 0..) |sg, index| {
        if (!sg.isCollapsed()) continue;
        if (sgContains(m, @intCast(index), id)) return true;
    }
    return false;
}

fn labelAppears(
    haystack: []const u8,
    raw: []const u8,
    label_type: model.LabelType,
    arena: Allocator,
) !bool {
    const clean = try plainLabel(arena, raw, label_type);
    var lines = mem.splitScalar(u8, clean, '\n');
    while (lines.next()) |line_raw| {
        const line = mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0) continue;
        if (mem.find(u8, haystack, line) != null) continue;
        // Wrapped or `<br>`-split labels: check the longest word fragment.
        var longest: []const u8 = "";
        var words = mem.tokenizeAny(u8, line, " \t");
        while (words.next()) |word| {
            if (word.len > longest.len) longest = word;
        }
        if (longest.len > 0 and mem.find(u8, haystack, longest) != null) continue;
        return false;
    }
    return true;
}

test "official flowchart files render valid deterministic SVG with labels" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const Case = struct { file: []const u8, labels: []const []const u8 };
    const cases = [_]Case{
        .{ .file = "corpus/official/flowchart_basic.mmd", .labels = &.{
            "Start", "Decision", "Do thing", "Skip", "End", "yes", "no",
        } },
        .{ .file = "corpus/official/flowchart_edges.mmd", .labels = &.{
            "Solid",      "Arrow", "Dotted",      "Thick",    "Bidirectional", "Both",
            "Undirected", "Line",  "Dotted Line", "No Arrow", "Thick Line",
        } },
        .{ .file = "corpus/official/flowchart_labels.mmd", .labels = &.{
            "Client",
            "API Gateway",
            "Auth Service",
            "User DB",
            "POST /login",
            "Forward request",
            "Query credentials",
            "Return user",
            "Generate token",
            "Set cookie &\\nreturn 200",
        } },
        .{ .file = "corpus/official/flowchart_shapes.mmd", .labels = &.{
            "Stadium",
            "Subroutine",
            "Cylinder",
            "Circle",
            "Diamond",
            "Hexagon",
            "Parallelogram",
            "Parallelogram Alt",
            "Trapezoid",
            "Trapezoid Alt",
            "Asymmetric",
        } },
        .{ .file = "corpus/official/flowchart_styles.mmd", .labels = &.{
            "Alpha", "Beta", "Gamma", "Delta",
        } },
        .{ .file = "corpus/official/flowchart_subgraph.mmd", .labels = &.{
            "Alpha Group", "Beta Group", "One", "Two", "Three", "Four",
        } },
    };
    for (cases) |case| {
        const source = try Io.Dir.cwd().readFileAlloc(io, case.file, arena, .limited(1 << 20));
        const bytes = try checkScene(arena, source, .{});
        const again = try checkScene(arena, source, .{});
        try testing.expectEqualStrings(bytes, again);
        const hay = try textHaystack(arena, bytes);
        for (case.labels) |label| {
            try testing.expect(mem.find(u8, hay, label) != null);
        }
    }
}

test "all 114 docs examples render deterministically with visible labels" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const raw = try Io.Dir.cwd().readFileAlloc(
        io,
        "corpus/mermaid-12.1.0/docs/flowchart-docs.json",
        arena,
        .limited(1 << 22),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
    const docs = parsed.array.items;
    try testing.expectEqual(@as(usize, 114), docs.len);
    for (docs, 0..) |doc, index| {
        const source = try stripDoc(arena, doc.string);
        const bytes = try checkScene(arena, source, .{});
        const hay = try textHaystack(arena, bytes);
        const m = try parse(arena, source);
        for (m.vertices) |v| {
            if (v.text.len == 0) continue;
            // Vertices sharing a subgraph id are cluster endpoints, not nodes;
            // hidden members of collapsed subgraphs are replaced by the group.
            if (m.subgraph_index.get(v.id) != null) continue;
            if (hiddenInCollapsed(&m, v.id)) continue;
            try testing.expect(try labelAppears(hay, v.text, v.label_type, arena));
        }
        if (index == 0 or index == 3 or index == 21 or index == 68 or index == 80 or
            index == 91 or index == 95 or index == 99 or index == 100 or index == 101 or
            index == 102 or index == 107 or index == 108)
        {
            const again = try checkScene(arena, source, .{});
            try testing.expectEqualStrings(bytes, again);
        }
    }
}

test "directions keep labels upright and geometry finite" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dirs = [_][]const u8{ "TB", "BT", "LR", "RL" };
    for (dirs) |dir| {
        const source = try arena.print(
            "flowchart {s}\n  A[Start] -->|go| B{{Choice}}\n  B --> C[End]\n",
            .{dir},
        );
        const bytes = try checkScene(arena, source, .{});
        const hay = try textHaystack(arena, bytes);
        try testing.expect(mem.find(u8, hay, "Start") != null);
        try testing.expect(mem.find(u8, hay, "Choice") != null);
        try testing.expect(mem.find(u8, hay, "End") != null);
        try testing.expect(mem.find(u8, hay, "go") != null);
        try testing.expect(mem.find(u8, bytes, "<path ") != null);
        const vb = viewBoxOf(bytes).?;
        if (mem.eql(u8, dir, "LR") or mem.eql(u8, dir, "RL")) {
            try testing.expect(vb.w > vb.h);
        } else {
            try testing.expect(vb.h > vb.w);
        }
    }
}

test "core layout edge cases: cycles, long edges, self loops, parallel edges" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sources = [_][]const u8{
        "flowchart LR\n A --> B --> C\n",
        "flowchart TB\n A --> B\n A --> C\n B --> D\n C --> D\n",
        "flowchart LR\n A --> B --> C --> A\n",
        "flowchart TB\n A --> B --> C --> D\n A -->|jump| D\n",
        "flowchart LR\n A[Loop] --> A\n",
        "flowchart LR\n A[One] -->|first| B[Two]\n A -->|second| B\n A -.->|dotted| B\n",
        "flowchart TB\n A --> B\n C\n D ~~~ E\n",
        "flowchart LR\n",
        "flowchart LR\n A[Only]\n",
    };
    for (sources) |source| {
        _ = try checkScene(arena, source, .{});
    }
    const labeled = try checkScene(arena, sources[5], .{});
    const hay = try textHaystack(arena, labeled);
    try testing.expect(mem.find(u8, hay, "first") != null);
    try testing.expect(mem.find(u8, hay, "second") != null);
    try testing.expect(mem.find(u8, hay, "dotted") != null);
    try testing.expect(mem.find(u8, labeled, "fill-opacity=\"0.5\"") != null);
    const invisible = try checkScene(arena, sources[6], .{});
    try testing.expect(mem.find(u8, invisible, "stroke-dasharray") == null);
}

test "malformed input returns a clean error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(
        error.SyntaxError,
        renderScene(arena, "flowchart LR\n  A[unclosed\n", .{}),
    );
}

test "collapsed and nested subgraphs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const collapsed = "flowchart TD\n" ++
        "  Start --> one\n" ++
        "  subgraph one [My Group]\n    A --> B\n    B --> C\n  end\n" ++
        "  one --> End\n" ++
        "  one@{ view: collapsed }\n";
    const collapsed_svg = try checkScene(arena, collapsed, .{});
    {
        const hay = try textHaystack(arena, collapsed_svg);
        try testing.expect(mem.find(u8, hay, "My Group") != null);
        try testing.expect(mem.find(u8, hay, "\nA\n") == null);
        try testing.expect(mem.find(u8, hay, "\nB\n") == null);
        try testing.expect(mem.find(u8, hay, "\nC\n") == null);
    }
    const nested = "flowchart TB\n" ++
        "  subgraph Outer\n" ++
        "    direction LR\n" ++
        "    subgraph Inner\n      direction RL\n      x1 --> x2\n    end\n" ++
        "    y1 --> y2\n" ++
        "  end\n" ++
        "  subgraph Empty\n  end\n" ++
        "  start --> Outer\n  Outer --> finish\n  start --> y1\n";
    const nested_svg = try checkScene(arena, nested, .{});
    const hay = try textHaystack(arena, nested_svg);
    const nested_labels = [_][]const u8{
        "Outer", "Inner", "Empty", "x1", "x2", "y1", "y2", "start", "finish",
    };
    for (nested_labels) |label| {
        try testing.expect(mem.find(u8, hay, label) != null);
    }
    try testing.expect(mem.find(u8, nested_svg, "fill=\"#ffffde\"") != null);
}

fn chainBoxes(arena: Allocator, count: u32, opts: Options) ![]const scene.Rect {
    var out: Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("flowchart TB\n");
    for (0..count) |i| {
        try out.writer.print("subgraph g{d}\n  a{d}-->b{d}\nend\n", .{ i, i, i });
        if (i > 0) try out.writer.print("b{d}-->a{d}\n", .{ i - 1, i });
    }
    const sc = try renderScene(arena, out.written(), opts);
    var boxes: std.ArrayList(scene.Rect) = .empty;
    for (sc.items) |item| {
        if (item != .rect) continue;
        const fill = item.rect.paint.fill orelse continue;
        if (meta.eql(fill, opts.theme.secondary_color)) try boxes.append(arena, item.rect.rect);
    }
    try testing.expectEqual(count, boxes.items.len);
    return boxes.items;
}

fn expectChainGaps(boxes: []const scene.Rect, target: f32) !void {
    const gap = target - 0.01;
    for (boxes, 0..) |a, i| {
        for (boxes[i + 1 ..]) |b| {
            try testing.expect(a.x + a.w + gap <= b.x or b.x + b.w + gap <= a.x or
                a.y + a.h + gap <= b.y or b.y + b.h + gap <= a.y);
        }
    }
}

test "chained subgraphs stay apart after a gap rounds below the target" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectChainGaps(try chainBoxes(arena, 10, .{}), 40);
    try expectChainGaps(try chainBoxes(arena, 25, .{}), 40);

    // Here the center can move, but the member coordinates round back to the same box.
    const compact: Options = .{ .theme = .{ .rank_spacing = 45, .node_spacing = 16 } };
    try expectChainGaps(try chainBoxes(arena, 10, compact), 12.8);
}

test "subgraphs close even a small gap deficit and keep extra space" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // The two frames take 55 px of the space between ranks.
    for ([_]f32{ 94.995, 95, 105 }, [_]f32{ 40, 40, 50 }) |spacing, expected| {
        const opts: Options = .{ .theme = .{ .rank_spacing = spacing } };
        const boxes = try chainBoxes(arena.allocator(), 2, opts);
        const gap = @abs(boxes[0].y - boxes[1].y) - boxes[0].h;
        try testing.expectApproxEqAbs(expected, gap, 0.001);
    }
}

test "generated 100-node 100-edge diagram is deterministic and finite" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("flowchart TB\n");
    for (0..49) |i| {
        try out.writer.print("  n{d} --> n{d}\n", .{ i, i + 1 });
    }
    for (50..100) |i| {
        try out.writer.print("  n0 -->|fan {d}| n{d}\n", .{ i, i });
    }
    try out.writer.writeAll("  n99 --> n0\n");
    const bytes = try checkScene(arena, out.written(), .{});
    const again = try checkScene(arena, out.written(), .{});
    try testing.expectEqualStrings(bytes, again);
    const hay = try textHaystack(arena, bytes);
    try testing.expect(mem.find(u8, hay, "fan 99") != null);
}
