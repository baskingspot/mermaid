//! Swimlane diagram: a flowchart whose top-level subgraphs are lanes.
//!
//! `swimlane-beta` is flowchart surface syntax: nodes, edges, shapes, styles,
//! `classDef`/`class`/`:::`, `accTitle`/`accDescr`, and `subgraph ... end`
//! blocks for the lanes. The flowchart parser already accepts the
//! `swimlane-beta` header and builds the same `Model`, so this module parses
//! with `flowchart.parse` and lays out with `flowchart.layout`.
//!
//! Lane rendering: every visible subgraph is emitted as a cluster box with
//! its title in a band at the top, and its members sit inside the box. Lanes
//! are positioned by the layered layout around their members rather than as
//! full-height parallel columns; sibling lanes therefore do not overlap but
//! their boxes follow the members' rank span. Observed limitations:
//! - all lanes share the cluster paint (`Theme.secondary_color` /
//!   `Theme.secondary_border`) unless a `classDef`/`style` names the lane;
//! - a `direction` inside a lane is ignored at render time (the top-level
//!   direction orients every lane, matching the shared layout);
//! - nodes outside every lane are laid out without a lane frame.
//!
//! Lifetime: parse output borrows `text` or the caller's arena; layout
//! allocates all scene storage in the same arena. The arena and text must
//! outlive the model, scene, and SVG bytes.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

const Options = @import("../options.zig").Options;
const scene = @import("../scene.zig");
const svg = @import("../svg.zig");
const flowchart = @import("flowchart.zig");
const LabelType = @import("flowchart/model.zig").LabelType;

pub const Direction = flowchart.Direction;
pub const Model = flowchart.Model;
pub const parse = flowchart.parse;
pub const Shape = flowchart.Shape;

/// Lay out a parsed swimlane model (a flowchart model) into a scene.
pub fn layout(arena: Allocator, m: *const Model, opts: Options) !scene.Scene {
    return flowchart.layout(arena, m, opts);
}

/// Parse preprocessed swimlane text and lay it out in one call.
pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    return flowchart.renderScene(arena, text, opts);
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

fn colorEql(a: scene.Color, b: scene.Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
}

fn rectsOverlap(a: scene.Rect, b: scene.Rect) bool {
    const eps: f32 = 0.01;
    if (a.x + a.w <= b.x + eps or b.x + b.w <= a.x + eps) return false;
    if (a.y + a.h <= b.y + eps or b.y + b.h <= a.y + eps) return false;
    return true;
}

const LaneReport = struct {
    lanes: []const scene.Rect,
    text: []const u8,
};

fn inspectScene(arena: Allocator, sc: *const scene.Scene, opts: Options) !LaneReport {
    var lanes: std.ArrayList(scene.Rect) = .empty;
    var text: std.ArrayList(u8) = .empty;
    for (sc.items) |item| switch (item) {
        .rect => |r| {
            const paint = r.paint;
            if (paint.fill) |fill| {
                if (paint.stroke) |stroke| {
                    if (colorEql(fill, opts.theme.secondary_color) and
                        colorEql(stroke, opts.theme.secondary_border))
                    {
                        try lanes.append(arena, r.rect);
                    }
                }
            }
        },
        .text => |t| {
            if (t.text.len == 0) return error.EmptyTextItem;
            try text.appendSlice(arena, t.text);
            try text.append(arena, '\n');
        },
        else => {},
    };
    return .{
        .lanes = try lanes.toOwnedSlice(arena),
        .text = try text.toOwnedSlice(arena),
    };
}

fn pointInRect(r: scene.Rect, p: scene.Point) bool {
    const eps: f32 = 0.01;
    return p.x >= r.x - eps and p.y >= r.y - eps and
        p.x <= r.x + r.w + eps and p.y <= r.y + r.h + eps;
}

fn findTextPos(sc: *const scene.Scene, needle: []const u8) ?scene.Point {
    for (sc.items) |item| {
        if (item == .text and mem.eql(u8, item.text.text, needle)) return item.text.pos;
    }
    return null;
}

