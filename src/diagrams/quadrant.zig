//! Quadrant chart: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0` (`quadrant.jison`): a `quadrantChart`
//! header, optional `title`, `accTitle:`/`accDescr:`, `x-axis <low> --> <high>`,
//! `y-axis <low> --> <high>`, `quadrant-1`..`quadrant-4 <label>`, and points
//! `Name: [x, y]` with optional `:::class` and inline styles (`radius`,
//! `color`, `stroke-color`, `stroke-width`). `classDef` defines reusable point
//! styles. Coordinates must be finite and in 0..1. Frontmatter config such as
//! `chartWidth` is stripped by `preprocess.zig` and is not read here.
//!
//! The model is arena-owned: `parse` allocates the point and class slices in
//! `arena`; labels otherwise borrow `text`. Keep `text` and `arena` alive while
//! the model or a scene built from it is used. `layout` allocates the scene's
//! item, dot, box, and path storage in `arena`.

const std = @import("std");
const ascii = std.ascii;
const assert = std.debug.assert;
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");
const TextStyle = @import("../text.zig").Style;
const Theme = @import("../theme.zig").Theme;

const default_side: f32 = 360;
const point_radius_default: f32 = 5;
const point_padding: f32 = 5;
const label_gap: f32 = 8;
const tick_length: f32 = 4;
const title_gap: f32 = 10;
const axis_label_ratio: f32 = 0.875;
const point_label_ratio: f32 = 0.75;
const max_radius: f32 = 2000;
const max_label_height_ratio: f32 = 1.2;
const axis_op_count: usize = 24;
const title_arrow = " \u{27F6} ";
/// Arial tables under-measure the wider fallback fonts viewers pick for the
/// theme font stack; DejaVu Sans runs up to 16% wider. Scale measured widths
/// for margins, plot sizing, and collision boxes so rendered labels keep
/// their gap instead of clipping or colliding.
const fallback_width_scale: f32 = 1.2;
/// Point labels try a small deterministic ring of offsets around the dot so
/// corners and near neighbours find an empty spot before accepting overlap.
const candidate_rings: usize = 3;
const candidate_ring_step: f32 = 18;
const candidate_count: usize = candidate_rings * 8;

pub const PointStyle = struct {
    radius: ?f32 = null,
    color: ?scene.Color = null,
    stroke_color: ?scene.Color = null,
    stroke_width: ?f32 = null,
};

pub const Point = struct {
    label: []const u8,
    class_name: []const u8,
    x: f32,
    y: f32,
    style: PointStyle,

    pub fn init(label: []const u8, x: f32, y: f32) Point {
        return .{
            .label = label,
            .x = x,
            .y = y,
            .class_name = "",
            .style = .{},
        };
    }
};

pub const ClassDef = struct {
    name: []const u8,
    style: PointStyle,
};

pub const Model = struct {
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    x_low: ?[]const u8,
    x_high: ?[]const u8,
    y_low: ?[]const u8,
    y_high: ?[]const u8,
    /// Quadrant 1 is top right, 2 top left, 3 bottom left, 4 bottom right.
    quadrants: [4]?[]const u8,
    points: []const Point,
    classes: []const ClassDef,

    pub const empty: Model = .{
        .title = null,
        .acc_title = null,
        .acc_descr = null,
        .x_low = null,
        .x_high = null,
        .y_low = null,
        .y_high = null,
        .quadrants = .{ null, null, null, null },
        .points = &.{},
        .classes = &.{},
    };
};

