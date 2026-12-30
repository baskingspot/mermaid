//! Sequence diagram module: parser, layout, and `renderScene` entry point.
//!
//! `parse` returns the arena-owned `Model` from `sequence/parser.zig`.
//! `layout` turns a model into an allocator-free `scene.Scene` using
//! `Options.measurer` and `Options.theme`; `renderScene` is parse plus layout.
//! Every allocation lives in `arena`; the model and scene borrow the input
//! `text` and arena storage.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const options = @import("../options.zig");
const scene_mod = @import("../scene.zig");
const svg = @import("../svg.zig");
const theme = @import("../theme.zig");
const layout_mod = @import("sequence/layout.zig");
const model = @import("sequence/model.zig");
const parser = @import("sequence/parser.zig");
const text_mod = @import("sequence/text.zig");

pub const Options = options.Options;
pub const Model = model.Model;

pub fn parse(arena: Allocator, text: []const u8) !Model {
    return parser.parse(arena, text);
}

pub fn layout(arena: Allocator, m: *const Model, opts: Options) !scene_mod.Scene {
    return layout_mod.layout(arena, m, opts);
}

pub fn renderScene(
    arena: Allocator,
    text: []const u8,
    opts: Options,
) !scene_mod.Scene {
    const m = try parser.parse(arena, text);
    return layout_mod.layout(arena, &m, opts);
}

const testing = std.testing;
const scene = scene_mod;

fn testArena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

fn stripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---")) return source;
    var i: usize = 0;
    var lines: usize = 0;
    while (i < source.len) {
        const end = mem.findScalarPos(u8, source, i, '\n') orelse source.len;
        const line = mem.trim(u8, source[i..end], " \t\r");
        if (lines > 0 and mem.eql(u8, line, "---")) {
            return if (end < source.len) source[end + 1 ..] else "";
        }
        lines += 1;
        if (end >= source.len) break;
        i = end + 1;
    }
    return source;
}

fn renderSvg(arena: Allocator, source: []const u8) ![]const u8 {
    const sc = try renderScene(arena, source, .{});
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(&sc, &out.writer);
    return out.written();
}

fn renderSvgOpts(
    arena: Allocator,
    source: []const u8,
    opts: Options,
) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(&sc, &out.writer);
    return out.written();
}

fn expectPointInside(vb: scene.Rect, p: scene.Point) !void {
    try testing.expect(p.isFinite());
    try testing.expect(p.x >= vb.x - 0.05);
    try testing.expect(p.x <= vb.x + vb.w + 0.05);
    try testing.expect(p.y >= vb.y - 0.05);
    try testing.expect(p.y <= vb.y + vb.h + 0.05);
}

fn expectRectInside(vb: scene.Rect, r: scene.Rect) !void {
    try testing.expect(r.isFinite());
    try testing.expect(r.x >= vb.x - 0.05);
    try testing.expect(r.y >= vb.y - 0.05);
    try testing.expect(r.x + r.w <= vb.x + vb.w + 0.05);
    try testing.expect(r.y + r.h <= vb.y + vb.h + 0.05);
}

fn expectFiniteScene(sc: *const scene.Scene) !void {
    try testing.expect(sc.view_box.isFinite());
    try testing.expect(sc.view_box.w > 0);
    try testing.expect(sc.view_box.h > 0);
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| try expectRectInside(sc.view_box, r.rect),
            .ellipse => |e| try expectRectInside(sc.view_box, e.rect),
            .path => |p| {
                for (p.ops) |op| switch (op) {
                    .move_to => |pt| try expectPointInside(sc.view_box, pt),
                    .line_to => |pt| try expectPointInside(sc.view_box, pt),
                    .quad_to => |q| {
                        try expectPointInside(sc.view_box, q.ctrl);
                        try expectPointInside(sc.view_box, q.to);
                    },
                    .cubic_to => |c| {
                        try expectPointInside(sc.view_box, c.c1);
                        try expectPointInside(sc.view_box, c.c2);
                        try expectPointInside(sc.view_box, c.to);
                    },
                    .arc_to => |a| try expectPointInside(sc.view_box, a.to),
                    .close => {},
                };
            },
            .text => |t| try expectPointInside(sc.view_box, t.pos),
        }
    }
}

fn expectSvgValid(bytes: []const u8) !void {
    try testing.expectStringStartsWith(
        bytes,
        "<svg xmlns=\"http://www.w3.org/2000/svg\" ",
    );
    try testing.expectStringEndsWith(bytes, "</svg>");
    try testing.expect(mem.find(u8, bytes, "NaN") == null);
    try testing.expect(mem.find(u8, bytes, "inf") == null);
}

fn sameColor(a: scene.Color, b: scene.Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
}

fn countTextItems(sc: *const scene.Scene, needle: []const u8) usize {
    var count: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .text => |t| if (mem.eql(u8, t.text, needle)) {
                count += 1;
            },
            else => {},
        }
    }
    return count;
}

fn countRectsFilled(sc: *const scene.Scene, fill: scene.Color) usize {
    var count: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                if (r.paint.fill) |actual| {
                    if (sameColor(actual, fill)) count += 1;
                }
            },
            else => {},
        }
    }
    return count;
}

fn countItemsWithPath(sc: *const scene.Scene) usize {
    var count: usize = 0;
    for (sc.items) |item| {
        if (item == .path) count += 1;
    }
    return count;
}

