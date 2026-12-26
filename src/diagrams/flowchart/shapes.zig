//! Flowchart node shapes: sizing, boundary intersection, and scene emission.
//!
//! Every shape draws inside its assigned bounding rect, so layout can treat
//! the rect as the conservative bounds of the node. A handful of metadata
//! shapes fall back to rounded/rectangular outlines while keeping their label
//! and borders; the fallbacks are listed in the worker report.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const scene = @import("../../scene.zig");
const Paint = scene.Paint;
const PathOp = scene.PathOp;
const Point = scene.Point;
const Rect = scene.Rect;
const model = @import("model.zig");
const Shape = model.Shape;

pub const Metrics = struct {
    max_line_w: f32,
    line_count: u32,
    line_h: f32,
};

pub const Size = struct { w: f32, h: f32 };

/// Size a node box so its label fits inside the shape geometry.
pub fn size(shape: Shape, m: Metrics) Size {
    const tw = @max(m.max_line_w, 0);
    const th = @as(f32, @floatFromInt(m.line_count)) * m.line_h;
    const circle_d = @max(@sqrt(tw * tw + th * th) + 18.0, 40.0);
    return switch (shape) {
        .text => .{ .w = tw + 8, .h = @max(th + 4, 4) },
        .rect,
        .rounded,
        .div_rect,
        .win_pane,
        .lin_rect,
        .notch_rect,
        .notch_pent,
        .tag_rect,
        .bow_rect,
        .delay,
        .brace,
        .brace_r,
        .braces,
        .bolt,
        .person,
        .console,
        .icon,
        .icon_rounded,
        .icon_square,
        .image_square,
        .collapsed_group,
        => .{ .w = tw + 60, .h = th + 30 },
        .fork => .{ .w = @max(tw + 40, 44.0), .h = @max(th + 16, 18.0) },
        .doc, .lin_doc, .tag_doc => .{ .w = tw + 56, .h = th + 38 },
        .browser => .{ .w = tw + 60, .h = th + 36 },
        .fr_rect => .{ .w = tw + 70, .h = th + 26 },
        .stadium => .{ .w = tw + 64, .h = th + 26 },
        .cyl => .{ .w = tw + 50, .h = th + 38 },
        .datastore, .h_cyl, .lin_cyl => .{ .w = tw + 56, .h = th + 30 },
        .circle,
        .dbl_circ,
        .sm_circ,
        .f_circ,
        .fr_circ,
        .cross_circ,
        .bang,
        .icon_circle,
        => .{ .w = circle_d, .h = circle_d },
        .ellipse, .cloud => .{ .w = tw * 1.5 + 16, .h = th * 1.5 + 16 },
        .diam => .{ .w = tw * 2 + 16, .h = th * 2 + 16 },
        .hex => blk: {
            const h = th + 28;
            const inset = h * 0.30;
            break :blk .{ .w = tw + 2 * inset + 14, .h = h };
        },
        .odd => blk: {
            const h = th + 26;
            const notch = h * 0.25;
            break :blk .{ .w = tw + 2 * notch + 20, .h = h };
        },
        .lean_r, .lean_l => blk: {
            const h = th + 26;
            const slant = h * 0.30;
            break :blk .{ .w = tw + slant + 26, .h = h };
        },
        .trap_b, .trap_t => blk: {
            const h = th + 24;
            const inset = h * 0.25;
            break :blk .{ .w = tw + 2 * inset + 16, .h = h };
        },
        .tri, .flip_tri => .{ .w = tw * 2 + 30, .h = th * 2 + 30 },
        .sl_rect => .{ .w = tw + 30, .h = th + 42 },
        .hourglass => .{ .w = tw * 2 + 20, .h = th + 30 },
        .curv_trap => blk: {
            const h = th + 24;
            const inset = h * 0.20;
            break :blk .{ .w = tw + 2 * inset + 16, .h = h };
        },
        .docs => .{ .w = tw + 68, .h = th + 44 },
        .st_rect => .{ .w = tw + 60, .h = th + 36 },
        .flag => .{ .w = tw + 40, .h = th + 32 },
        .folder => .{ .w = tw + 60, .h = th + 32 },
        .bucket => .{ .w = tw + 56, .h = th + 34 },
    };
}

/// Point where a ray leaving the shape's center toward `toward` crosses the
/// shape boundary. Approximate for curved shapes; never returns a non-finite
/// point.
pub fn boundary(shape: Shape, rect: Rect, toward: Point) Point {
    const center = rect.center();
    const dx = toward.x - center.x;
    const dy = toward.y - center.y;
    if (!(dx * dx + dy * dy > 1e-8)) return center;
    switch (shape) {
        .circle,
        .dbl_circ,
        .sm_circ,
        .f_circ,
        .fr_circ,
        .cross_circ,
        .bang,
        .icon_circle,
        .ellipse,
        .cloud,
        => return ellipseBoundary(rect, center, dx, dy),
        else => {},
    }
    if (polygon(shape, rect)) |poly| {
        if (polygonBoundary(center, poly.slice(), dx, dy)) |point| return point;
    }
    return rectBoundary(rect, center, dx, dy);
}