const LineIterator = struct {
    rest: []const u8,

    fn next(self: *LineIterator) ?[]const u8 {
        if (self.rest.len == 0) return null;
        const end = mem.findScalar(u8, self.rest, '\n') orelse self.rest.len;
        var line = self.rest[0..end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        self.rest = if (end >= self.rest.len) "" else self.rest[end + 1 ..];
        return line;
    }
};

const Parser = struct {
    arena: Allocator,
    model: Model = .empty,
    points: std.ArrayList(Point) = .empty,
    classes: std.ArrayList(ClassDef) = .empty,
    lines: LineIterator,

    fn statement(self: *Parser, line: []const u8) !void {
        if (keywordRestCi(line, "title")) |rest| {
            self.model.title = nonEmptySlice(rest);
            return;
        }
        if (accColonRest(line, "accTitle")) |rest| {
            self.model.acc_title = nonEmptySlice(rest);
            return;
        }
        if (accColonRest(line, "accDescr")) |rest| {
            self.model.acc_descr = nonEmptySlice(rest);
            return;
        }
        if (accBlockRest(line, "accDescr")) |rest| {
            self.model.acc_descr = try parseAccDescrBlock(self.arena, rest, &self.lines);
            return;
        }
        if (keywordRestCi(line, "x-axis")) |rest| {
            try self.axis(rest, true);
            return;
        }
        if (keywordRestCi(line, "y-axis")) |rest| {
            try self.axis(rest, false);
            return;
        }
        if (keywordRestCi(line, "quadrant-1")) |rest| {
            try self.quadrantLabel(rest, 0);
            return;
        }
        if (keywordRestCi(line, "quadrant-2")) |rest| {
            try self.quadrantLabel(rest, 1);
            return;
        }
        if (keywordRestCi(line, "quadrant-3")) |rest| {
            try self.quadrantLabel(rest, 2);
            return;
        }
        if (keywordRestCi(line, "quadrant-4")) |rest| {
            try self.quadrantLabel(rest, 3);
            return;
        }
        if (keywordRestCi(line, "classDef")) |rest| {
            try self.classDef(rest);
            return;
        }
        const point = try parsePoint(line);
        try self.points.append(self.arena, point);
    }

    fn axis(self: *Parser, rest: []const u8, is_x: bool) !void {
        const text = mem.trim(u8, rest, " \t");
        if (text.len == 0) return error.InvalidSyntax;
        var low: ?[]const u8 = null;
        var high: ?[]const u8 = null;
        if (findArrowOutsideQuotes(text)) |arrow| {
            const left = labelOrNull(text[0..arrow]) orelse return error.InvalidSyntax;
            high = labelOrNull(text[arrow + 3 ..]);
            if (high == null) {
                low = try mem.concat(self.arena, u8, &.{ left, title_arrow });
            } else {
                low = left;
            }
        } else {
            low = labelOrNull(text) orelse return error.InvalidSyntax;
        }
        if (is_x) {
            if (low) |value| self.model.x_low = value;
            if (high) |value| self.model.x_high = value;
        } else {
            if (low) |value| self.model.y_low = value;
            if (high) |value| self.model.y_high = value;
        }
    }

    fn quadrantLabel(self: *Parser, rest: []const u8, index: usize) !void {
        const label = labelOrNull(rest) orelse return error.InvalidSyntax;
        self.model.quadrants[index] = label;
    }

    fn classDef(self: *Parser, rest: []const u8) !void {
        const trimmed = mem.trim(u8, rest, " \t");
        const split = mem.findAny(u8, trimmed, " \t") orelse return error.InvalidSyntax;
        if (split == 0) return error.InvalidSyntax;
        const name = trimmed[0..split];
        const styles_text = mem.trim(u8, trimmed[split..], " \t");
        if (styles_text.len == 0) return error.InvalidSyntax;
        const style = try parseStyles(styles_text);
        try self.classes.append(self.arena, .{ .name = name, .style = style });
    }
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var parser: Parser = .{ .arena = arena, .lines = .{ .rest = text } };
    var header_seen = false;
    while (parser.lines.next()) |raw_line| {
        const line = mem.trim(u8, stripComment(raw_line), " \t");
        if (line.len == 0) continue;
        if (!header_seen) {
            const rest = keywordRestCi(line, "quadrantChart") orelse return error.InvalidSyntax;
            header_seen = true;
            const tail = mem.trim(u8, rest, " \t");
            if (tail.len > 0) try parser.statement(tail);
            continue;
        }
        try parser.statement(line);
    }
    if (!header_seen) return error.InvalidSyntax;
    parser.model.points = try parser.points.toOwnedSlice(arena);
    parser.model.classes = try parser.classes.toOwnedSlice(arena);
    return parser.model;
}

const PointStart = struct {
    colon: usize,
    bracket: usize,
};

/// Finds the `: [` that opens a point's coordinates, skipping quoted text.
fn findPointStart(line: []const u8) ?PointStart {
    var i: usize = 0;
    var in_quotes = false;
    while (i < line.len) : (i += 1) {
        const byte = line[i];
        if (byte == '"') {
            in_quotes = !in_quotes;
            continue;
        }
        if (in_quotes or byte != ':') continue;
        var j = i + 1;
        while (j < line.len and (line[j] == ' ' or line[j] == '\t')) j += 1;
        if (j < line.len and line[j] == '[') return .{ .colon = i, .bracket = j };
    }
    return null;
}

fn parsePoint(line: []const u8) !Point {
    const start = findPointStart(line) orelse return error.InvalidSyntax;
    const head = mem.trim(u8, line[0..start.colon], " \t");
    var label_part = head;
    var class_name: []const u8 = "";
    if (findOutsideQuotes(head, ":::")) |marker| {
        label_part = mem.trim(u8, head[0..marker], " \t");
        class_name = mem.trim(u8, head[marker + 3 ..], " \t");
        if (!isWord(class_name)) return error.InvalidSyntax;
    }
    const label = labelOrNull(label_part) orelse return error.InvalidSyntax;
    const close = mem.findScalarPos(u8, line, start.bracket + 1, ']') orelse
        return error.InvalidSyntax;
    const inside = line[start.bracket + 1 .. close];
    const comma = mem.findScalar(u8, inside, ',') orelse return error.InvalidPoint;
    const x = parseCoordinate(inside[0..comma]) orelse return error.InvalidPoint;
    const y = parseCoordinate(inside[comma + 1 ..]) orelse return error.InvalidPoint;
    const rest = mem.trim(u8, line[close + 1 ..], " \t");
    const style: PointStyle = if (rest.len == 0) .{} else try parseStyles(rest);
    return .{
        .label = label,
        .class_name = class_name,
        .x = x,
        .y = y,
        .style = style,
    };
}

fn parseCoordinate(raw: []const u8) ?f32 {
    const value = parseNumberToken(mem.trim(u8, raw, " \t")) orelse return null;
    if (!(value >= 0.0 and value <= 1.0)) return null;
    return @floatCast(value);
}

fn parseStyles(raw: []const u8) !PointStyle {
    var style: PointStyle = .{};
    var rest = raw;
    while (true) {
        const comma = mem.findScalar(u8, rest, ',');
        const segment = mem.trim(u8, if (comma) |at| rest[0..at] else rest, " \t");
        if (segment.len == 0) return error.InvalidStyle;
        try applyStyle(&style, segment);
        const at = comma orelse return style;
        rest = rest[at + 1 ..];
    }
}

fn applyStyle(style: *PointStyle, segment: []const u8) !void {
    const colon = mem.findScalar(u8, segment, ':') orelse return error.InvalidStyle;
    const key = mem.trim(u8, segment[0..colon], " \t");
    const value = mem.trim(u8, segment[colon + 1 ..], " \t");
    if (mem.eql(u8, key, "radius")) {
        style.radius = parseUnsignedNumber(value) orelse return error.InvalidStyle;
    } else if (mem.eql(u8, key, "color")) {
        style.color = parseHexColor(value) orelse return error.InvalidStyle;
    } else if (mem.eql(u8, key, "stroke-color")) {
        style.stroke_color = parseHexColor(value) orelse return error.InvalidStyle;
    } else if (mem.eql(u8, key, "stroke-width")) {
        style.stroke_width = parsePixels(value) orelse return error.InvalidStyle;
    } else {
        return error.InvalidStyle;
    }
}

fn parseUnsignedNumber(raw: []const u8) ?f32 {
    if (raw.len == 0) return null;
    for (raw) |byte| {
        if (!ascii.isDigit(byte)) return null;
    }
    const value = std.fmt.parseFloat(f64, raw) catch return null;
    if (!math.isFinite(value)) return null;
    if (value > @as(f64, math.floatMax(f32))) return null;
    return @floatCast(value);
}

fn parsePixels(raw: []const u8) ?f32 {
    if (!mem.endsWith(u8, raw, "px")) return null;
    return parseUnsignedNumber(raw[0 .. raw.len - 2]);
}

fn parseHexColor(raw: []const u8) ?scene.Color {
    const hex_text = if (raw.len > 0 and raw[0] == '#') raw[1..] else raw;
    if (hex_text.len != 3 and hex_text.len != 6) return null;
    for (hex_text) |byte| {
        if (!ascii.isHex(byte)) return null;
    }
    if (hex_text.len == 3) {
        return .{
            .r = hexDigit(hex_text[0]) * 17,
            .g = hexDigit(hex_text[1]) * 17,
            .b = hexDigit(hex_text[2]) * 17,
            .a = 1.0,
        };
    }
    return .{
        .r = hexDigit(hex_text[0]) * 16 + hexDigit(hex_text[1]),
        .g = hexDigit(hex_text[2]) * 16 + hexDigit(hex_text[3]),
        .b = hexDigit(hex_text[4]) * 16 + hexDigit(hex_text[5]),
        .a = 1.0,
    };
}

fn hexDigit(byte: u8) u8 {
    return if (byte >= '0' and byte <= '9')
        byte - '0'
    else if (byte >= 'a' and byte <= 'f')
        byte - 'a' + 10
    else
        byte - 'A' + 10;
}

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------

const Frame = struct {
    left: f32,
    top: f32,
    side: f32,
    width: f32,
    height: f32,
    title_size: f32,
    axis_size: f32,
    point_size: f32,
    quad_size: f32,
};

const Dot = struct {
    cx: f32,
    cy: f32,
    radius: f32,
    paint: scene.Paint,
};

const Candidate = struct {
    pos: scene.Point,
    anchor: scene.TextAnchor,
    box: scene.Rect,
};

const LabelSpot = struct {
    pos: scene.Point,
    anchor: scene.TextAnchor,
    box: scene.Rect,
};

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    const frame = computeFrame(model, opts);
    var items: std.ArrayList(scene.Item) = .empty;
    try items.ensureTotalCapacity(arena, 14 + model.points.len * 2);
    emitQuadrants(&items, th, frame);
    try emitAxes(arena, &items, th, frame);
    emitQuadrantLabels(&items, model, opts, frame);
    emitAxisLabels(&items, model, opts, frame);
    emitTitle(&items, model, th, frame);
    const taken = try arena.alloc(scene.Rect, 4 + model.points.len * 2);
    try emitPoints(arena, &items, taken, model, opts, frame);
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = frame.width, .h = frame.height },
        .items = items.items,
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

