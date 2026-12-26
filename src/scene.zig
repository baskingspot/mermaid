//! Allocator-free scene geometry and paint.
//!
//! A `Scene` describes an image without knowing any SVG syntax; `svg.zig`
//! serializes it. Every value is a plain value type, so callers own their
//! scenes outright. Slice fields (`items`, `dash`, `ops`, `text`, `title`,
//! `desc`, `font_family`) borrow their storage; the layout that built the
//! scene keeps that storage alive, typically in the same arena.

const std = @import("std");
const math = std.math;

pub const Point = struct {
    x: f32,
    y: f32,

    pub fn isFinite(self: Point) bool {
        return math.isFinite(self.x) and math.isFinite(self.y);
    }
};

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn isFinite(self: Rect) bool {
        return math.isFinite(self.x) and math.isFinite(self.y) and
            math.isFinite(self.w) and math.isFinite(self.h);
    }

    pub fn center(self: Rect) Point {
        return .{ .x = self.x + self.w / 2.0, .y = self.y + self.h / 2.0 };
    }
};

pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: f32 = 1.0,
};

pub const LineCap = enum { butt, round, square };

pub const LineJoin = enum { miter, round, bevel };

pub const Paint = struct {
    fill: ?Color = null,
    stroke: ?Color = null,
    stroke_width: f32 = 1.0,
    dash: []const f32 = &.{},
    opacity: f32 = 1.0,
    line_cap: LineCap = .butt,
    line_join: LineJoin = .miter,
};

pub const PathOp = union(enum) {
    move_to: Point,
    line_to: Point,
    quad_to: struct { ctrl: Point, to: Point },
    cubic_to: struct { c1: Point, c2: Point, to: Point },
    arc_to: struct {
        rx: f32,
        ry: f32,
        x_rotation: f32,
        large_arc: bool,
        sweep: bool,
        to: Point,
    },
    close,
};

pub const TextAnchor = enum { start, middle, end };

pub const TextBaseline = enum { alphabetic, middle, top, bottom };

pub const FontWeight = enum { normal, bold };

pub const Text = struct {
    pos: Point,
    text: []const u8,
    size: f32 = 16,
    anchor: TextAnchor = .middle,
    baseline: TextBaseline = .middle,
    weight: FontWeight = .normal,
    color: Color = .{ .r = 0x33, .g = 0x33, .b = 0x33 },
};

pub const Item = union(enum) {
    rect: struct { rect: Rect, radius: f32 = 0, paint: Paint = .{} },
    /// Ellipse inscribed in `rect`: center at the rect center, radii are half
    /// the rect's width and height.
    ellipse: struct { rect: Rect, paint: Paint = .{} },
    path: struct { ops: []const PathOp, paint: Paint = .{} },
    text: Text,
};

pub const Scene = struct {
    view_box: Rect,
    items: []const Item = &.{},
    background: ?Color = null,
    font_family: []const u8 = "\"trebuchet ms\", verdana, arial, sans-serif",
    title: ?[]const u8 = null,
    desc: ?[]const u8 = null,
};

test "finite predicates and rect center" {
    const p: Point = .{ .x = 1, .y = 2 };
    try std.testing.expect(p.isFinite());
    try std.testing.expect(!(Point{ .x = math.nan(f32), .y = 0 }).isFinite());
    const r: Rect = .{ .x = 0, .y = 10, .w = 20, .h = 4 };
    try std.testing.expect(r.isFinite());
    try std.testing.expect(!(Rect{ .x = 0, .y = 0, .w = math.inf(f32), .h = 1 }).isFinite());
    const c = r.center();
    try std.testing.expectEqual(@as(f32, 10), c.x);
    try std.testing.expectEqual(@as(f32, 12), c.y);
}

test "item defaults" {
    const text: Text = .{ .pos = .{ .x = 0, .y = 0 }, .text = "hi" };
    try std.testing.expectEqual(@as(f32, 16), text.size);
    try std.testing.expectEqual(TextAnchor.middle, text.anchor);
    try std.testing.expectEqual(TextBaseline.middle, text.baseline);
    try std.testing.expectEqual(FontWeight.normal, text.weight);
    try std.testing.expectEqual(@as(u8, 0x33), text.color.r);
    const item: Item = .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 1, .h = 1 } } };
    try std.testing.expectEqual(@as(f32, 0), item.rect.radius);
    try std.testing.expectEqual(@as(f32, 1.0), item.rect.paint.stroke_width);
    try std.testing.expect(item.rect.paint.fill == null);
}