fn ellipseBoundary(rect: Rect, center: Point, dx: f32, dy: f32) Point {
    const a = rect.w / 2;
    const b = rect.h / 2;
    if (a <= 0 or b <= 0) return center;
    const nx = dx / a;
    const ny = dy / b;
    const denom = @sqrt(nx * nx + ny * ny);
    if (!(denom > 1e-8)) return center;
    const t = 1.0 / denom;
    return .{ .x = center.x + dx * t, .y = center.y + dy * t };
}

fn rectBoundary(rect: Rect, center: Point, dx: f32, dy: f32) Point {
    const a = rect.w / 2;
    const b = rect.h / 2;
    var t: f32 = math.inf(f32);
    if (dx != 0) t = @min(t, a / @abs(dx));
    if (dy != 0) t = @min(t, b / @abs(dy));
    if (!math.isFinite(t)) return center;
    return .{ .x = center.x + dx * t, .y = center.y + dy * t };
}

fn cross2(ax: f32, ay: f32, bx: f32, by: f32) f32 {
    return ax * by - ay * bx;
}

fn polygonBoundary(center: Point, pts: []const Point, dx: f32, dy: f32) ?Point {
    if (pts.len < 3) return null;
    var best_t: f32 = math.inf(f32);
    var i: usize = 0;
    while (i < pts.len) : (i += 1) {
        const p = pts[i];
        const q = pts[(i + 1) % pts.len];
        const ex = q.x - p.x;
        const ey = q.y - p.y;
        const denom = cross2(dx, dy, ex, ey);
        if (@abs(denom) < 1e-8) continue;
        const wx = p.x - center.x;
        const wy = p.y - center.y;
        const t = cross2(wx, wy, ex, ey) / denom;
        const s = cross2(wx, wy, dx, dy) / denom;
        if (t > 1e-5 and s >= -1e-4 and s <= 1.0 + 1e-4) {
            if (t < best_t) best_t = t;
        }
    }
    if (!math.isFinite(best_t)) return null;
    return .{ .x = center.x + dx * best_t, .y = center.y + dy * best_t };
}

const Poly = struct {
    pts: [12]Point = undefined,
    len: u8 = 0,

    fn slice(self: *const Poly) []const Point {
        return self.pts[0..self.len];
    }

    fn push(self: *Poly, x: f32, y: f32) void {
        if (self.len < self.pts.len) {
            self.pts[self.len] = .{ .x = x, .y = y };
            self.len += 1;
        }
    }
};