fn computeFrame(model: Model, opts: Options) Frame {
    const th = opts.theme;
    const title_size = th.font_size;
    const axis_size: f32 = @round(th.font_size * axis_label_ratio);
    const point_size: f32 = @round(th.font_size * point_label_ratio);
    const line_h = th.label_line_height;
    const pad = th.diagram_padding;

    const has_x = model.x_low != null or model.x_high != null;
    const has_y = model.y_low != null or model.y_high != null;
    const x_low_w = measureOptional(opts, model.x_low, axis_size);
    const x_high_w = measureOptional(opts, model.x_high, axis_size);
    const y_low_w = measureOptional(opts, model.y_low, axis_size);
    const y_high_w = measureOptional(opts, model.y_high, axis_size);
    const title_w: f32 = if (model.title) |title|
        layoutWidth(opts, title, title_size, .{ .bold = true })
    else
        0;
    const axis_h = axis_size * line_h;
    const title_h: f32 = if (model.title != null) title_size * line_h else 0;
    const title_space: f32 = if (title_h > 0) title_h + title_gap else 0;

    var side: f32 = @max(default_side, x_low_w + x_high_w + 20);
    const left_margin = @max(
        if (has_y) @max(y_low_w, y_high_w) + label_gap else 0,
        tick_length,
    );
    const bottom_space = tick_length + 4 + (if (has_x) axis_h else 0);
    const top = pad + title_space;
    var width = pad + left_margin + side + pad;
    if (title_w + 2 * pad > width) {
        side += title_w + 2 * pad - width;
        width = pad + left_margin + side + pad;
    }
    return .{
        .left = pad + left_margin,
        .top = top,
        .side = side,
        .width = width,
        .height = top + side + bottom_space + pad,
        .title_size = title_size,
        .axis_size = axis_size,
        .point_size = point_size,
        .quad_size = th.font_size,
    };
}

fn layoutWidth(opts: Options, label: []const u8, size: f32, style: TextStyle) f32 {
    return opts.measurer.width(label, size, style) * fallback_width_scale;
}

fn measureOptional(opts: Options, maybe: ?[]const u8, size: f32) f32 {
    const value = maybe orelse return 0;
    return layoutWidth(opts, value, size, .{});
}

fn quadrantFills(th: Theme) [4]scene.Color {
    return .{ th.primary_color, th.secondary_color, th.tertiary, th.activation_bkg };
}

fn emitQuadrants(items: *std.ArrayList(scene.Item), th: Theme, frame: Frame) void {
    const half = frame.side / 2;
    const fills = quadrantFills(th);
    const border = withAlpha(th.primary_border, 0.45);
    const positions = [4][2]f32{
        .{ frame.left + half, frame.top },
        .{ frame.left, frame.top },
        .{ frame.left, frame.top + half },
        .{ frame.left + half, frame.top + half },
    };
    for (positions, 0..) |pos, index| {
        items.appendAssumeCapacity(.{ .rect = .{
            .rect = .{ .x = pos[0], .y = pos[1], .w = half, .h = half },
            .paint = .{ .fill = fills[index], .stroke = border, .stroke_width = 1.0 },
        } });
    }
}

fn emitAxes(arena: Allocator, items: *std.ArrayList(scene.Item), th: Theme, frame: Frame) !void {
    const ops = try arena.alloc(scene.PathOp, axis_op_count);
    const left = frame.left;
    const top = frame.top;
    const right = left + frame.side;
    const bottom = top + frame.side;
    var op: usize = 0;
    op = pushSegment(ops, op, .{ .x = left, .y = top }, .{ .x = left, .y = bottom });
    op = pushSegment(ops, op, .{ .x = left, .y = bottom }, .{ .x = right, .y = bottom });
    for (0..5) |i| {
        const frac = @as(f32, @floatFromInt(i)) / 4;
        const x = left + frac * frame.side;
        op = pushSegment(ops, op, .{ .x = x, .y = bottom }, .{ .x = x, .y = bottom + tick_length });
        const y = top + frac * frame.side;
        op = pushSegment(ops, op, .{ .x = left, .y = y }, .{ .x = left - tick_length, .y = y });
    }
    assert(op == ops.len);
    items.appendAssumeCapacity(.{ .path = .{ .ops = ops, .paint = .{
        .stroke = th.line_color,
        .stroke_width = th.stroke_width,
    } } });
}

fn pushSegment(ops: []scene.PathOp, op: usize, a: scene.Point, b: scene.Point) usize {
    ops[op] = .{ .move_to = a };
    ops[op + 1] = .{ .line_to = b };
    return op + 2;
}

fn quadrantSpot(index: usize, frame: Frame, w: f32, h: f32) LabelSpot {
    const left = frame.left + label_gap;
    const right = frame.left + frame.side - label_gap;
    const top = frame.top + label_gap;
    const bottom = frame.top + frame.side - label_gap;
    return switch (index) {
        0 => .{
            .pos = .{ .x = right, .y = top + h / 2 },
            .anchor = .end,
            .box = .{ .x = right - w, .y = top, .w = w, .h = h },
        },
        1 => .{
            .pos = .{ .x = left, .y = top + h / 2 },
            .anchor = .start,
            .box = .{ .x = left, .y = top, .w = w, .h = h },
        },
        2 => .{
            .pos = .{ .x = left, .y = bottom - h / 2 },
            .anchor = .start,
            .box = .{ .x = left, .y = bottom - h, .w = w, .h = h },
        },
        else => .{
            .pos = .{ .x = right, .y = bottom - h / 2 },
            .anchor = .end,
            .box = .{ .x = right - w, .y = bottom - h, .w = w, .h = h },
        },
    };
}

fn emitQuadrantLabels(
    items: *std.ArrayList(scene.Item),
    model: Model,
    opts: Options,
    frame: Frame,
) void {
    const th = opts.theme;
    const q_h = frame.quad_size * max_label_height_ratio;
    for (model.quadrants, 0..) |maybe_label, index| {
        const label = maybe_label orelse continue;
        if (label.len == 0) continue;
        const w = layoutWidth(opts, label, frame.quad_size, .{});
        const spot = quadrantSpot(index, frame, w, q_h);
        items.appendAssumeCapacity(.{ .text = .{
            .pos = spot.pos,
            .text = label,
            .size = frame.quad_size,
            .anchor = spot.anchor,
            .baseline = .middle,
            .color = th.text_color,
        } });
    }
}

fn emitTitle(items: *std.ArrayList(scene.Item), model: Model, th: Theme, frame: Frame) void {
    const title = model.title orelse return;
    if (title.len == 0) return;
    const title_h = frame.title_size * th.label_line_height;
    items.appendAssumeCapacity(.{ .text = .{
        .pos = .{ .x = frame.width / 2, .y = th.diagram_padding + title_h / 2 },
        .text = title,
        .size = frame.title_size,
        .anchor = .middle,
        .baseline = .middle,
        .weight = .bold,
        .color = th.text_color,
    } });
}

fn emitAxisLabels(
    items: *std.ArrayList(scene.Item),
    model: Model,
    opts: Options,
    frame: Frame,
) void {
    const th = opts.theme;
    const axis_h = frame.axis_size * th.label_line_height;
    const plot_bottom = frame.top + frame.side;
    const x_label_y = plot_bottom + tick_length + 4 + axis_h / 2;
    const color = th.text_color;
    if (model.x_low) |label| {
        if (label.len > 0) {
            items.appendAssumeCapacity(axisText(
                label,
                frame.left,
                x_label_y,
                .start,
                frame,
                color,
            ));
        }
    }
    if (model.x_high) |label| {
        if (label.len > 0) {
            items.appendAssumeCapacity(axisText(
                label,
                frame.left + frame.side,
                x_label_y,
                .end,
                frame,
                color,
            ));
        }
    }
    if (model.y_low) |label| {
        if (label.len > 0) {
            items.appendAssumeCapacity(axisText(
                label,
                frame.left - label_gap,
                plot_bottom - axis_h / 2,
                .end,
                frame,
                color,
            ));
        }
    }
    if (model.y_high) |label| {
        if (label.len > 0) {
            items.appendAssumeCapacity(axisText(
                label,
                frame.left - label_gap,
                frame.top + axis_h / 2,
                .end,
                frame,
                color,
            ));
        }
    }
}