fn actorCenters(arena: Allocator, sc: *const scene.Scene) ![]f32 {
    var centers: std.ArrayList(f32) = .empty;
    const actor_bkg: scene.Color = .{ .r = 0xEC, .g = 0xEC, .b = 0xFF, .a = 1.0 };
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const fill = r.paint.fill orelse continue;
                if (!sameColor(fill, actor_bkg)) continue;
                try centers.append(arena, r.rect.x + r.rect.w / 2);
            },
            else => {},
        }
    }
    return centers.toOwnedSlice(arena);
}

test "actor columns, boxes, and view box" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const sc = try renderScene(arena,
        \\sequenceDiagram
        \\  participant Alice
        \\  participant Bob
        \\  Alice->>Bob: Hello Bob
    , .{});
    try expectFiniteScene(&sc);
    const actor_bkg: scene.Color = .{ .r = 0xEC, .g = 0xEC, .b = 0xFF, .a = 1.0 };
    // Two top boxes and two bottom boxes.
    try testing.expectEqual(@as(usize, 4), countRectsFilled(&sc, actor_bkg));
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const fill = r.paint.fill orelse continue;
                if (!sameColor(fill, actor_bkg)) continue;
                try testing.expectEqual(@as(f32, 150), r.rect.w);
                try testing.expectEqual(@as(f32, 65), r.rect.h);
                try testing.expectEqual(@as(f32, 3), r.radius);
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 2), countTextItems(&sc, "Alice"));
    try testing.expectEqual(@as(usize, 2), countTextItems(&sc, "Bob"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "Hello Bob"));
    // Distinct actor columns are separated by at least width + margin.
    const centers = try actorCenters(arena, &sc);
    try testing.expect(centers.len == 4);
    // Top row centers: first two sorted boxes may interleave; derive unique xs.
    var min_x: f32 = std.math.inf(f32);
    var max_x: f32 = -std.math.inf(f32);
    for (centers) |cx| {
        min_x = @min(min_x, cx);
        max_x = @max(max_x, cx);
    }
    try testing.expectEqual(@as(f32, 200), max_x - min_x);
}

test "note placement left, right, and over" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\sequenceDiagram
        \\  participant A
        \\  participant B
        \\  Note left of A: left note
        \\  Note right of B: right note
        \\  Note over A: over one
        \\  Note over A,B: over both
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    const note_bkg: scene.Color = .{ .r = 0xFF, .g = 0xF5, .b = 0xAD, .a = 1.0 };
    var notes: [8]scene.Rect = undefined;
    var note_count: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const fill = r.paint.fill orelse continue;
                if (!sameColor(fill, note_bkg)) continue;
                if (note_count < notes.len) notes[note_count] = r.rect;
                note_count += 1;
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 4), note_count);
    // Top boxes y is the smallest actor-box row; actor centers from top boxes.
    var actor_x: [2]f32 = undefined;
    var found: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const fill = r.paint.fill orelse continue;
                if (!sameColor(fill, scene.Color{ .r = 0xEC, .g = 0xEC, .b = 0xFF, .a = 1.0 })) {
                    continue;
                }
                if (r.rect.y > 0) continue;
                if (found < 2) actor_x[found] = r.rect.x + r.rect.w / 2;
                found += 1;
            },
            else => {},
        }
    }
    try testing.expect(found == 2);
    const ax = @min(actor_x[0], actor_x[1]);
    const bx = @max(actor_x[0], actor_x[1]);
    try testing.expectApproxEqAbs(ax - 10, notes[0].x + notes[0].w, 0.01);
    try testing.expectApproxEqAbs(bx + 10, notes[1].x, 0.01);
    try testing.expectApproxEqAbs(ax, notes[2].x + notes[2].w / 2, 0.01);
    try testing.expectApproxEqAbs((ax + bx) / 2, notes[3].x + notes[3].w / 2, 0.01);
    try testing.expect(notes[3].w >= (bx - ax) + 2 * 16 - 0.01);
    try testing.expect(countTextItems(&sc, "left note") == 1);
    try testing.expect(countTextItems(&sc, "right note") == 1);
    try testing.expect(countTextItems(&sc, "over one") == 1);
    try testing.expect(countTextItems(&sc, "over both") == 1);
}

const all_arrows = [_]model.Arrow{
    .solid,
    .dotted,
    .solid_open,
    .dotted_open,
    .solid_cross,
    .dotted_cross,
    .solid_point,
    .dotted_point,
    .bidir_solid,
    .bidir_dotted,
    .solid_top,
    .solid_bottom,
    .stick_top,
    .stick_bottom,
    .solid_top_reverse,
    .solid_bottom_reverse,
    .stick_top_reverse,
    .stick_bottom_reverse,
    .solid_top_dotted,
    .solid_bottom_dotted,
    .stick_top_dotted,
    .stick_bottom_dotted,
    .solid_top_reverse_dotted,
    .solid_bottom_reverse_dotted,
    .stick_top_reverse_dotted,
    .stick_bottom_reverse_dotted,
};