/// Straight-edged outline used for both boundary intersection and drawing.
fn polygon(shape: Shape, rect: Rect) ?Poly {
    const x0 = rect.x;
    const y0 = rect.y;
    const x1 = rect.x + rect.w;
    const y1 = rect.y + rect.h;
    const cx = x0 + rect.w / 2;
    const cy = y0 + rect.h / 2;
    const w = rect.w;
    const h = rect.h;
    var poly: Poly = .{};
    switch (shape) {
        .diam => {
            poly.push(cx, y0);
            poly.push(x1, cy);
            poly.push(cx, y1);
            poly.push(x0, cy);
        },
        .hex => {
            const inset = @min(w * 0.25, h * 0.30);
            poly.push(x0 + inset, y0);
            poly.push(x1 - inset, y0);
            poly.push(x1, cy);
            poly.push(x1 - inset, y1);
            poly.push(x0 + inset, y1);
            poly.push(x0, cy);
        },
        .odd => {
            // Mermaid's asymmetric shape: straight right edge with a
            // concave V-notch cut into the left edge at mid-height.
            const notch = @min(w * 0.25, h * 0.25);
            poly.push(x0, y0);
            poly.push(x1, y0);
            poly.push(x1, y1);
            poly.push(x0, y1);
            poly.push(x0 + notch, cy);
        },
        .lean_r => {
            const slant = h * 0.30;
            poly.push(x0 + slant, y0);
            poly.push(x1, y0);
            poly.push(x1 - slant, y1);
            poly.push(x0, y1);
        },
        .lean_l => {
            const slant = h * 0.30;
            poly.push(x0, y0);
            poly.push(x1 - slant, y0);
            poly.push(x1, y1);
            poly.push(x0 + slant, y1);
        },
        .trap_b => {
            const inset = h * 0.25;
            poly.push(x0, y0);
            poly.push(x1, y0);
            poly.push(x1 - inset, y1);
            poly.push(x0 + inset, y1);
        },
        .trap_t => {
            const inset = h * 0.25;
            poly.push(x0 + inset, y0);
            poly.push(x1 - inset, y0);
            poly.push(x1, y1);
            poly.push(x0, y1);
        },
        .tri => {
            poly.push(x0, y0);
            poly.push(x1, cy);
            poly.push(x0, y1);
        },
        .flip_tri => {
            poly.push(x1, y0);
            poly.push(x0, cy);
            poly.push(x1, y1);
        },
        .sl_rect => {
            const slant = @min(14.0, h * 0.25);
            poly.push(x0, y0 + slant);
            poly.push(x1, y0);
            poly.push(x1, y1);
            poly.push(x0, y1);
        },
        .hourglass => {
            // The waist spans half the width so a centered label fits inside
            // the pinched middle rather than crossing the outline.
            poly.push(x0, y0);
            poly.push(x1, y0);
            poly.push(x0 + w * 0.75, cy);
            poly.push(x1, y1);
            poly.push(x0, y1);
            poly.push(x0 + w * 0.25, cy);
        },
        .notch_rect => {
            const notch = @min(@min(w, h) * 0.20, 12.0);
            poly.push(x0, y0);
            poly.push(x1 - notch, y0);
            poly.push(x1, y0 + notch);
            poly.push(x1, y1);
            poly.push(x0, y1);
        },
        .notch_pent, .tag_rect => {
            const notch = @min(@min(w, h) * 0.20, 12.0);
            poly.push(x0 + notch, y0);
            poly.push(x1, y0);
            poly.push(x1, y1);
            poly.push(x0, y1);
            poly.push(x0, y0 + notch);
        },
        .folder => {
            const tab = @min(10.0, h * 0.25);
            const tab_w = @min(w * 0.4, 36.0);
            const slant = @min(tab, 4.0);
            poly.push(x0, y1);
            poly.push(x0, y0);
            poly.push(x0 + tab_w, y0);
            poly.push(x0 + tab_w + slant, y0 + tab);
            poly.push(x1, y0 + tab);
            poly.push(x1, y1);
        },
        else => return null,
    }
    return poly;
}

fn appendRectGrow(
    arena: Allocator,
    items: anytype,
    rect: Rect,
    radius: f32,
    paint: Paint,
) !void {
    try items.append(arena, .{ .rect = .{
        .rect = rect,
        .radius = @max(radius, 0),
        .paint = paint,
    } });
}

fn appendEllipseGrow(
    arena: Allocator,
    items: anytype,
    rect: Rect,
    paint: Paint,
) !void {
    try items.append(arena, .{ .ellipse = .{ .rect = rect, .paint = paint } });
}

fn appendPathGrow(
    arena: Allocator,
    items: anytype,
    ops: *std.ArrayList(PathOp),
    paint: Paint,
) !void {
    const owned = try ops.toOwnedSlice(arena);
    ops.* = .empty;
    try items.append(arena, .{ .path = .{ .ops = owned, .paint = paint } });
}

fn insetRect(rect: Rect, inset: f32) Rect {
    const dx = @min(inset, rect.w / 4);
    const dy = @min(inset, rect.h / 4);
    return .{ .x = rect.x + dx, .y = rect.y + dy, .w = rect.w - 2 * dx, .h = rect.h - 2 * dy };
}

/// Number of scene items `emit` appends for `shape`. Layout pre-sizes the
/// scene item slice with this so emission never grows a list.
pub fn emissionCount(shape: Shape) u32 {
    return switch (shape) {
        .text => 0,
        .rect,
        .rounded,
        .stadium,
        .circle,
        .sm_circ,
        .f_circ,
        .ellipse,
        .bang,
        .cloud,
        .icon_circle,
        .icon,
        .icon_rounded,
        .icon_square,
        .image_square,
        .console,
        .collapsed_group,
        .brace,
        .brace_r,
        .braces,
        .bolt,
        .person,
        .fork,
        .doc,
        .flag,
        .delay,
        .bow_rect,
        .curv_trap,
        .diam,
        .hex,
        .odd,
        .lean_r,
        .lean_l,
        .trap_b,
        .trap_t,
        .tri,
        .flip_tri,
        .sl_rect,
        .hourglass,
        .notch_rect,
        .notch_pent,
        .tag_rect,
        .folder,
        => 1,
        .dbl_circ,
        .fr_circ,
        .cross_circ,
        .cyl,
        .datastore,
        .h_cyl,
        .lin_cyl,
        .div_rect,
        .tag_doc,
        .bucket,
        => 2,
        .fr_rect,
        .lin_rect,
        .win_pane,
        .lin_doc,
        .docs,
        .st_rect,
        => 3,
        .browser => 5,
    };
}