fn axisText(
    label: []const u8,
    x: f32,
    y: f32,
    anchor: scene.TextAnchor,
    frame: Frame,
    color: scene.Color,
) scene.Item {
    return .{ .text = .{
        .pos = .{ .x = x, .y = y },
        .text = label,
        .size = frame.axis_size,
        .anchor = anchor,
        .baseline = .middle,
        .color = color,
    } };
}

fn emitPoints(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    taken: []scene.Rect,
    model: Model,
    opts: Options,
    frame: Frame,
) !void {
    const th = opts.theme;
    const dots = try collectDots(arena, model, th, frame);
    var taken_len: usize = 0;
    addQuadrantBoxes(taken, &taken_len, model, opts, frame);
    for (dots) |dot| {
        const diameter = dot.radius * 2;
        const rect: scene.Rect = .{
            .x = dot.cx - dot.radius,
            .y = dot.cy - dot.radius,
            .w = diameter,
            .h = diameter,
        };
        items.appendAssumeCapacity(.{ .ellipse = .{ .rect = rect, .paint = dot.paint } });
        taken[taken_len] = rect;
        taken_len += 1;
    }
    emitPointLabels(items, taken, &taken_len, model, opts, frame, dots);
}

fn collectDots(arena: Allocator, model: Model, th: Theme, frame: Frame) ![]Dot {
    const dots = try arena.alloc(Dot, model.points.len);
    for (model.points, 0..) |point, index| {
        if (!math.isFinite(point.x) or !math.isFinite(point.y)) return error.InvalidModel;
        if (point.x < 0 or point.x > 1 or point.y < 0 or point.y > 1) {
            return error.InvalidModel;
        }
        const style = resolveStyle(model, point);
        const cx = frame.left + point.x * frame.side;
        const cy = frame.top + (1 - point.y) * frame.side;
        // Keep a styled radius inside the view box even for huge values.
        const edge = @min(@min(cx, frame.width - cx), @min(cy, frame.height - cy));
        const radius = @min(style.radius orelse point_radius_default, @min(max_radius, edge));
        dots[index] = .{
            .cx = cx,
            .cy = cy,
            .radius = @max(radius, 0),
            .paint = pointPaint(style, th),
        };
    }
    return dots;
}

fn addQuadrantBoxes(
    taken: []scene.Rect,
    taken_len: *usize,
    model: Model,
    opts: Options,
    frame: Frame,
) void {
    const q_h = frame.quad_size * max_label_height_ratio;
    for (model.quadrants, 0..) |maybe_label, index| {
        const label = maybe_label orelse continue;
        if (label.len == 0) continue;
        const w = layoutWidth(opts, label, frame.quad_size, .{});
        taken[taken_len.*] = quadrantSpot(index, frame, w, q_h).box;
        taken_len.* += 1;
    }
}

fn emitPointLabels(
    items: *std.ArrayList(scene.Item),
    taken: []scene.Rect,
    taken_len: *usize,
    model: Model,
    opts: Options,
    frame: Frame,
    dots: []const Dot,
) void {
    const th = opts.theme;
    const label_h = frame.point_size * max_label_height_ratio;
    const bounds: scene.Rect = .{
        .x = frame.left,
        .y = frame.top,
        .w = frame.side,
        .h = frame.side,
    };
    for (model.points, 0..) |point, index| {
        if (point.label.len == 0) continue;
        const w = layoutWidth(opts, point.label, frame.point_size, .{});
        const dot = dots[index];
        const cands = pointCandidates(dot.cx, dot.cy, dot.radius, w, label_h);
        const chosen = chooseLabel(cands, taken[0..taken_len.*], bounds);
        items.appendAssumeCapacity(.{ .text = .{
            .pos = chosen.pos,
            .text = point.label,
            .size = frame.point_size,
            .anchor = chosen.anchor,
            .baseline = .middle,
            .color = th.text_color,
        } });
        taken[taken_len.*] = chosen.box;
        taken_len.* += 1;
    }
}

fn pointCandidates(cx: f32, cy: f32, reach: f32, w: f32, h: f32) [candidate_count]Candidate {
    const gap = point_padding;
    const half_h = h / 2;
    var out: [candidate_count]Candidate = undefined;
    var index: usize = 0;
    for (0..candidate_rings) |ring| {
        const step = reach + gap + @as(f32, @floatFromInt(ring)) * candidate_ring_step;
        out[index] = boxCandidate(.{
            .x = cx + step,
            .y = cy - half_h,
            .w = w,
            .h = h,
        }, .start);
        index += 1;
        out[index] = boxCandidate(.{
            .x = cx - step - w,
            .y = cy - half_h,
            .w = w,
            .h = h,
        }, .end);
        index += 1;
        out[index] = boxCandidate(.{
            .x = cx - w / 2,
            .y = cy - step - h,
            .w = w,
            .h = h,
        }, .middle);
        index += 1;
        out[index] = boxCandidate(.{
            .x = cx - w / 2,
            .y = cy + step,
            .w = w,
            .h = h,
        }, .middle);
        index += 1;
        out[index] = boxCandidate(.{
            .x = cx + step,
            .y = cy - step - h,
            .w = w,
            .h = h,
        }, .start);
        index += 1;
        out[index] = boxCandidate(.{
            .x = cx - step - w,
            .y = cy - step - h,
            .w = w,
            .h = h,
        }, .end);
        index += 1;
        out[index] = boxCandidate(.{
            .x = cx + step,
            .y = cy + step,
            .w = w,
            .h = h,
        }, .start);
        index += 1;
        out[index] = boxCandidate(.{
            .x = cx - step - w,
            .y = cy + step,
            .w = w,
            .h = h,
        }, .end);
        index += 1;
    }
    assert(index == candidate_count);
    return out;
}

fn boxCandidate(box: scene.Rect, anchor: scene.TextAnchor) Candidate {
    const x = switch (anchor) {
        .start => box.x,
        .middle => box.x + box.w / 2,
        .end => box.x + box.w,
    };
    return .{
        .pos = .{ .x = x, .y = box.y + box.h / 2 },
        .anchor = anchor,
        .box = box,
    };
}

fn chooseLabel(
    cands: [candidate_count]Candidate,
    taken: []const scene.Rect,
    bounds: scene.Rect,
) Candidate {
    var best: ?Candidate = null;
    var best_overlap: f32 = math.inf(f32);
    for (cands) |cand| {
        const placed = clampCandidate(cand, bounds) orelse continue;
        var overlap: f32 = 0;
        for (taken) |box| overlap += overlapArea(placed.box, box);
        if (overlap == 0) return placed;
        if (overlap < best_overlap) {
            best_overlap = overlap;
            best = placed;
        }
    }
    if (best) |chosen| return chosen;
    return centeredFallback(cands[2], bounds);
}