fn singleMessageModel(
    arena: Allocator,
    arrow: model.Arrow,
    from: model.ActorId,
    to: model.ActorId,
) !Model {
    const actors = try arena.alloc(model.Actor, 2);
    actors[0] = .{
        .id = "A",
        .label = "A",
        .kind = .participant,
        .explicit = true,
        .declared_at = 0,
        .box = null,
        .wrap = null,
        .links = &.{},
        .properties = &.{},
        .details = null,
        .created = false,
        .destroyed = false,
    };
    actors[1] = .{
        .id = "B",
        .label = "B",
        .kind = .participant,
        .explicit = true,
        .declared_at = 1,
        .box = null,
        .wrap = null,
        .links = &.{},
        .properties = &.{},
        .details = null,
        .created = false,
        .destroyed = false,
    };
    const stmts = try arena.alloc(model.Stmt, 1);
    stmts[0] = .{ .message = .{
        .from = from,
        .to = to,
        .arrow = arrow,
        .text = "msg",
        .wrap = null,
        .activate = false,
        .deactivate = false,
        .central = .none,
    } };
    return .{
        .actors = actors,
        .boxes = &.{},
        .stmts = stmts,
        .title = null,
        .acc_title = null,
        .acc_descr = null,
        .autonumber = .empty,
        .created_actors = &.{},
        .destroyed_actors = &.{},
        .actor_lookup = .empty,
    };
}

test "arrow matrix emits expected head geometry for every variant" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    for (all_arrows) |arrow| {
        const m = try singleMessageModel(arena, arrow, 0, 1);
        const sc = try layout_mod.layout(arena, &m, .{});
        try expectFiniteScene(&sc);
        // Expected mid-layer path items: one line plus head geometry.
        const mid_paths: usize = switch (arrow) {
            .solid, .dotted, .solid_point, .dotted_point => 2,
            .solid_open, .dotted_open => 1,
            .solid_cross, .dotted_cross => 3,
            .bidir_solid, .bidir_dotted => 3,
            else => 2,
        };
        // Two lifelines plus the message line and heads.
        try testing.expectEqual(@as(usize, 2) + mid_paths, countItemsWithPath(&sc));
        // Reliable dotted dash.
        const bytes = blk: {
            var out: Io.Writer.Allocating = .init(arena);
            try svg.write(&sc, &out.writer);
            break :blk out.written();
        };
        try expectSvgValid(bytes);
        const dashed = mem.find(u8, bytes, "stroke-dasharray=\"3 3\"") != null;
        try testing.expectEqual(arrow.isDotted(), dashed);
        // Head shape is either filled or stroked in the line color.
        const line_color: scene.Color = .{ .r = 0x33, .g = 0x33, .b = 0x33, .a = 1.0 };
        var filled_heads: usize = 0;
        for (sc.items) |item| {
            switch (item) {
                .path => |p| {
                    const fill = p.paint.fill orelse continue;
                    if (sameColor(fill, line_color)) filled_heads += 1;
                },
                else => {},
            }
        }
        const expected_filled: usize = switch (arrow) {
            .solid, .dotted => 1,
            .bidir_solid, .bidir_dotted => 2,
            .solid_top, .solid_bottom, .solid_top_reverse, .solid_bottom_reverse => 1,
            .solid_top_dotted, .solid_bottom_dotted => 1,
            .solid_top_reverse_dotted, .solid_bottom_reverse_dotted => 1,
            else => 0,
        };
        try testing.expectEqual(expected_filled, filled_heads);
    }
}

test "activation bars nest, offset, and attach message endpoints" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\sequenceDiagram
        \\  participant Alice
        \\  participant Bob
        \\  Alice->>+Bob: call
        \\  activate Bob
        \\  Bob-->>-Alice: done
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    const act_bkg: scene.Color = .{ .r = 0xF4, .g = 0xF4, .b = 0xF4, .a = 1.0 };
    var bars: [4]scene.Rect = undefined;
    var bar_count: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const fill = r.paint.fill orelse continue;
                if (!sameColor(fill, act_bkg)) continue;
                if (bar_count < bars.len) bars[bar_count] = r.rect;
                bar_count += 1;
            },
            else => {},
        }
    }
    // Outer bar from the `+` shorthand plus one more explicit activate.
    try testing.expectEqual(@as(usize, 2), bar_count);
    try testing.expectEqual(@as(f32, 10), bars[0].w);
    try testing.expectEqual(@as(f32, 10), bars[1].w);
    try testing.expectApproxEqAbs(@as(f32, 4), bars[1].x - bars[0].x, 0.01);
    try testing.expect(bars[1].y >= bars[0].y);
    try testing.expect(bars[1].y + bars[1].h <= bars[0].y + bars[0].h + 0.01);
    // The call line ends at the outer activation bar's left edge.
    var found_call = false;
    for (sc.items) |item| {
        switch (item) {
            .path => |p| {
                if (p.ops.len != 2) continue;
                const from = p.ops[0].move_to;
                const to = p.ops[1].line_to;
                if (@abs(from.y - to.y) > 0.001) continue;
                if (from.x >= to.x) continue;
                // The line stops one arrow-trim short of the bar edge.
                try testing.expectApproxEqAbs(bars[0].x - 9, to.x, 0.01);
                found_call = true;
            },
            else => {},
        }
    }
    try testing.expect(found_call);
    // The arrowhead tip touches the bar's left edge.
    var found_tip = false;
    for (sc.items) |item| {
        switch (item) {
            .path => |p| {
                if (p.ops.len != 4) continue;
                const tip = p.ops[0].move_to;
                if (p.ops[3] != .close) continue;
                if (@abs(tip.x - bars[0].x) < 0.01) found_tip = true;
            },
            else => {},
        }
    }
    try testing.expect(found_tip);
}