/// Emit the shape's geometry (no label text) into `items`. Paint applies to
/// the main outline; decorative lines use stroke-only copies.
pub fn emit(
    arena: Allocator,
    items: anytype,
    shape: Shape,
    rect: Rect,
    paint: Paint,
    corner_radius: f32,
) !void {
    const radius = if (math.isFinite(corner_radius)) @max(corner_radius, 0) else 5;
    switch (shape) {
        .text => return,
        .rect,
        .icon_square,
        .image_square,
        .console,
        => try appendRectGrow(arena, items, rect, 0, paint),
        .rounded,
        .icon,
        .icon_rounded,
        .collapsed_group,
        .brace,
        .brace_r,
        .braces,
        .bolt,
        .person,
        .fork,
        => try appendRectGrow(arena, items, rect, @min(radius, @min(rect.w, rect.h) / 2), paint),
        .stadium => try appendRectGrow(arena, items, rect, @min(rect.w, rect.h) / 2, paint),
        .fr_rect, .lin_rect => {
            try appendRectGrow(arena, items, rect, 0, paint);
            try emitVerticalLines(arena, items, rect, 10.0, paint);
        },
        .div_rect => {
            try appendRectGrow(arena, items, rect, 0, paint);
            try emitVerticalLineAt(arena, items, rect.x + 10.0, rect.y, rect.y + rect.h, paint);
        },
        .win_pane => {
            try appendRectGrow(arena, items, rect, 0, paint);
            var line_paint = paint;
            line_paint.fill = null;
            try emitHorizontalLineAt(
                arena,
                items,
                rect.y + 8.0,
                rect.x,
                rect.x + rect.w,
                line_paint,
            );
            try emitVerticalLineAt(
                arena,
                items,
                rect.x + rect.w - 8.0,
                rect.y,
                rect.y + rect.h,
                line_paint,
            );
        },
        .browser => {
            try appendRectGrow(arena, items, rect, 0, paint);
            var line_paint = paint;
            line_paint.fill = null;
            try emitHorizontalLineAt(
                arena,
                items,
                rect.y + 12.0,
                rect.x,
                rect.x + rect.w,
                line_paint,
            );
            var dot_paint = paint;
            dot_paint.stroke = null;
            const y = rect.y + 6.0;
            for (0..3) |index| {
                const x = rect.x + 8.0 + @as(f32, @floatFromInt(index)) * 7.0;
                const dot: Rect = .{ .x = x - 2, .y = y - 2, .w = 4, .h = 4 };
                try appendEllipseGrow(arena, items, dot, dot_paint);
            }
        },
        .circle, .sm_circ, .f_circ, .ellipse, .bang, .cloud, .icon_circle => {
            try appendEllipseGrow(arena, items, rect, paint);
        },
        .dbl_circ, .fr_circ => {
            try appendEllipseGrow(arena, items, rect, paint);
            var inner_paint = paint;
            inner_paint.fill = null;
            try appendEllipseGrow(arena, items, insetRect(rect, 4.0), inner_paint);
        },
        .cross_circ => {
            try appendEllipseGrow(arena, items, rect, paint);
            var line_paint = paint;
            line_paint.fill = null;
            const inner = insetRect(rect, 6.0);
            const c = inner.center();
            var ops: std.ArrayList(PathOp) = .empty;
            try ops.append(arena, .{ .move_to = .{ .x = inner.x, .y = c.y } });
            try ops.append(arena, .{ .line_to = .{ .x = inner.x + inner.w, .y = c.y } });
            try ops.append(arena, .{ .move_to = .{ .x = c.x, .y = inner.y } });
            try ops.append(arena, .{ .line_to = .{ .x = c.x, .y = inner.y + inner.h } });
            try appendPathGrow(arena, items, &ops, line_paint);
        },
        .cyl => try emitCylinderVertical(arena, items, rect, paint),
        .datastore,
        .h_cyl,
        .lin_cyl,
        => try emitCylinderHorizontal(arena, items, rect, paint, shape == .lin_cyl),
        .doc, .lin_doc, .tag_doc => try emitDocument(arena, items, rect, paint, shape),
        .docs => try emitDocuments(arena, items, rect, paint),
        .st_rect => try emitStackedRect(arena, items, rect, paint),
        .flag => try emitFlag(arena, items, rect, paint),
        .delay => try emitDelay(arena, items, rect, paint),
        .bow_rect => try emitBowRect(arena, items, rect, paint),
        .curv_trap => try emitCurvedTrap(arena, items, rect, paint),
        .bucket => try emitBucket(arena, items, rect, paint),
        .diam,
        .hex,
        .odd,
        .lean_r,
        .lean_l,
        .trap_b,
        .trap_t,
        .tri,
        .flip_tri,
        .sl_rect,
        .hourglass,
        .notch_rect,
        .notch_pent,
        .tag_rect,
        .folder,
        => {
            const poly = polygon(shape, rect) orelse return;
            try emitPolygon(arena, items, poly.slice(), paint);
        },
    }
}