fn clampCandidate(cand: Candidate, bounds: scene.Rect) ?Candidate {
    if (cand.box.w > bounds.w or cand.box.h > bounds.h) return null;
    var box = cand.box;
    box.x = clamp(box.x, bounds.x, bounds.x + bounds.w - box.w);
    box.y = clamp(box.y, bounds.y, bounds.y + bounds.h - box.h);
    return boxCandidate(box, cand.anchor);
}

fn centeredFallback(cand: Candidate, bounds: scene.Rect) Candidate {
    const w = cand.box.w;
    const h = cand.box.h;
    const half_w = w / 2;
    const half_h = h / 2;
    const x = if (w <= bounds.w)
        clamp(cand.pos.x, bounds.x + half_w, bounds.x + bounds.w - half_w)
    else
        bounds.x + bounds.w / 2;
    const y = if (h <= bounds.h)
        clamp(cand.pos.y, bounds.y + half_h, bounds.y + bounds.h - half_h)
    else
        bounds.y + bounds.h / 2;
    return .{
        .pos = .{ .x = x, .y = y },
        .anchor = .middle,
        .box = .{ .x = x - half_w, .y = y - half_h, .w = w, .h = h },
    };
}

fn overlapArea(a: scene.Rect, b: scene.Rect) f32 {
    const left = @max(a.x, b.x);
    const right = @min(a.x + a.w, b.x + b.w);
    const top = @max(a.y, b.y);
    const bottom = @min(a.y + a.h, b.y + b.h);
    if (right <= left or bottom <= top) return 0;
    return (right - left) * (bottom - top);
}

fn clamp(value: f32, low: f32, high: f32) f32 {
    if (value < low) return low;
    if (value > high) return high;
    return value;
}

fn resolveStyle(model: Model, point: Point) PointStyle {
    var style = findClassStyle(model.classes, point.class_name);
    if (point.style.radius) |value| style.radius = value;
    if (point.style.color) |value| style.color = value;
    if (point.style.stroke_color) |value| style.stroke_color = value;
    if (point.style.stroke_width) |value| style.stroke_width = value;
    return style;
}

fn findClassStyle(classes: []const ClassDef, name: []const u8) PointStyle {
    if (name.len == 0) return .{};
    var index = classes.len;
    while (index > 0) {
        index -= 1;
        if (mem.eql(u8, classes[index].name, name)) return classes[index].style;
    }
    return .{};
}

fn pointPaint(style: PointStyle, th: Theme) scene.Paint {
    const fill = style.color orelse th.primary_border;
    var paint: scene.Paint = .{ .fill = fill };
    if (style.stroke_color) |stroke| {
        paint.stroke = stroke;
        paint.stroke_width = @min(style.stroke_width orelse 1.0, 400);
    } else if (style.stroke_width) |width| {
        paint.stroke = fill;
        paint.stroke_width = @min(width, 400);
    }
    return paint;
}

fn withAlpha(color: scene.Color, alpha: f32) scene.Color {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = alpha };
}

// ---------------------------------------------------------------------------
// Lexing helpers
// ---------------------------------------------------------------------------

fn keywordRestCi(line: []const u8, word: []const u8) ?[]const u8 {
    if (line.len < word.len) return null;
    if (!ascii.eqlIgnoreCase(line[0..word.len], word)) return null;
    if (line.len == word.len) return line[word.len..];
    const next = line[word.len];
    if (next != ' ' and next != '\t') return null;
    return line[word.len..];
}

fn accColonRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!ascii.startsWithIgnoreCase(line, word)) return null;
    var index = word.len;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) index += 1;
    if (index >= line.len or line[index] != ':') return null;
    return line[index + 1 ..];
}

fn accBlockRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!ascii.startsWithIgnoreCase(line, word)) return null;
    var index = word.len;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) index += 1;
    if (index >= line.len or line[index] != '{') return null;
    return line[index + 1 ..];
}

fn parseAccDescrBlock(
    arena: Allocator,
    first: []const u8,
    lines: *LineIterator,
) !?[]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    var chunk = first;
    while (true) {
        if (mem.findScalar(u8, chunk, '}')) |close| {
            const piece = mem.trimEnd(u8, chunk[0..close], " \t\r");
            try appendBlockPiece(arena, &buffer, piece);
            const joined = try buffer.toOwnedSlice(arena);
            const trimmed = mem.trim(u8, joined, " \t\r\n");
            return if (trimmed.len == 0) null else trimmed;
        }
        try appendBlockPiece(arena, &buffer, mem.trimEnd(u8, chunk, " \t\r"));
        chunk = lines.next() orelse return error.InvalidSyntax;
    }
}

fn appendBlockPiece(arena: Allocator, buffer: *std.ArrayList(u8), piece: []const u8) !void {
    if (piece.len == 0 and buffer.items.len == 0) return;
    if (buffer.items.len > 0) try buffer.append(arena, '\n');
    try buffer.appendSlice(arena, piece);
}

/// Trims outer whitespace and removes surrounding double quotes or markdown
/// quotes (`"` + backtick pairs). The result borrows `raw`.
fn labelOrNull(raw: []const u8) ?[]const u8 {
    var value = mem.trim(u8, raw, " \t");
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
        if (value.len >= 4 and value[1] == '`' and value[value.len - 2] == '`') {
            value = value[2 .. value.len - 2];
        } else {
            value = value[1 .. value.len - 1];
        }
    }
    value = mem.trim(u8, value, " \t");
    return if (value.len == 0) null else value;
}

fn nonEmptySlice(raw: []const u8) ?[]const u8 {
    const value = mem.trim(u8, raw, " \t");
    return if (value.len == 0) null else value;
}

fn findOutsideQuotes(text: []const u8, needle: []const u8) ?usize {
    var index: usize = 0;
    var in_quotes = false;
    while (index + needle.len <= text.len) : (index += 1) {
        if (text[index] == '"') {
            in_quotes = !in_quotes;
            continue;
        }
        if (!in_quotes and mem.startsWith(u8, text[index..], needle)) return index;
    }
    return null;
}

fn findArrowOutsideQuotes(text: []const u8) ?usize {
    return findOutsideQuotes(text, "-->");
}