test "autonumber badges, decimals, and off" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\sequenceDiagram
        \\  autonumber 10.01 .01
        \\  Alice->>Bob: one
        \\  Bob-->>Alice: two
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "10.01"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "10.02"));
    // Badge text is white on the line-color pill.
    for (sc.items) |item| {
        switch (item) {
            .text => |t| {
                if (mem.eql(u8, t.text, "10.01")) {
                    try testing.expect(sameColor(t.color, .{
                        .r = 0xFF,
                        .g = 0xFF,
                        .b = 0xFF,
                        .a = 1.0,
                    }));
                    try testing.expectEqual(@as(f32, 12), t.size);
                }
            },
            else => {},
        }
    }
    var pills: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const fill = r.paint.fill orelse continue;
                if (!sameColor(fill, .{ .r = 0x33, .g = 0x33, .b = 0x33, .a = 1.0 })) continue;
                if (r.rect.h == 16 and r.radius == 8) pills += 1;
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 2), pills);

    const off_sc = try renderScene(arena,
        \\sequenceDiagram
        \\  autonumber
        \\  A->>B: numbered
        \\  autonumber off
        \\  A->>B: hidden
    , .{});
    try testing.expectEqual(@as(usize, 1), countTextItems(&off_sc, "1"));
    try testing.expectEqual(@as(usize, 0), countTextItems(&off_sc, "2"));
}

test "frames, tabs, dividers, and nested bounds" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\sequenceDiagram
        \\  Alice->>Bob: Hello Bob, how are you?
        \\  alt is sick
        \\    Bob->>Alice: Not so good :(
        \\  else is well
        \\    Bob->>Alice: Feeling fresh like a daisy
        \\  end
        \\  opt Extra response
        \\    Bob->>Alice: Thanks for asking
        \\  end
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "alt"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "opt"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "[is sick]"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "[is well]"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "[Extra response]"));
    const frame_line: scene.Color = .{ .r = 0x93, .g = 0x70, .b = 0xDB, .a = 1.0 };
    var frames: [4]scene.Rect = undefined;
    var frame_count: usize = 0;
    var dividers: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const stroke = r.paint.stroke orelse continue;
                if (!sameColor(stroke, frame_line)) continue;
                if (r.paint.dash.len == 0) continue;
                try testing.expect(r.radius == 3);
                try testing.expectEqual(@as(f32, 1.5), r.paint.stroke_width);
                if (frame_count < frames.len) frames[frame_count] = r.rect;
                frame_count += 1;
            },
            .path => |p| {
                const stroke = p.paint.stroke orelse continue;
                if (!sameColor(stroke, frame_line)) continue;
                if (p.paint.dash.len == 2 and p.paint.dash[0] == 3) dividers += 1;
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 2), frame_count);
    try testing.expectEqual(@as(usize, 1), dividers);
    // Every message line inside a frame lies inside that frame's horizontal bounds.
    for (sc.items) |item| {
        switch (item) {
            .path => |p| {
                if (p.ops.len != 2) continue;
                const from = p.ops[0].move_to;
                const to = p.ops[1].line_to;
                if (@abs(from.y - to.y) > 0.001) continue;
                for (frames[0..frame_count]) |fr| {
                    if (from.y <= fr.y or from.y >= fr.y + fr.h) continue;
                    try testing.expect(@min(from.x, to.x) >= fr.x - 0.5);
                    try testing.expect(@max(from.x, to.x) <= fr.x + fr.w + 0.5);
                }
            },
            else => {},
        }
    }
    // Nested par frame renders all three tabs.
    const nested = try renderScene(arena,
        \\sequenceDiagram
        \\  par Alice to Bob
        \\    Alice->>Bob: Go help John
        \\  and Alice to John
        \\    Alice->>John: I want this done today
        \\    par John to Charlie
        \\      John->>Charlie: Can we do this today?
        \\    and John to Diana
        \\      John->>Diana: Can you help us today?
        \\    end
        \\  end
    , .{});
    try expectFiniteScene(&nested);
    try testing.expect(countTextItems(&nested, "par") == 2);
    try testing.expectEqual(@as(usize, 1), countTextItems(&nested, "[John to Charlie]"));
}

test "empty frame spans actor columns and empty diagram renders" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const sc = try renderScene(arena,
        \\sequenceDiagram
        \\  participant A
        \\  participant B
        \\  loop
        \\  end
    , .{});
    try expectFiniteScene(&sc);
    const frame_line: scene.Color = .{ .r = 0x93, .g = 0x70, .b = 0xDB, .a = 1.0 };
    var frame: ?scene.Rect = null;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const stroke = r.paint.stroke orelse continue;
                if (sameColor(stroke, frame_line) and r.paint.dash.len > 0) frame = r.rect;
            },
            else => {},
        }
    }
    try testing.expect(frame != null);
    const centers = try actorCenters(arena, &sc);
    var min_x: f32 = std.math.inf(f32);
    var max_x: f32 = -std.math.inf(f32);
    for (centers) |cx| {
        min_x = @min(min_x, cx);
        max_x = @max(max_x, cx);
    }
    try testing.expect(frame.?.x < min_x);
    try testing.expect(frame.?.x + frame.?.w > max_x);
    try testing.expect(centers.len == 4);

    const empty = try renderScene(arena, "sequenceDiagram", .{});
    try expectFiniteScene(&empty);
    try testing.expectEqual(@as(usize, 0), empty.items.len);

    const single = try renderScene(arena, "sequenceDiagram\nparticipant A", .{});
    try expectFiniteScene(&single);
    try testing.expectEqual(@as(usize, 2), countTextItems(&single, "A"));
    try testing.expectEqual(@as(usize, 1), countItemsWithPath(&single));
}