fn writeSvg(arena: Allocator, sc: *const scene.Scene) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try svg.write(sc, &out.writer);
    return out.written();
}

fn checkScene(arena: Allocator, source: []const u8, opts: Options) ![]const u8 {
    const parsed = try parse(arena, source);
    const sc = try layout(arena, &parsed, opts);
    try std.testing.expect(sc.view_box.isFinite());
    try std.testing.expect(sc.view_box.w > 0 and sc.view_box.h > 0);
    const report = inspectScene(arena, &sc, opts) catch |err| switch (err) {
        error.EmptyTextItem => return error.TestUnexpectedResult,
        else => return err,
    };
    for (report.lanes) |lane| {
        try std.testing.expect(lane.w > 0 and lane.h > 0);
    }
    // Every lane frame lies inside the view box with the diagram padding.
    for (report.lanes) |lane| {
        try std.testing.expect(lane.x >= sc.view_box.x - 0.01);
        try std.testing.expect(lane.y >= sc.view_box.y - 0.01);
        try std.testing.expect(lane.x + lane.w <= sc.view_box.x + sc.view_box.w + 0.01);
        try std.testing.expect(lane.y + lane.h <= sc.view_box.y + sc.view_box.h + 0.01);
    }
    const bytes = try writeSvg(arena, &sc);
    try std.testing.expectStringStartsWith(bytes, "<svg ");
    try std.testing.expectStringEndsWith(bytes, "</svg>");
    try std.testing.expect(mem.find(u8, bytes, "NaN") == null);
    try std.testing.expect(mem.find(u8, bytes, "Infinity") == null);
    try std.testing.expect(mem.find(u8, bytes, "=-0") == null);
    try std.testing.expect(mem.find(u8, bytes, "-0.0") == null);
    return bytes;
}

fn plainLabel(arena: Allocator, raw: []const u8, label_type: LabelType) ![]const u8 {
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

fn labelAppears(
    arena: Allocator,
    haystack: []const u8,
    raw: []const u8,
    label_type: LabelType,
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

test "swimlane all 13 docs examples render lanes with titles and labels" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const raw = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "corpus/mermaid-12.1.0/docs/swimlane-docs.json",
        arena,
        .limited(1 << 22),
    );
    const parsed_json = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
    const docs = parsed_json.array.items;
    try std.testing.expectEqual(@as(usize, 13), docs.len);
    const opts: Options = .{};
    for (docs, 0..) |doc, index| {
        const source = try stripDoc(arena, doc.string);
        const m = try parse(arena, source);
        try std.testing.expect(m.subgraphs.len > 0);
        const bytes = try checkScene(arena, source, opts);
        const again = try checkScene(arena, source, opts);
        try std.testing.expectEqualStrings(bytes, again);

        const sc = try layout(arena, &m, opts);
        const report = try inspectScene(arena, &sc, opts);
        // One lane frame per subgraph in the swimlane docs (all top-level).
        try std.testing.expectEqual(m.subgraphs.len, report.lanes.len);
        for (report.lanes, 0..) |lane, i| {
            for (report.lanes[i + 1 ..]) |other| {
                try std.testing.expect(!rectsOverlap(lane, other));
            }
        }
        for (m.subgraphs) |sg| {
            try std.testing.expect(sg.title.len > 0);
            try std.testing.expect(mem.find(u8, report.text, sg.title) != null);
            // The lane's title and at least one member label sit inside the
            // lane frame, so the frame belongs to the lane and not another.
            const title_pos = findTextPos(&sc, sg.title) orelse return error.TestUnexpectedResult;
            var lane_rect: ?scene.Rect = null;
            for (report.lanes) |lane| {
                if (pointInRect(lane, title_pos)) lane_rect = lane;
            }
            try std.testing.expect(lane_rect != null);
            var member_inside = false;
            for (sg.nodes) |member| {
                const v = m.findVertex(member) orelse continue;
                for (sc.items) |item| {
                    if (item == .text and mem.find(u8, item.text.text, v.text) != null) {
                        if (pointInRect(lane_rect.?, item.text.pos)) member_inside = true;
                    }
                }
            }
            try std.testing.expect(member_inside);
        }
        for (m.vertices) |v| {
            if (v.text.len == 0) continue;
            if (m.subgraph_index.get(v.id) != null) continue;
            try std.testing.expect(try labelAppears(arena, report.text, v.text, v.label_type));
        }
        _ = index;
    }
}