fn isWord(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        if (!ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return true;
}

fn stripComment(line: []const u8) []const u8 {
    var in_quotes = false;
    var index: usize = 0;
    while (index < line.len) : (index += 1) {
        const byte = line[index];
        if (byte == '"') {
            in_quotes = !in_quotes;
            continue;
        }
        if (!in_quotes and byte == '%' and index + 1 < line.len and line[index + 1] == '%') {
            return line[0..index];
        }
    }
    return line;
}

/// Parses the literal number grammar `[+-]?(\d+(\.\d+)?|\.\d+)`.
fn parseNumberToken(raw: []const u8) ?f64 {
    if (raw.len == 0) return null;
    var index: usize = 0;
    if (raw[index] == '+' or raw[index] == '-') index += 1;
    if (index >= raw.len) return null;
    var digits: usize = 0;
    while (index < raw.len and ascii.isDigit(raw[index])) : (index += 1) digits += 1;
    if (index < raw.len and raw[index] == '.') {
        index += 1;
        const fraction_start = index;
        while (index < raw.len and ascii.isDigit(raw[index])) : (index += 1) {}
        if (index == fraction_start) return null;
    } else if (digits == 0) {
        return null;
    }
    if (index != raw.len) return null;
    const value = std.fmt.parseFloat(f64, raw) catch return null;
    if (!math.isFinite(value)) return null;
    return value;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const docs_quadrant_1 =
    "quadrantChart\n" ++
    "    title Reach and engagement of campaigns\n" ++
    "    x-axis Low Reach --> High Reach\n" ++
    "    y-axis Low Engagement --> High Engagement\n" ++
    "    quadrant-1 We should expand\n" ++
    "    quadrant-2 Need to promote\n" ++
    "    quadrant-3 Re-evaluate\n" ++
    "    quadrant-4 May be improved\n" ++
    "    Campaign A: [0.3, 0.6]\n" ++
    "    Campaign B: [0.45, 0.23]\n" ++
    "    Campaign C: [0.57, 0.69]\n" ++
    "    Campaign D: [0.78, 0.34]\n" ++
    "    Campaign E: [0.40, 0.34]\n" ++
    "    Campaign F: [0.35, 0.78]\n";

const docs_quadrant_2 =
    "---\n" ++
    "config:\n" ++
    "  quadrantChart:\n" ++
    "    chartWidth: 400\n" ++
    "    chartHeight: 400\n" ++
    "  themeVariables:\n" ++
    "    quadrant1TextFill: \"ff0000\"\n" ++
    "---\n" ++
    "quadrantChart\n" ++
    "  x-axis Urgent --> Not Urgent\n" ++
    "  y-axis Not Important --> \"Important \u{2764}\"\n" ++
    "  quadrant-1 Plan\n" ++
    "  quadrant-2 Do\n" ++
    "  quadrant-3 Delegate\n" ++
    "  quadrant-4 Delete\n";

const docs_quadrant_3 =
    "quadrantChart\n" ++
    "  title Reach and engagement of campaigns\n" ++
    "  x-axis Low Reach --> High Reach\n" ++
    "  y-axis Low Engagement --> High Engagement\n" ++
    "  quadrant-1 We should expand\n" ++
    "  quadrant-2 Need to promote\n" ++
    "  quadrant-3 Re-evaluate\n" ++
    "  quadrant-4 May be improved\n" ++
    "  Campaign A: [0.9, 0.0] radius: 12\n" ++
    "  Campaign B:::class1: [0.8, 0.1] color: #ff3300, radius: 10\n" ++
    "  Campaign C: [0.7, 0.2] radius: 25, color: #00ff33, stroke-color: #10f0f0\n" ++
    "  Campaign D: [0.6, 0.3] radius: 15, stroke-color: #00ff0f, " ++
    "stroke-width: 5px ,color: #ff33f0\n" ++
    "  Campaign E:::class2: [0.5, 0.4]\n" ++
    "  Campaign F:::class3: [0.4, 0.5] color: #0000ff\n" ++
    "  classDef class1 color: #109060\n" ++
    "  classDef class2 color: #908342, radius : 10, stroke-color: #310085, " ++
    "stroke-width: 10px\n" ++
    "  classDef class3 color: #f00fff, radius : 10\n";

fn stripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---\n")) return source;
    const rest = source[4..];
    const close = mem.find(u8, rest, "\n---\n") orelse return source;
    return rest[close + "\n---\n".len ..];
}

fn renderSvg(arena: Allocator, source: []const u8, opts: Options) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var out: Io.Writer.Allocating = .init(arena);
    try svg_mod.write(&sc, &out.writer);
    return out.written();
}

fn expectPointInside(point: scene.Point, box: scene.Rect) !void {
    try testing.expect(point.isFinite());
    try testing.expect(point.x >= box.x - 0.01);
    try testing.expect(point.x <= box.x + box.w + 0.01);
    try testing.expect(point.y >= box.y - 0.01);
    try testing.expect(point.y <= box.y + box.h + 0.01);
}

fn expectRectInside(rect: scene.Rect, box: scene.Rect) !void {
    try testing.expect(rect.isFinite());
    try testing.expect(rect.x >= box.x - 0.01);
    try testing.expect(rect.y >= box.y - 0.01);
    try testing.expect(rect.x + rect.w <= box.x + box.w + 0.01);
    try testing.expect(rect.y + rect.h <= box.y + box.h + 0.01);
}

fn expectSceneInside(sc: scene.Scene) !void {
    const box = sc.view_box;
    try testing.expect(box.isFinite());
    try testing.expect(box.w > 0);
    try testing.expect(box.h > 0);
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| try expectRectInside(r.rect, box),
            .ellipse => |e| try expectRectInside(e.rect, box),
            .path => |p| {
                for (p.ops) |op| switch (op) {
                    .move_to => |pt| try expectPointInside(pt, box),
                    .line_to => |pt| try expectPointInside(pt, box),
                    .quad_to => |q| {
                        try expectPointInside(q.ctrl, box);
                        try expectPointInside(q.to, box);
                    },
                    .cubic_to => |c| {
                        try expectPointInside(c.c1, box);
                        try expectPointInside(c.c2, box);
                        try expectPointInside(c.to, box);
                    },
                    .arc_to => |a| try expectPointInside(a.to, box),
                    .close => {},
                };
            },
            .text => |t| try expectPointInside(t.pos, box),
        }
    }
}

fn expectRenderOk(arena: Allocator, source: []const u8, opts: Options) ![]const u8 {
    const first = try renderSvg(arena, source, opts);
    try testing.expectStringStartsWith(first, "<svg ");
    try testing.expectStringEndsWith(first, "</g></svg>");
    try testing.expect(mem.find(u8, first, "NaN") == null);
    try testing.expect(mem.find(u8, first, "inf") == null);
    try testing.expect(mem.find(u8, first, "-0\"") == null);
    const sc = try renderScene(arena, source, opts);
    try expectSceneInside(sc);
    const second = try renderSvg(arena, source, opts);
    try testing.expectEqualStrings(first, second);
    return first;
}

test "parse docs example 1" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try parse(arena, docs_quadrant_1);
    try testing.expectEqualStrings("Reach and engagement of campaigns", model.title.?);
    try testing.expectEqualStrings("Low Reach", model.x_low.?);
    try testing.expectEqualStrings("High Reach", model.x_high.?);
    try testing.expectEqualStrings("Low Engagement", model.y_low.?);
    try testing.expectEqualStrings("High Engagement", model.y_high.?);
    try testing.expectEqualStrings("We should expand", model.quadrants[0].?);
    try testing.expectEqualStrings("Need to promote", model.quadrants[1].?);
    try testing.expectEqualStrings("Re-evaluate", model.quadrants[2].?);
    try testing.expectEqualStrings("May be improved", model.quadrants[3].?);
    try testing.expectEqual(@as(usize, 6), model.points.len);
    try testing.expectEqualStrings("Campaign A", model.points[0].label);
    try testing.expectEqual(@as(f32, 0.3), model.points[0].x);
    try testing.expectEqual(@as(f32, 0.6), model.points[0].y);
    try testing.expectEqualStrings("Campaign F", model.points[5].label);
    try testing.expectEqual(@as(f32, 0.35), model.points[5].x);
    try testing.expectEqual(@as(f32, 0.78), model.points[5].y);
}