test "self message loop stays inside view box and separates rows" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\sequenceDiagram
        \\  participant A
        \\  participant B
        \\  A->>A: think
        \\  A->>B: next
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "think"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "next"));
    var loop_y: f32 = 0;
    var next_y: f32 = 0;
    var loop_found = false;
    for (sc.items) |item| {
        switch (item) {
            .path => |p| {
                if (p.ops.len == 4) {
                    switch (p.ops[3]) {
                        .close => continue,
                        else => {},
                    }
                    const first = p.ops[0].move_to;
                    const out = p.ops[1].line_to;
                    try testing.expect(out.x > first.x);
                    loop_y = first.y;
                    loop_found = true;
                }
                if (p.ops.len == 2) {
                    const from = p.ops[0].move_to;
                    const to = p.ops[1].line_to;
                    if (@abs(from.y - to.y) < 0.001 and from.x < to.x and from.y != loop_y) {
                        next_y = from.y;
                    }
                }
            },
            else => {},
        }
    }
    try testing.expect(loop_found);
    try testing.expect(next_y > loop_y + 44);
}

test "create and destroy positions and lifelines" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\sequenceDiagram
        \\  Alice->>Bob: Hello Bob, how are you ?
        \\  Bob->>Alice: Fine, thank you. And you?
        \\  create participant Carl
        \\  Alice->>Carl: Hi Carl!
        \\  create actor D as Donald
        \\  Carl->>D: Hi!
        \\  destroy Carl
        \\  Alice-xCarl: We are too many
        \\  destroy Bob
        \\  Bob->>Alice: I agree
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    // Top boxes (Alice, Bob), created boxes (Carl, D), bottom boxes (Alice, D).
    const actor_bkg: scene.Color = .{ .r = 0xEC, .g = 0xEC, .b = 0xFF, .a = 1.0 };
    try testing.expectEqual(@as(usize, 6), countRectsFilled(&sc, actor_bkg));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "Carl"));
    try testing.expectEqual(@as(usize, 2), countTextItems(&sc, "Donald"));
    // Two destruction crosses, each two diagonal strokes.
    var cross_strokes: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .path => |p| {
                const stroke = p.paint.stroke orelse continue;
                if (!sameColor(stroke, .{ .r = 0x33, .g = 0x33, .b = 0x33, .a = 1.0 })) continue;
                if (p.paint.stroke_width != 1.5) continue;
                if (p.ops.len != 2) continue;
                const a = p.ops[0].move_to;
                const b = p.ops[1].line_to;
                if (@abs(a.y - b.y) > 0.001 and @abs(a.x - b.x) > 0.001) cross_strokes += 1;
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 4), cross_strokes);
    const bytes = blk: {
        var out: Io.Writer.Allocating = .init(arena);
        try svg.write(&sc, &out.writer);
        break :blk out.written();
    };
    try expectSvgValid(bytes);
}

test "entity decoding and br markup split labels" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const hearts = try renderSvg(arena,
        \\sequenceDiagram
        \\  A->>B: I #9829; you!
        \\  B->>A: I #9829; you #infin; times more!
    );
    try expectSvgValid(hearts);
    try testing.expect(mem.find(u8, hearts, "I \u{2665} you!") != null);
    try testing.expect(mem.find(u8, hearts, "I \u{2665} you \u{221E} times more!") != null);

    const sc = try renderScene(arena,
        \\sequenceDiagram
        \\  participant Alice as Alice<br/>Johnson
        \\  Alice->John: Hello John,<br/>how are you?
        \\  Note over Alice,John: first line<br />second line
    , .{});
    try testing.expectEqual(@as(usize, 2), countTextItems(&sc, "Alice"));
    try testing.expectEqual(@as(usize, 2), countTextItems(&sc, "Johnson"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "Hello John,"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "how are you?"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "first line"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "second line"));
    const bytes = blk: {
        var out: Io.Writer.Allocating = .init(arena);
        try svg.write(&sc, &out.writer);
        break :blk out.written();
    };
    try expectSvgValid(bytes);
    try testing.expect(mem.find(u8, bytes, "Hello John,") != null);
    try testing.expect(mem.find(u8, bytes, "how are you?") != null);
}

test "title, accessibility metadata, and actor kinds" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const sc = try renderScene(arena,
        \\sequenceDiagram
        \\  accTitle: Accessible Sequence
        \\  accDescr: A short description
        \\  title Visible Title
        \\  participant API@{ "type": "boundary" } as Public API
        \\  actor DB@{ "type": "database" } as User Database
        \\  participant Ctl@{ "type": "control" } as Auth
        \\  participant Ent@{ "type": "entity" } as Record
        \\  participant Col@{ "type": "collections" } as Items
        \\  participant Q@{ "type": "queue" } as Jobs
        \\  API->>DB: Query
    , .{});
    try expectFiniteScene(&sc);
    try testing.expectEqualStrings("Accessible Sequence", sc.title.?);
    try testing.expectEqualStrings("A short description", sc.desc.?);
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "Visible Title"));
    try testing.expectEqual(@as(usize, 2), countTextItems(&sc, "Public API"));
    try testing.expectEqual(@as(usize, 2), countTextItems(&sc, "User Database"));
    const bytes = blk: {
        var out: Io.Writer.Allocating = .init(arena);
        try svg.write(&sc, &out.writer);
        break :blk out.written();
    };
    try expectSvgValid(bytes);
    try testing.expect(mem.find(u8, bytes, "<title>Accessible Sequence</title>") != null);
    try testing.expect(mem.find(u8, bytes, "<desc>A short description</desc>") != null);
    try testing.expect(mem.find(u8, bytes, ">Visible Title</text>") != null);
}