test "swimlane lane titles with labels, acc metadata, and classes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opts: Options = .{};

    // Labelled lanes: `subgraph sales [Sales team]`.
    const labelled = "swimlane-beta LR\n" ++
        "  subgraph sales [Sales team]\n    lead[Qualify lead]\n" ++
        "    quote[Prepare quote]\n  end\n" ++
        "  subgraph finance [Finance team]\n    review[Review terms]\n" ++
        "    approve[Approve quote]\n  end\n" ++
        "  lead --> quote --> review --> approve\n";
    const labelled_bytes = try checkScene(arena, labelled, opts);
    try std.testing.expect(mem.find(u8, labelled_bytes, ">Sales team</text>") != null);
    try std.testing.expect(mem.find(u8, labelled_bytes, ">Finance team</text>") != null);
    try std.testing.expect(mem.find(u8, labelled_bytes, ">Qualify lead</text>") != null);
    try std.testing.expect(mem.find(u8, labelled_bytes, ">Approve quote</text>") != null);

    // accTitle/accDescr become SVG title/desc.
    const accessible = "swimlane-beta LR\n" ++
        "  accTitle: Support escalation\n" ++
        "  accDescr: A request starts with the customer, is triaged by support, " ++
        "and may be escalated to engineering.\n" ++
        "  subgraph Customer\n    request[Open request]\n  end\n" ++
        "  subgraph Support\n    triage[Triage]\n  end\n" ++
        "  request --> triage\n";
    const acc_scene = try renderScene(arena, accessible, opts);
    try std.testing.expectEqualStrings("Support escalation", acc_scene.title.?);
    try std.testing.expect(mem.find(u8, acc_scene.desc.?, "triaged by support") != null);
    const acc_bytes = try writeSvg(arena, &acc_scene);
    try std.testing.expect(mem.find(u8, acc_bytes, "<title>Support escalation</title>") != null);
    try std.testing.expect(mem.find(u8, acc_bytes, "<desc>") != null);

    // classDef/class on a node inside a lane keeps the styling in the scene.
    const styled = "swimlane-beta LR\n" ++
        "  subgraph ops [Operations]\n    intake[Receive request]\n    plan[Plan work]\n  end\n" ++
        "  subgraph legal [Legal]\n    review[Review contract]\n  end\n" ++
        "  intake --> plan --> review\n" ++
        "  classDef attention fill:#fff2cc,stroke:#d6a500,color:#111;\n" ++
        "  class review attention;\n";
    const styled_bytes = try checkScene(arena, styled, opts);
    try std.testing.expect(mem.find(u8, styled_bytes, "fill=\"#fff2cc\"") != null);
    try std.testing.expect(mem.find(u8, styled_bytes, "stroke=\"#d6a500\"") != null);
    try std.testing.expect(mem.find(u8, styled_bytes, ">Operations</text>") != null);
    try std.testing.expect(mem.find(u8, styled_bytes, ">Legal</text>") != null);
}