fn emitPolygon(
    arena: Allocator,
    items: anytype,
    pts: []const Point,
    paint: Paint,
) !void {
    var ops: std.ArrayList(PathOp) = .empty;
    for (pts, 0..) |point, index| {
        if (index == 0) {
            try ops.append(arena, .{ .move_to = point });
        } else {
            try ops.append(arena, .{ .line_to = point });
        }
    }
    try ops.append(arena, .close);
    try appendPathGrow(arena, items, &ops, paint);
}

fn emitVerticalLines(
    arena: Allocator,
    items: anytype,
    rect: Rect,
    inset: f32,
    paint: Paint,
) !void {
    var line_paint = paint;
    line_paint.fill = null;
    try emitVerticalLineAt(arena, items, rect.x + inset, rect.y, rect.y + rect.h, line_paint);
    try emitVerticalLineAt(
        arena,
        items,
        rect.x + rect.w - inset,
        rect.y,
        rect.y + rect.h,
        line_paint,
    );
}

fn emitVerticalLineAt(
    arena: Allocator,
    items: anytype,
    x: f32,
    y0: f32,
    y1: f32,
    paint: Paint,
) !void {
    var ops: std.ArrayList(PathOp) = .empty;
    try ops.append(arena, .{ .move_to = .{ .x = x, .y = y0 } });
    try ops.append(arena, .{ .line_to = .{ .x = x, .y = y1 } });
    try appendPathGrow(arena, items, &ops, paint);
}

fn emitHorizontalLineAt(
    arena: Allocator,
    items: anytype,
    y: f32,
    x0: f32,
    x1: f32,
    paint: Paint,
) !void {
    var ops: std.ArrayList(PathOp) = .empty;
    try ops.append(arena, .{ .move_to = .{ .x = x0, .y = y } });
    try ops.append(arena, .{ .line_to = .{ .x = x1, .y = y } });
    try appendPathGrow(arena, items, &ops, paint);
}

fn emitCylinderVertical(
    arena: Allocator,
    items: anytype,
    rect: Rect,
    paint: Paint,
) !void {
    const x0 = rect.x;
    const x1 = rect.x + rect.w;
    const y0 = rect.y;
    const y1 = rect.y + rect.h;
    const ry = @min(rect.h * 0.16, 10.0);
    var ops: std.ArrayList(PathOp) = .empty;
    try ops.append(arena, .{ .move_to = .{ .x = x0, .y = y0 + ry } });
    try ops.append(arena, .{ .cubic_to = .{
        .c1 = .{ .x = x0, .y = y0 },
        .c2 = .{ .x = x1, .y = y0 },
        .to = .{ .x = x1, .y = y0 + ry },
    } });
    try ops.append(arena, .{ .line_to = .{ .x = x1, .y = y1 - ry } });
    try ops.append(arena, .{ .cubic_to = .{
        .c1 = .{ .x = x1, .y = y1 },
        .c2 = .{ .x = x0, .y = y1 },
        .to = .{ .x = x0, .y = y1 - ry },
    } });
    try ops.append(arena, .close);
    try appendPathGrow(arena, items, &ops, paint);
    var rim_paint = paint;
    rim_paint.fill = null;
    try ops.append(arena, .{ .move_to = .{ .x = x0, .y = y0 + ry } });
    try ops.append(arena, .{ .cubic_to = .{
        .c1 = .{ .x = x0, .y = y0 + 2 * ry },
        .c2 = .{ .x = x1, .y = y0 + 2 * ry },
        .to = .{ .x = x1, .y = y0 + ry },
    } });
    try appendPathGrow(arena, items, &ops, rim_paint);
}