test "parse docs example 2 labels and render without points" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = stripFrontmatter(docs_quadrant_2);
    const model = try parse(arena, source);
    try testing.expectEqualStrings("Urgent", model.x_low.?);
    try testing.expectEqualStrings("Not Urgent", model.x_high.?);
    try testing.expectEqualStrings("Not Important", model.y_low.?);
    try testing.expectEqualStrings("Important \u{2764}", model.y_high.?);
    try testing.expectEqualStrings("Plan", model.quadrants[0].?);
    try testing.expectEqualStrings("Do", model.quadrants[1].?);
    try testing.expectEqualStrings("Delegate", model.quadrants[2].?);
    try testing.expectEqualStrings("Delete", model.quadrants[3].?);
    try testing.expectEqual(@as(usize, 0), model.points.len);
    const svg = try expectRenderOk(arena, source, .{});
    const needles = [_][]const u8{
        "Urgent",
        "Not Urgent",
        "Not Important",
        "Important \u{2764}",
        "Plan",
        "Do",
        "Delegate",
        "Delete",
    };
    for (needles) |needle| {
        try testing.expect(mem.find(u8, svg, needle) != null);
    }
}

test "parse docs example 3 styles and classes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try parse(arena, docs_quadrant_3);
    try testing.expectEqual(@as(usize, 6), model.points.len);
    try testing.expectEqual(@as(usize, 3), model.classes.len);
    try testing.expectEqual(@as(f32, 12), model.points[0].style.radius.?);
    try testing.expectEqualStrings("class1", model.points[1].class_name);
    try testing.expectEqual(@as(u8, 0xFF), model.points[1].style.color.?.r);
    try testing.expectEqual(@as(u8, 0x33), model.points[1].style.color.?.g);
    try testing.expectEqual(@as(u8, 0x00), model.points[1].style.color.?.b);
    try testing.expectEqual(@as(f32, 5), model.points[3].style.stroke_width.?);
    try testing.expectEqual(@as(u8, 0x0F), model.points[3].style.stroke_color.?.b);
    // Class styles resolve in layout; Campaign E inherits class2.
    const th: Theme = .default;
    const style_e = resolveStyle(model, model.points[4]);
    try testing.expectEqual(@as(f32, 10), style_e.radius.?);
    try testing.expectEqual(@as(f32, 10), style_e.stroke_width.?);
    const paint_e = pointPaint(style_e, th);
    try testing.expectEqual(@as(u8, 0x90), paint_e.fill.?.r);
    try testing.expectEqual(@as(u8, 0x85), paint_e.stroke.?.b);
    // Campaign B overrides class1's color with its inline color.
    const paint_b = pointPaint(resolveStyle(model, model.points[1]), th);
    try testing.expectEqual(@as(u8, 0xFF), paint_b.fill.?.r);
    try testing.expectEqual(@as(u8, 0x33), paint_b.fill.?.g);
    try testing.expectEqual(@as(u8, 0x00), paint_b.fill.?.b);
}

test "parse case-insensitive keywords, unicode, and axis quirks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "%% leading comment\n" ++
        "QuadRantChart   \n" ++
        "     TiTle this Is title    \n" ++
        "       x-AxIs         \"Urgent(* +=[\u{2764}\"     -->        " ++
        "\"Not Urgent (* +=[\u{2764}\"\n" ++
        "       y-AxIs         \"\u{4F4E}\u{53C2}\u{4E0E}\u{5EA6}\"  --> \n" ++
        "     QuaDrant-1 \"Plan(* +=[\u{2764}\"\n" ++
        "     QuaDrant-2 \u{9700}\u{8981}\u{63A8}\u{5E7F}\n" ++
        "     \"Point1 : (* +=[\u{2764}\": [1, 0]   \n" ++
        "     \u{4EA7}\u{54C1}A: [0.3, 0.6] %% trailing\n";
    const model = try parse(arena, source);
    try testing.expectEqualStrings("this Is title", model.title.?);
    try testing.expectEqualStrings("Urgent(* +=[\u{2764}", model.x_low.?);
    try testing.expectEqualStrings("Not Urgent (* +=[\u{2764}", model.x_high.?);
    // A trailing arrow with no right side appends Mermaid's arrow suffix.
    try testing.expectEqualStrings("\u{4F4E}\u{53C2}\u{4E0E}\u{5EA6} \u{27F6} ", model.y_low.?);
    try testing.expect(model.y_high == null);
    try testing.expectEqualStrings("Plan(* +=[\u{2764}", model.quadrants[0].?);
    try testing.expectEqualStrings("\u{9700}\u{8981}\u{63A8}\u{5E7F}", model.quadrants[1].?);
    try testing.expectEqualStrings("Point1 : (* +=[\u{2764}", model.points[0].label);
    try testing.expectEqual(@as(f32, 1), model.points[0].x);
    try testing.expectEqual(@as(f32, 0), model.points[0].y);
    try testing.expectEqualStrings("\u{4EA7}\u{54C1}A", model.points[1].label);
}

test "parse accessibility lines and block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "quadrantChart\n" ++
        "accTitle: Accessible chart\n" ++
        "accDescr {\n" ++
        "  first line\n" ++
        "    indented line\n" ++
        "}\n" ++
        "x-axis Low --> High\n";
    const model = try parse(arena, source);
    try testing.expectEqualStrings("Accessible chart", model.acc_title.?);
    try testing.expectEqualStrings("first line\n    indented line", model.acc_descr.?);
    try testing.expectEqualStrings("Low", model.x_low.?);
    const sc = try layout(arena, model, .{});
    try testing.expectEqualStrings("Accessible chart", sc.title.?);
    try testing.expectEqualStrings("first line\n    indented line", sc.desc.?);
}

test "parse errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try testing.expectError(error.InvalidSyntax, parse(arena, "quadrant-1 do\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "quadrantChart\nnot a point\n"));
    try testing.expectError(error.InvalidPoint, parse(arena, "quadrantChart\nA: [0.5 0.5]\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "quadrantChart\nA: [0.5, 0.5\n"));
    try testing.expectError(error.InvalidPoint, parse(arena, "quadrantChart\nA: [1.2, 0.4]\n"));
    try testing.expectError(error.InvalidPoint, parse(arena, "quadrantChart\nA: [-0.1, 0.4]\n"));
    try testing.expectError(error.InvalidPoint, parse(arena, "quadrantChart\nA: [abc, 0.4]\n"));
    try testing.expectError(
        error.InvalidStyle,
        parse(arena, "quadrantChart\nA: [0.5, 0.4] test_name: value\n"),
    );
    try testing.expectError(
        error.InvalidStyle,
        parse(arena, "quadrantChart\nA: [0.5, 0.4] radius: f\n"),
    );
    try testing.expectError(
        error.InvalidStyle,
        parse(arena, "quadrantChart\nA: [0.5, 0.4] color: ffaa\n"),
    );
    try testing.expectError(
        error.InvalidStyle,
        parse(arena, "quadrantChart\nA: [0.5, 0.4] color: #f677779\n"),
    );
    try testing.expectError(
        error.InvalidStyle,
        parse(arena, "quadrantChart\nA: [0.5, 0.4] stroke-width: 30\n"),
    );
    try testing.expectError(
        error.InvalidStyle,
        parse(arena, "quadrantChart\nclassDef a bogus: 1\n"),
    );
    try testing.expectError(error.InvalidSyntax, parse(arena, "quadrantChart\nclassDef\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "quadrantChart\nx-axis --> High\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "quadrantChart\nquadrant-1\n"));
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "quadrantChart\naccDescr {\n  open\n"),
    );
}

test "renders all 3 docs examples" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs_json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/quadrant-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const items = parsed.array.items;
    try testing.expectEqual(@as(usize, 3), items.len);
    for (items) |item| {
        const source = stripFrontmatter(item.string);
        const svg = try expectRenderOk(arena, source, .{});
        try testing.expect(svg.len > 0);
    }
}