test "box groups, central connections, rect frames, and shorthand" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const boxed = try renderScene(arena,
        \\sequenceDiagram
        \\    box Purple Alice & John
        \\    participant A
        \\    participant J
        \\    end
        \\    box Another Group
        \\    participant B
        \\    participant C
        \\    end
        \\    A->>J: Hello John
        \\    A->>B: Hello Bob
    , .{});
    try expectFiniteScene(&boxed);
    try testing.expect(countRectsFilled(&boxed, .{
        .r = 0x80,
        .g = 0x00,
        .b = 0x80,
        .a = 1.0,
    }) == 1);
    try testing.expectEqual(@as(usize, 1), countTextItems(&boxed, "Alice & John"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&boxed, "Another Group"));

    const centered = try renderScene(arena,
        \\sequenceDiagram
        \\    participant Alice
        \\    participant John
        \\    Alice->>()John: Hello John
        \\    Alice()->>John: How are you?
        \\    John()->>()Alice: Great!
    , .{});
    try expectFiniteScene(&centered);
    var ellipses: usize = 0;
    for (centered.items) |item| {
        if (item == .ellipse) ellipses += 1;
    }
    // One receiver circle, one sender circle, two dual circles.
    try testing.expectEqual(@as(usize, 4), ellipses);

    const rects = try renderScene(arena,
        \\sequenceDiagram
        \\    participant Alice
        \\    participant John
        \\    rect rgb(191, 223, 255)
        \\    note right of Alice: Alice calls John.
        \\    Alice->>+John: Hello John
        \\    rect rgb(200, 150, 255)
        \\    Alice->>+John: John, can you hear me?
        \\    John-->>-Alice: Hi Alice
        \\    end
        \\    John-->>-Alice: I feel great!
        \\    end
    , .{});
    try expectFiniteScene(&rects);
    var rect_frames: usize = 0;
    for (rects.items) |item| {
        switch (item) {
            .rect => |r| {
                const fill = r.paint.fill orelse continue;
                if (@abs(fill.a - 0.35) > 0.001) continue;
                try testing.expect(r.paint.stroke == null);
                rect_frames += 1;
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 2), rect_frames);
    try testing.expect(countRectsFilled(&rects, .{
        .r = 0xF4,
        .g = 0xF4,
        .b = 0xF4,
        .a = 1.0,
    }) >= 2);
}

test "adjacent box groups with long titles do not overlap" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\sequenceDiagram
        \\  box red Very Long Red Group Title
        \\  participant A
        \\  end
        \\  box blue Another Very Long Blue Group Title
        \\  participant B
        \\  end
        \\  A->>B: hi
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var red_rect: ?scene.Rect = null;
    var blue_rect: ?scene.Rect = null;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const fill = r.paint.fill orelse continue;
                if (sameColor(fill, .{ .r = 0xFF, .g = 0x00, .b = 0x00, .a = 1.0 })) {
                    red_rect = r.rect;
                }
                if (sameColor(fill, .{ .r = 0x00, .g = 0x00, .b = 0xFF, .a = 1.0 })) {
                    blue_rect = r.rect;
                }
            },
            else => {},
        }
    }
    try testing.expect(red_rect != null);
    try testing.expect(blue_rect != null);
    try testing.expect(red_rect.?.x + red_rect.?.w <= blue_rect.?.x + 0.01);
    try testing.expectEqual(
        @as(usize, 1),
        countTextItems(&sc, "Very Long Red Group Title"),
    );
    try testing.expectEqual(
        @as(usize, 1),
        countTextItems(&sc, "Another Very Long Blue Group Title"),
    );
}

test "multi-line message labels inside frames stay below the header" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\sequenceDiagram
        \\  participant A
        \\  participant B
        \\  loop Check
        \\    A->>B: first line<br/>second line
        \\  end
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    const frame_line: scene.Color = .{ .r = 0x93, .g = 0x70, .b = 0xDB, .a = 1.0 };
    var frame: ?scene.Rect = null;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const stroke = r.paint.stroke orelse continue;
                if (sameColor(stroke, frame_line) and r.paint.dash.len > 0) frame = r.rect;
            },
            else => {},
        }
    }
    const fr = frame orelse return error.TestUnexpectedResult;
    for (sc.items) |item| {
        switch (item) {
            .text => |t| {
                if (!mem.eql(u8, t.text, "first line") and
                    !mem.eql(u8, t.text, "second line")) continue;
                try testing.expect(t.pos.x >= fr.x);
                try testing.expect(t.pos.x <= fr.x + fr.w);
                try testing.expect(t.pos.y >= fr.y + 20);
                try testing.expect(t.pos.y <= fr.y + fr.h);
            },
            else => {},
        }
    }
}