fn emitCylinderHorizontal(
    arena: Allocator,
    items: anytype,
    rect: Rect,
    paint: Paint,
    lined: bool,
) !void {
    const x0 = rect.x;
    const x1 = rect.x + rect.w;
    const y0 = rect.y;
    const y1 = rect.y + rect.h;
    const rx = @min(rect.w * 0.12, 12.0);
    var ops: std.ArrayList(PathOp) = .empty;
    try ops.append(arena, .{ .move_to = .{ .x = x0 + rx, .y = y0 } });
    try ops.append(arena, .{ .line_to = .{ .x = x1 - rx, .y = y0 } });
    try ops.append(arena, .{ .cubic_to = .{
        .c1 = .{ .x = x1, .y = y0 },
        .c2 = .{ .x = x1, .y = y1 },
        .to = .{ .x = x1 - rx, .y = y1 },
    } });
    try ops.append(arena, .{ .line_to = .{ .x = x0 + rx, .y = y1 } });
    try ops.append(arena, .{ .cubic_to = .{
        .c1 = .{ .x = x0, .y = y1 },
        .c2 = .{ .x = x0, .y = y0 },
        .to = .{ .x = x0 + rx, .y = y0 },
    } });
    try ops.append(arena, .close);
    try appendPathGrow(arena, items, &ops, paint);
    var rim_paint = paint;
    rim_paint.fill = null;
    try ops.append(arena, .{ .move_to = .{ .x = x0 + rx, .y = y0 } });
    try ops.append(arena, .{ .cubic_to = .{
        .c1 = .{ .x = x0 + 2 * rx, .y = y0 },
        .c2 = .{ .x = x0 + 2 * rx, .y = y1 },
        .to = .{ .x = x0 + rx, .y = y1 },
    } });
    if (lined) {
        const mid_y = y0 + rect.h / 2;
        try ops.append(arena, .{ .move_to = .{ .x = x0 + 2 * rx, .y = mid_y } });
        try ops.append(arena, .{ .line_to = .{ .x = x1 - rx, .y = mid_y } });
    }
    try appendPathGrow(arena, items, &ops, rim_paint);
}

fn appendDocumentOutline(ops: *std.ArrayList(PathOp), arena: Allocator, rect: Rect) !void {
    const x0 = rect.x;
    const x1 = rect.x + rect.w;
    const y0 = rect.y;
    const y1 = rect.y + rect.h;
    const wave = @min(6.0, rect.h * 0.2);
    try ops.append(arena, .{ .move_to = .{ .x = x0, .y = y0 } });
    try ops.append(arena, .{ .line_to = .{ .x = x1, .y = y0 } });
    try ops.append(arena, .{ .line_to = .{ .x = x1, .y = y1 - wave } });
    try ops.append(arena, .{ .cubic_to = .{
        .c1 = .{ .x = x0 + rect.w * 0.7, .y = y1 },
        .c2 = .{ .x = x0 + rect.w * 0.3, .y = y1 - 2 * wave },
        .to = .{ .x = x0, .y = y1 - wave },
    } });
    try ops.append(arena, .close);
}

fn emitDocument(
    arena: Allocator,
    items: anytype,
    rect: Rect,
    paint: Paint,
    shape: Shape,
) !void {
    var ops: std.ArrayList(PathOp) = .empty;
    try appendDocumentOutline(&ops, arena, rect);
    try appendPathGrow(arena, items, &ops, paint);
    var line_paint = paint;
    line_paint.fill = null;
    if (shape == .lin_doc) {
        const y1 = rect.y + rect.h;
        try emitHorizontalLineAt(
            arena,
            items,
            y1 - rect.h * 0.28,
            rect.x + 10,
            rect.x + rect.w - 10,
            line_paint,
        );
        try emitHorizontalLineAt(
            arena,
            items,
            y1 - rect.h * 0.16,
            rect.x + 10,
            rect.x + rect.w - 10,
            line_paint,
        );
    } else if (shape == .tag_doc) {
        const notch = @min(rect.w * 0.18, 16.0);
        try emitHorizontalLineAt(
            arena,
            items,
            rect.y + 8,
            rect.x + 10,
            rect.x + rect.w - notch - 4,
            line_paint,
        );
    }
}

fn emitDocuments(
    arena: Allocator,
    items: anytype,
    rect: Rect,
    paint: Paint,
) !void {
    const off = @min(6.0, rect.w * 0.12);
    const front: Rect = .{
        .x = rect.x,
        .y = rect.y + 2 * off,
        .w = rect.w - 2 * off,
        .h = rect.h - 2 * off,
    };
    const offsets = [_]struct { dx: f32, dy: f32 }{
        .{ .dx = 2 * off, .dy = -2 * off },
        .{ .dx = off, .dy = -off },
        .{ .dx = 0, .dy = 0 },
    };
    for (offsets) |o| {
        const sheet: Rect = .{
            .x = front.x + o.dx,
            .y = front.y + o.dy,
            .w = front.w,
            .h = front.h,
        };
        var ops: std.ArrayList(PathOp) = .empty;
        try appendDocumentOutline(&ops, arena, sheet);
        try appendPathGrow(arena, items, &ops, paint);
    }
}

fn emitStackedRect(
    arena: Allocator,
    items: anytype,
    rect: Rect,
    paint: Paint,
) !void {
    const off = @min(4.0, rect.w * 0.1);
    const front: Rect = .{
        .x = rect.x,
        .y = rect.y + 2 * off,
        .w = rect.w - 2 * off,
        .h = rect.h - 2 * off,
    };
    const steps = [_]struct { dx: f32, dy: f32 }{
        .{ .dx = 2 * off, .dy = -2 * off },
        .{ .dx = off, .dy = -off },
        .{ .dx = 0, .dy = 0 },
    };
    for (steps) |step| {
        const r: Rect = .{
            .x = front.x + step.dx,
            .y = front.y + step.dy,
            .w = front.w,
            .h = front.h,
        };
        try appendRectGrow(arena, items, r, 0, paint);
    }
}