test "rendered labels follow the docs examples" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const svg = try expectRenderOk(arena, docs_quadrant_1, .{});
    const needles = [_][]const u8{
        "Reach and engagement of campaigns",
        "Low Reach",
        "High Reach",
        "Low Engagement",
        "High Engagement",
        "We should expand",
        "Need to promote",
        "Re-evaluate",
        "May be improved",
        "Campaign A",
        "Campaign B",
        "Campaign C",
        "Campaign D",
        "Campaign E",
        "Campaign F",
    };
    for (needles) |needle| {
        try testing.expect(mem.find(u8, svg, needle) != null);
    }
    try testing.expect(mem.find(u8, svg, "<rect ") != null);
    try testing.expect(mem.find(u8, svg, "<ellipse ") != null);
    try testing.expect(mem.find(u8, svg, "<path ") != null);
    try testing.expect(mem.find(u8, svg, "#ececff") != null);
}

test "rendered point styles apply inline colors and classes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const svg = try expectRenderOk(arena, docs_quadrant_3, .{});
    try testing.expect(mem.find(u8, svg, "#ff3300") != null);
    try testing.expect(mem.find(u8, svg, "#908342") != null);
    try testing.expect(mem.find(u8, svg, "#00ff0f") != null);
    try testing.expect(mem.find(u8, svg, "#ff33f0") != null);
    try testing.expect(mem.find(u8, svg, "#0000ff") != null);
    try testing.expect(mem.find(u8, svg, "#109060") == null);
}

test "point labels at the same spot are placed apart" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sc = try renderScene(
        arena,
        "quadrantChart\n  Alpha: [0.5, 0.5]\n  Beta: [0.5, 0.5]\n",
        .{},
    );
    try expectSceneInside(sc);
    var alpha: ?scene.Point = null;
    var beta: ?scene.Point = null;
    for (sc.items) |item| {
        switch (item) {
            .text => |t| {
                if (mem.eql(u8, t.text, "Alpha")) alpha = t.pos;
                if (mem.eql(u8, t.text, "Beta")) beta = t.pos;
            },
            else => {},
        }
    }
    try testing.expect(alpha != null and beta != null);
    try testing.expect(alpha.?.x != beta.?.x or alpha.?.y != beta.?.y);
}

test "empty chart and axis-only chart render" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const empty = try expectRenderOk(arena, "quadrantChart\n", .{});
    try testing.expect(mem.find(u8, empty, "<rect ") != null);
    const axis_only = try expectRenderOk(
        arena,
        "quadrantChart\nx-axis Low --> High\ny-axis Bottom --> Top\n",
        .{},
    );
    try testing.expect(mem.find(u8, axis_only, "Low") != null);
    try testing.expect(mem.find(u8, axis_only, "Top") != null);
    const single = try expectRenderOk(
        arena,
        "quadrantChart\nquadrant-1 Only\nOnly: [0.5, 0.5]\n",
        .{},
    );
    try testing.expect(mem.find(u8, single, "Only") != null);
}

test "generated 100-point chart renders deterministically inside its viewbox" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(
        arena,
        "quadrantChart\n" ++
            "  title Hundred Points\n" ++
            "  x-axis Low --> High\n" ++
            "  y-axis Bottom --> Top\n" ++
            "  quadrant-1 Expand\n" ++
            "  quadrant-2 Promote\n" ++
            "  quadrant-3 Re-evaluate\n" ++
            "  quadrant-4 Improve\n",
    );
    for (0..100) |index| {
        try source.print(
            arena,
            "  Point {d}: [0.{d}, 0.{d}]\n",
            .{ index, index % 10, (index / 10) % 10 },
        );
    }
    const svg = try expectRenderOk(arena, source.items, .{});
    try testing.expect(mem.find(u8, svg, ">Point 0</text>") != null);
    try testing.expect(mem.find(u8, svg, ">Point 99</text>") != null);
}

const test_fallback_scale: f32 = 1.18;

/// Re-measures text at DejaVu Sans's wider advance ratio with headroom above
/// the widest measured run, to check the layout's fallback allowance.
fn wideMeasure(_: ?*anyopaque, label: []const u8, size: f32, style: TextStyle) f32 {
    const base: Options = .{};
    return base.measurer.width(label, size, style) * test_fallback_scale;
}

fn sceneTextBox(t: scene.Text, wide: Options) scene.Rect {
    const w = wide.measurer.width(t.text, t.size, .{ .bold = t.weight == .bold });
    const x = switch (t.anchor) {
        .start => t.pos.x,
        .middle => t.pos.x - w / 2,
        .end => t.pos.x - w,
    };
    return .{ .x = x, .y = t.pos.y - t.size / 2, .w = w, .h = t.size };
}

fn findTextBox(sc: *const scene.Scene, label: []const u8, wide: Options) ?scene.Rect {
    for (sc.items) |item| {
        switch (item) {
            .text => |t| if (mem.eql(u8, t.text, label)) return sceneTextBox(t, wide),
            else => {},
        }
    }
    return null;
}

test "fallback font text extents stay inside the view box with margin" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = [_][]const u8{
        docs_quadrant_1,
        stripFrontmatter(docs_quadrant_2),
        docs_quadrant_3,
    };
    const wide: Options = .{ .measurer = .{ .measureFn = wideMeasure } };
    for (docs) |source| {
        const sc = try renderScene(arena, source, .{});
        const box = sc.view_box;
        var texts: usize = 0;
        for (sc.items) |item| {
            switch (item) {
                .text => |t| {
                    const rect = sceneTextBox(t, wide);
                    try testing.expect(rect.x >= box.x + 4);
                    try testing.expect(rect.y >= box.y + 4);
                    try testing.expect(rect.x + rect.w <= box.x + box.w - 4);
                    try testing.expect(rect.y + rect.h <= box.y + box.h - 4);
                    texts += 1;
                },
                else => {},
            }
        }
        try testing.expect(texts > 0);
    }
}

test "point labels avoid quadrant labels and each other with wider fallback" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sources = [_][]const u8{ docs_quadrant_1, docs_quadrant_3 };
    const wide: Options = .{ .measurer = .{ .measureFn = wideMeasure } };
    for (sources) |source| {
        const model = try parse(arena, source);
        const sc = try renderScene(arena, source, .{});
        var quadrant_boxes: [4]scene.Rect = undefined;
        var quadrant_len: usize = 0;
        for (model.quadrants) |maybe_label| {
            const label = maybe_label orelse continue;
            quadrant_boxes[quadrant_len] = findTextBox(&sc, label, wide) orelse
                return error.TestUnexpectedResult;
            quadrant_len += 1;
        }
        try testing.expect(model.points.len <= 8);
        var point_boxes: [8]scene.Rect = undefined;
        for (model.points, 0..) |point, index| {
            point_boxes[index] = findTextBox(&sc, point.label, wide) orelse
                return error.TestUnexpectedResult;
        }
        for (point_boxes[0..model.points.len], 0..) |box, i| {
            for (quadrant_boxes[0..quadrant_len]) |quadrant| {
                try testing.expectEqual(@as(f32, 0), overlapArea(box, quadrant));
            }
            for (point_boxes[i + 1 .. model.points.len]) |other| {
                try testing.expectEqual(@as(f32, 0), overlapArea(box, other));
            }
        }
        const campaign_a = findTextBox(&sc, "Campaign A", wide).?;
        const may_be = findTextBox(&sc, "May be improved", wide).?;
        try testing.expectEqual(@as(f32, 0), overlapArea(campaign_a, may_be));
    }
}