test "swimlane directions, shapes, cycles, and edge labels" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opts: Options = .{};

    const lr = "swimlane-beta LR\n" ++
        "  subgraph Intake\n    start([Start])\n    task[Do work]\n    fix[Fix issues]\n  end\n" ++
        "  subgraph Review\n    decision{Ready?}\n  end\n" ++
        "  subgraph Complete\n    done((Done))\n  end\n" ++
        "  start --> task --> decision\n" ++
        "  decision -->|Yes| done\n" ++
        "  decision -->|No| fix\n" ++
        "  fix --> task\n";
    const lr_bytes = try checkScene(arena, lr, opts);
    for ([_][]const u8{ "Start", "Do work", "Fix issues", "Ready?", "Done", "Yes", "No" }) |label| {
        try std.testing.expect(mem.find(u8, lr_bytes, label) != null);
    }
    try std.testing.expect(mem.find(u8, lr_bytes, "<ellipse") != null);
    try std.testing.expect(mem.find(u8, lr_bytes, "<path ") != null);

    const tb = "swimlane-beta TB\n" ++
        "  subgraph Intake\n    collect[Collect request]\n" ++
        "    validate[Validate details]\n  end\n" ++
        "  subgraph Review\n    review[Review request]\n    decide{Ready?}\n  end\n" ++
        "  subgraph Delivery\n    schedule[Schedule work]\n    complete[Complete work]\n  end\n" ++
        "  collect --> validate --> review --> decide\n" ++
        "  decide -->|Yes| schedule --> complete\n" ++
        "  decide -->|No| collect\n";
    const tb_bytes = try checkScene(arena, tb, opts);
    const vb_marker = "viewBox=\"";
    const start = mem.find(u8, tb_bytes, vb_marker).?;
    const rest = tb_bytes[start + vb_marker.len ..];
    const end = mem.findScalar(u8, rest, '"').?;
    var tokens = mem.tokenizeAny(u8, rest[0..end], " ");
    _ = tokens.next();
    _ = tokens.next();
    const w = try std.fmt.parseFloat(f32, tokens.next().?);
    const h = try std.fmt.parseFloat(f32, tokens.next().?);
    try std.testing.expect(h > w);
}

test "swimlane edge cases stay finite and deterministic" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sources = [_][]const u8{
        "swimlane-beta LR\n",
        "swimlane-beta\n  subgraph Sales\n    lead[Qualify lead]\n" ++
            "    quote[Prepare quote]\n  end\n",
        "swimlane-beta TB\n  subgraph Only\n    a[Alpha]\n  end\n",
        "swimlane-beta LR\n  a[Loose one] --> b[Loose two]\n",
        "swimlane-beta LR\n  subgraph L\n    a[Loop] --> a\n  end\n",
    };
    for (sources) |source| {
        const first = try checkScene(arena, source, .{});
        const second = try checkScene(arena, source, .{});
        try std.testing.expectEqualStrings(first, second);
    }
}

test "swimlane malformed input returns a clean error" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(
        error.SyntaxError,
        renderScene(arena, "swimlane-beta LR\n  subgraph L\n    A -->\n  end\n", .{}),
    );
    try std.testing.expectError(
        error.SyntaxError,
        renderScene(arena, "swimlane-beta LR\n  subgraph L\n    A[unclosed\n", .{}),
    );
}

test "swimlane generated larger diagram is deterministic and finite" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("swimlane-beta LR\n");
    for (0..6) |lane| {
        try out.writer.print("  subgraph lane{d} [Lane {d}]\n", .{ lane, lane });
        for (0..10) |i| {
            try out.writer.print("    n{d}_{d}[Step {d}-{d}]\n", .{ lane, i, lane, i });
        }
        try out.writer.writeAll("  end\n");
    }
    for (0..10) |i| {
        for (0..5) |lane| {
            try out.writer.print("  n{d}_{d} --> n{d}_{d}\n", .{ lane, i, lane + 1, i });
        }
    }
    for (0..60) |k| {
        const lane = k / 10;
        const i = k % 10;
        if (i + 1 < 10) {
            try out.writer.print("  n{d}_{d} --> n{d}_{d}\n", .{ lane, i, lane, i + 1 });
        }
    }
    const first = try checkScene(arena, out.written(), .{});
    const second = try checkScene(arena, out.written(), .{});
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expect(mem.find(u8, first, ">Lane 5</text>") != null);
    try std.testing.expect(mem.find(u8, first, ">Step 5-9</text>") != null);
}