fn emitFlag(
    arena: Allocator,
    items: anytype,
    rect: Rect,
    paint: Paint,
) !void {
    const x0 = rect.x;
    const x1 = rect.x + rect.w;
    const y0 = rect.y;
    const y1 = rect.y + rect.h;
    const wave = @min(5.0, rect.h * 0.16);
    var ops: std.ArrayList(PathOp) = .empty;
    try ops.append(arena, .{ .move_to = .{ .x = x0, .y = y0 + wave } });
    try ops.append(arena, .{ .cubic_to = .{
        .c1 = .{ .x = x0 + rect.w * 0.33, .y = y0 },
        .c2 = .{ .x = x0 + rect.w * 0.67, .y = y0 + 2 * wave },
        .to = .{ .x = x1, .y = y0 + wave },
    } });
    try ops.append(arena, .{ .line_to = .{ .x = x1, .y = y1 - wave } });
    try ops.append(arena, .{ .cubic_to = .{
        .c1 = .{ .x = x0 + rect.w * 0.67, .y = y1 - 2 * wave },
        .c2 = .{ .x = x0 + rect.w * 0.33, .y = y1 },
        .to = .{ .x = x0, .y = y1 - wave },
    } });
    try ops.append(arena, .close);
    try appendPathGrow(arena, items, &ops, paint);
}

fn emitDelay(
    arena: Allocator,
    items: anytype,
    rect: Rect,
    paint: Paint,
) !void {
    const x0 = rect.x;
    const x1 = rect.x + rect.w;
    const y0 = rect.y;
    const y1 = rect.y + rect.h;
    const r = @min(rect.w * 0.5, rect.h * 0.5);
    var ops: std.ArrayList(PathOp) = .empty;
    try ops.append(arena, .{ .move_to = .{ .x = x0, .y = y0 } });
    try ops.append(arena, .{ .line_to = .{ .x = x1 - r, .y = y0 } });
    try ops.append(arena, .{ .cubic_to = .{
        .c1 = .{ .x = x1, .y = y0 },
        .c2 = .{ .x = x1, .y = y1 },
        .to = .{ .x = x1 - r, .y = y1 },
    } });
    try ops.append(arena, .{ .line_to = .{ .x = x0, .y = y1 } });
    try ops.append(arena, .close);
    try appendPathGrow(arena, items, &ops, paint);
}

fn emitBowRect(
    arena: Allocator,
    items: anytype,
    rect: Rect,
    paint: Paint,
) !void {
    const x0 = rect.x;
    const x1 = rect.x + rect.w;
    const y0 = rect.y;
    const y1 = rect.y + rect.h;
    const cy = rect.y + rect.h / 2;
    var ops: std.ArrayList(PathOp) = .empty;
    try ops.append(arena, .{ .move_to = .{ .x = x0, .y = y0 } });
    try ops.append(arena, .{ .line_to = .{ .x = x1, .y = y0 } });
    try ops.append(arena, .{ .quad_to = .{
        .ctrl = .{ .x = x0 + rect.w * 0.75, .y = cy },
        .to = .{ .x = x1, .y = y1 },
    } });
    try ops.append(arena, .{ .line_to = .{ .x = x0, .y = y1 } });
    try ops.append(arena, .{ .quad_to = .{
        .ctrl = .{ .x = x0 + rect.w * 0.25, .y = cy },
        .to = .{ .x = x0, .y = y0 },
    } });
    try ops.append(arena, .close);
    try appendPathGrow(arena, items, &ops, paint);
}

fn emitCurvedTrap(
    arena: Allocator,
    items: anytype,
    rect: Rect,
    paint: Paint,
) !void {
    const x0 = rect.x;
    const x1 = rect.x + rect.w;
    const y0 = rect.y;
    const y1 = rect.y + rect.h;
    const cy = rect.y + rect.h / 2;
    const inset = rect.h * 0.20;
    var ops: std.ArrayList(PathOp) = .empty;
    try ops.append(arena, .{ .move_to = .{ .x = x0, .y = y0 } });
    try ops.append(arena, .{ .line_to = .{ .x = x1, .y = y0 } });
    try ops.append(arena, .{ .quad_to = .{
        .ctrl = .{ .x = x0 + rect.w * 0.8, .y = cy },
        .to = .{ .x = x1 - inset, .y = y1 },
    } });
    try ops.append(arena, .{ .line_to = .{ .x = x0 + inset, .y = y1 } });
    try ops.append(arena, .{ .quad_to = .{
        .ctrl = .{ .x = x0 + rect.w * 0.2, .y = cy },
        .to = .{ .x = x0, .y = y0 },
    } });
    try ops.append(arena, .close);
    try appendPathGrow(arena, items, &ops, paint);
}