test "wrap overrides wrap labels while default stays on one line" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\sequenceDiagram
        \\  participant A
        \\  participant B
        \\  A->>B: wrap: This is a very long message that needs wrapping because it is too wide
        \\  A->>B: This is another long message that stays on one line despite being very wide
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    const m: Model = try parse(arena, source);
    const wrapped_raw = m.stmts[2].message.text;
    const single_raw = m.stmts[3].message.text;
    const wrapped = try text_mod.prepare(arena, .default, wrapped_raw, .{
        .size = 16,
        .line_height_factor = 1.5,
    }, 250);
    try testing.expect(wrapped.lines.len > 1);
    for (wrapped.lines) |line| {
        try testing.expect(countTextItems(&sc, line) >= 1);
        const width = try text_mod.prepare(arena, .default, line, .{
            .size = 16,
            .line_height_factor = 1.5,
        }, 0);
        try testing.expect(width.width <= 250);
    }
    const single = try text_mod.prepare(arena, .default, single_raw, .{
        .size = 16,
        .line_height_factor = 1.5,
    }, 0);
    try testing.expectEqual(@as(usize, 1), single.lines.len);
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, single_raw));
}

test "empty labels, par_over tabs, and rect-only frames render" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const sc = try renderScene(arena,
        \\sequenceDiagram
        \\  participant A
        \\  participant B
        \\  alt
        \\  else
        \\  end
        \\  par_over Overlap
        \\    A->>B: one
        \\  and Other
        \\    B->>A: two
        \\  end
        \\  rect rgba(1, 2, 3, 0.5)
        \\  end
    , .{});
    try expectFiniteScene(&sc);
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "alt"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "par"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "[Overlap]"));
    try testing.expectEqual(@as(usize, 1), countTextItems(&sc, "[Other]"));
    const bytes = blk: {
        var out: Io.Writer.Allocating = .init(arena);
        try svg.write(&sc, &out.writer);
        break :blk out.written();
    };
    try expectSvgValid(bytes);
}

test "all 38 docs examples render finite, deterministic, and keep labels" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/sequence-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    const items = parsed.array.items;
    try testing.expectEqual(@as(usize, 38), items.len);
    for (items) |item| {
        const source = stripFrontmatter(item.string);
        const first = try renderSvg(arena, source);
        try expectSvgValid(first);
        const second = try renderSvg(arena, source);
        try testing.expectEqualStrings(first, second);
        const m: Model = try parse(arena, source);
        const sc = try layout(arena, &m, .{});
        try expectFiniteScene(&sc);
        try expectLabelsPresent(arena, source, first);
    }
}

fn expectLabelsPresent(arena: Allocator, source: []const u8, svg_bytes: []const u8) !void {
    const m: Model = try parse(arena, source);
    const th = theme.default;
    for (m.actors) |actor| {
        const wrap_w: f32 = if (Model.resolveWrap(actor.wrap, false))
            @max(th.actor_width - 32, 40)
        else
            0;
        const prepared = try text_mod.prepare(arena, .default, actor.label, .{
            .size = th.font_size,
            .line_height_factor = th.label_line_height,
        }, wrap_w);
        try expectLinesEscapedIn(arena, prepared, svg_bytes);
    }
    try expectStmtLabels(arena, m.stmts, svg_bytes);
}

fn expectStmtLabels(
    arena: Allocator,
    stmts: []const model.Stmt,
    svg_bytes: []const u8,
) !void {
    const th = theme.default;
    for (stmts) |stmt| {
        switch (stmt) {
            .message => |msg| {
                const wrap_w: f32 = if (Model.resolveWrap(msg.wrap, false)) 250 else 0;
                const prepared = try text_mod.prepare(arena, .default, msg.text, .{
                    .size = th.font_size,
                    .line_height_factor = th.label_line_height,
                }, wrap_w);
                try expectLinesEscapedIn(arena, prepared, svg_bytes);
            },
            .note => |note| {
                const wrap_w: f32 = if (Model.resolveWrap(note.wrap, false)) 250 else 0;
                const prepared = try text_mod.prepare(arena, .default, note.text, .{
                    .size = th.font_size,
                    .line_height_factor = th.label_line_height,
                }, wrap_w);
                try expectLinesEscapedIn(arena, prepared, svg_bytes);
            },
            .frame => |frame| try expectStmtLabels(arena, frame.body, svg_bytes),
            else => {},
        }
    }
}

fn expectLinesEscapedIn(
    arena: Allocator,
    prepared: text_mod.PreparedText,
    svg_bytes: []const u8,
) !void {
    for (prepared.lines) |line| {
        if (line.len == 0) continue;
        var escaped: Io.Writer.Allocating = .init(arena);
        try svg.writeEscaped(&escaped.writer, line);
        try testing.expect(mem.find(u8, svg_bytes, escaped.written()) != null);
    }
}