fn emitBucket(
    arena: Allocator,
    items: anytype,
    rect: Rect,
    paint: Paint,
) !void {
    const x0 = rect.x;
    const x1 = rect.x + rect.w;
    const y0 = rect.y;
    const y1 = rect.y + rect.h;
    const ry = @min(rect.h * 0.12, 7.0);
    const inset = @min(rect.w * 0.12, 14.0);
    var ops: std.ArrayList(PathOp) = .empty;
    try ops.append(arena, .{ .move_to = .{ .x = x0, .y = y0 + ry } });
    try ops.append(arena, .{ .line_to = .{ .x = x1, .y = y0 + ry } });
    try ops.append(arena, .{ .line_to = .{ .x = x1 - inset, .y = y1 } });
    try ops.append(arena, .{ .line_to = .{ .x = x0 + inset, .y = y1 } });
    try ops.append(arena, .close);
    try appendPathGrow(arena, items, &ops, paint);
    try appendEllipseGrow(arena, items, .{ .x = x0, .y = y0, .w = rect.w, .h = 2 * ry }, paint);
}

// Test-only helpers removed: use `size` and `boundary` for checks.
test "sizing fits labels" {
    const m: Metrics = .{ .max_line_w = 60, .line_count = 1, .line_h = 24 };
    const s = size(.rect, m);
    try std.testing.expectEqual(@as(f32, 120), s.w);
    try std.testing.expectEqual(@as(f32, 54), s.h);
    const d = size(.diam, m);
    try std.testing.expect(d.w > s.w);
    const c = size(.circle, m);
    try std.testing.expectApproxEqAbs(@as(f32, 1), c.w / c.h, 0.0001);
}

test "boundaries are finite and on the rect" {
    const rect: Rect = .{ .x = 0, .y = 0, .w = 100, .h = 50 };
    const boundary_shapes = [_]Shape{
        .rect, .rounded, .diam, .hex, .circle, .ellipse, .odd, .tri, .cyl,
    };
    const toward_points = [_]Point{
        .{ .x = 200, .y = 25 },
        .{ .x = 50, .y = 200 },
        .{ .x = -100, .y = -100 },
    };
    inline for (boundary_shapes) |shape| {
        inline for (toward_points) |toward| {
            const p = boundary(shape, rect, toward);
            try std.testing.expect(p.isFinite());
            try std.testing.expect(p.x >= -0.01 and p.x <= 100.01);
            try std.testing.expect(p.y >= -0.01 and p.y <= 50.01);
        }
    }
}

test "emit produces finite geometry for every shape" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rect: Rect = .{ .x = 10, .y = 20, .w = 160, .h = 60 };
    const paint: Paint = .{
        .fill = .{ .r = 0xEC, .g = 0xEC, .b = 0xFF },
        .stroke = .{ .r = 0x93, .g = 0x70, .b = 0xDB },
    };
    const Sink = struct {
        const Self = @This();

        arena: Allocator,
        items: std.ArrayList(scene.Item) = .empty,

        fn append(self: *Self, _: Allocator, item: scene.Item) !void {
            try self.items.append(self.arena, item);
        }
    };
    inline for (std.meta.tags(Shape)) |shape| {
        var sink: Sink = .{ .arena = arena };
        try emit(arena, &sink, shape, rect, paint, 5);
        try std.testing.expectEqual(@as(usize, emissionCount(shape)), sink.items.items.len);
        switch (shape) {
            .text => try std.testing.expectEqual(@as(usize, 0), sink.items.items.len),
            else => try std.testing.expect(sink.items.items.len >= 1),
        }
        for (sink.items.items) |*item| {
            switch (item.*) {
                .rect => |r| try std.testing.expect(r.rect.isFinite()),
                .ellipse => |e| try std.testing.expect(e.rect.isFinite()),
                .path => |path| for (path.ops) |op| try assertOpFinite(op),
                .text => unreachable,
            }
        }
    }
}

fn assertOpFinite(op: PathOp) !void {
    switch (op) {
        .move_to => |p| try std.testing.expect(p.isFinite()),
        .line_to => |p| try std.testing.expect(p.isFinite()),
        .quad_to => |q| {
            try std.testing.expect(q.ctrl.isFinite());
            try std.testing.expect(q.to.isFinite());
        },
        .cubic_to => |c| {
            try std.testing.expect(c.c1.isFinite());
            try std.testing.expect(c.c2.isFinite());
            try std.testing.expect(c.to.isFinite());
        },
        .arc_to => |a| {
            try std.testing.expect(a.to.isFinite());
            try std.testing.expect(math.isFinite(a.rx) and math.isFinite(a.ry));
        },
        .close => {},
    }
}