test "docs feature spot checks" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/sequence-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    const docs = parsed.array.items;

    const doc1 = try renderSvg(arena, stripFrontmatter(docs[1].string));
    try testing.expect(mem.find(u8, doc1, ">1</text>") != null);
    try testing.expect(mem.find(u8, doc1, ">6</text>") != null);
    try testing.expect(mem.find(u8, doc1, "Order confirmed") != null);
    try testing.expect(mem.find(u8, doc1, "One order, one transaction") != null);

    const doc16 = try renderSvg(arena, stripFrontmatter(docs[16].string));
    try testing.expect(mem.find(u8, doc16, "Alice &amp; John") != null);
    try testing.expect(mem.find(u8, doc16, "#800080") != null);

    const doc17 = try renderScene(arena, stripFrontmatter(docs[17].string), .{});
    try expectFiniteScene(&doc17);
    var ellipses: usize = 0;
    for (doc17.items) |item| {
        if (item == .ellipse) ellipses += 1;
    }
    try testing.expectEqual(@as(usize, 4), ellipses);

    const doc25 = try renderSvg(arena, stripFrontmatter(docs[25].string));
    try testing.expect(mem.find(u8, doc25, "loop") != null);
    try testing.expect(mem.find(u8, doc25, "[Every minute]") != null);

    const doc29 = try renderSvg(arena, stripFrontmatter(docs[29].string));
    try testing.expect(mem.find(u8, doc29, "critical") != null);
    try testing.expect(mem.find(u8, doc29, "[Establish a connection to the DB]") != null);
    try testing.expect(mem.find(u8, doc29, "[Network timeout]") != null);
    try testing.expect(mem.find(u8, doc29, "[Credentials rejected]") != null);

    const doc34 = try renderSvg(arena, stripFrontmatter(docs[34].string));
    try testing.expect(mem.find(u8, doc34, "I \u{2665} you!") != null);
    try testing.expect(mem.find(u8, doc34, "I \u{2665} you \u{221E} times more!") != null);

    const doc36 = try renderSvg(arena, stripFrontmatter(docs[36].string));
    try testing.expect(mem.find(u8, doc36, "Hello John, how are you?") != null);
    try testing.expect(mem.find(u8, doc36, "See you later!") != null);
}

test "official sequence sources render valid structure" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const basic = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/official/sequence_basic.mmd",
        arena,
        .limited(1 << 20),
    );
    const frames = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/official/sequence_frames.mmd",
        arena,
        .limited(1 << 20),
    );
    const basic_svg = try renderSvg(arena, basic);
    try expectSvgValid(basic_svg);
    try testing.expect(mem.find(u8, basic_svg, ">Alice</text>") != null);
    try testing.expect(mem.find(u8, basic_svg, ">Bob</text>") != null);
    try testing.expect(mem.find(u8, basic_svg, "Hello Bob") != null);
    try testing.expect(mem.find(u8, basic_svg, "Hi Alice") != null);
    const basic_again = try renderSvg(arena, basic);
    try testing.expectEqualStrings(basic_svg, basic_again);
    const basic_scene = try renderScene(arena, basic, .{});
    try expectFiniteScene(&basic_scene);
    try testing.expect(basic_scene.view_box.w >= 300 and basic_scene.view_box.w <= 700);
    try testing.expect(basic_scene.view_box.h >= 150 and basic_scene.view_box.h <= 400);

    const frames_svg = try renderSvg(arena, frames);
    try expectSvgValid(frames_svg);
    for ([_][]const u8{ "Client", "API", "DB", "Request", "200 OK", "500 Error" }) |needle| {
        try testing.expect(mem.find(u8, frames_svg, needle) != null);
    }
    try testing.expect(mem.find(u8, frames_svg, "[success]") != null);
    try testing.expect(mem.find(u8, frames_svg, "[failure]") != null);
    const frames_scene = try renderScene(arena, frames, .{});
    try expectFiniteScene(&frames_scene);
    try testing.expect(frames_scene.view_box.w >= 400 and frames_scene.view_box.w <= 1000);
    try testing.expect(frames_scene.view_box.h >= 250 and frames_scene.view_box.h <= 800);
}

test "generated 100-message diagram is deterministic and finite" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "sequenceDiagram\n  autonumber\n");
    for (0..12) |i| {
        const line = try arena.print("  participant A{d}\n", .{i});
        try source.appendSlice(arena, line);
    }
    for (0..100) |i| {
        const from = i % 12;
        const to = (i * 7 + 3) % 12;
        const line = try arena.print("  A{d}->>+A{d}: message number {d}\n", .{ from, to, i });
        try source.appendSlice(arena, line);
        const deactivate = try arena.print("  deactivate A{d}\n", .{to});
        try source.appendSlice(arena, deactivate);
    }
    const first = try renderSvg(arena, source.items);
    try expectSvgValid(first);
    const second = try renderSvg(arena, source.items);
    try testing.expectEqualStrings(first, second);
    const sc = try renderScene(arena, source.items, .{});
    try expectFiniteScene(&sc);
    try testing.expect(mem.find(u8, first, ">100</text>") != null);
    try testing.expect(mem.find(u8, first, "message number 99") != null);
}

test "malformed input returns clean errors" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectError(error.SyntaxError, renderScene(arena, "not a diagram", .{}));
    try testing.expectError(error.SyntaxError, renderScene(arena, "sequenceDiagram\nA->>B", .{}));
    try testing.expectError(
        error.SyntaxError,
        renderScene(arena, "sequenceDiagram\nA->>B: hi\nloop x\n", .{}),
    );
}

test "custom measurer and theme values flow through layout" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const opts: Options = .{
        .theme = .{
            .actor_bkg = .{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 1.0 },
            .actor_width = 220,
            .actor_margin = 80,
        },
    };
    const sc = try renderScene(arena,
        \\sequenceDiagram
        \\  A->>B: hi
    , opts);
    try expectFiniteScene(&sc);
    try testing.expect(countRectsFilled(&sc, .{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 1.0 }) == 4);
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const fill = r.paint.fill orelse continue;
                if (!sameColor(fill, .{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 1.0 })) continue;
                try testing.expectEqual(@as(f32, 220), r.rect.w);
            },
            else => {},
        }
    }
    // No errors with a measurable custom theme.
    const bytes = try renderSvgOpts(arena, "sequenceDiagram\nA->>B: hi", opts);
    try expectSvgValid(bytes);
}
