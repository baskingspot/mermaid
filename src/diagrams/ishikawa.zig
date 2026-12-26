//! Ishikawa (fishbone) diagram: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0` (`ishikawa.jison`): an `ishikawa` or
//! `ishikawa-beta` header line (case-insensitive), then text lines whose
//! indentation nests causes under the effect. The first text line is the
//! effect (the fish head). The next line's indentation is the base level for
//! causes: lines at that indentation are categories (root children), and
//! deeper lines are causes and sub-causes. Blank lines and `%%` comment lines
//! are ignored. Frontmatter config is stripped by `preprocess.zig` and is not
//! read here; the grammar has no title or accessibility statements.
//!
//! The model is arena-owned: `parse` allocates the flat preorder node array in
//! `arena`, and node text slices borrow `text`. Keep `text` and `arena` alive
//! while the model or a scene built from it is used. `layout` allocates the
//! scene's item, path, and per-node geometry arrays in `arena`.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");
const TextStyle = @import("../text.zig").Style;
const TextMeasurer = @import("../text.zig").TextMeasurer;
const Theme = @import("../theme.zig").Theme;

/// One line of the diagram. `depth` is the tree depth below the effect:
/// 0 for the effect, 1 for a category, 2 and up for causes and sub-causes.
pub const Node = struct {
    text: []const u8,
    depth: u32,
};

pub const Model = struct {
    /// Preorder: `nodes[0]` is the effect. A node's subtree ends at the next
    /// node whose depth is not greater than its own.
    nodes: []const Node = &.{},
};

/// Slant of category and sub-cause bones: horizontal shift per unit of rise.
const slant: f32 = 0.5;
/// Horizontal spacing between slanted twigs along a horizontal bone.
const twig_step: f32 = 18.0;
/// Minimum length of a horizontal cause bone.
const stub: f32 = 18.0;
/// Gap between a bone end and its label.
const text_gap: f32 = 5.0;
/// Row pitch as a multiple of the cause font size.
const row_fraction: f32 = 1.5;
/// Padding inside the effect box.
const head_pad_x: f32 = 12.0;
const head_pad_y: f32 = 8.0;
/// Padding inside a category box.
const box_pad_x: f32 = 10.0;
const box_pad_y: f32 = 5.0;
/// Horizontal gap between the effect box and the first category anchor.
const head_gap: f32 = 40.0;
/// Gap between same-side clusters of adjacent pairs.
const pair_gap: f32 = 24.0;
const min_pair_shift: f32 = 24.0;
/// How far the spine extends past the last category anchor.
const tail_margin: f32 = 28.0;
/// Vertical clearance between the last cause row and its category box.
const label_gap: f32 = 8.0;
const arrow_len: f32 = 9.0;
const arrow_half: f32 = 4.0;
const spine_width: f32 = 2.0;
const bone_width: f32 = 1.4;
/// Arial tables under-measure the wider fallback fonts viewers pick for the
/// theme font stack; DejaVu Sans runs up to 16% wider. Scale measured label
/// widths when extending extents so rendered labels keep their margin
/// instead of clipping at the left edge.
const fallback_width_scale: f32 = 1.2;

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

const Frame = struct {
    level: i64,
    depth: u32,
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var lines: LineIterator = .{ .rest = text };
    var nodes: std.ArrayList(Node) = .empty;
    var frames: std.ArrayList(Frame) = .empty;
    var base_indent: ?i64 = null;
    var header_seen = false;

    while (lines.next()) |raw_line| {
        const trimmed = mem.trim(u8, raw_line, " \t");
        if (trimmed.len == 0) continue;
        if (mem.startsWith(u8, trimmed, "%%")) continue;
        if (!header_seen) {
            const rest = try headerRest(trimmed);
            header_seen = true;
            if (rest.len > 0) {
                try addStatement(arena, &nodes, &frames, &base_indent, 0, rest);
            }
            continue;
        }
        const indent = leadingIndent(raw_line);
        const body = mem.trim(u8, raw_line, " \t");
        try addStatement(arena, &nodes, &frames, &base_indent, indent, body);
    }
    if (!header_seen) return error.InvalidSyntax;
    if (nodes.items.len == 0) return error.MissingEffect;
    return .{ .nodes = try nodes.toOwnedSlice(arena) };
}

/// Returns the text after the `ishikawa` keyword (empty when the line is just
/// the header), or an error when the line is not a valid header.
fn headerRest(line: []const u8) ![]const u8 {
    const keywords = [_][]const u8{ "ishikawa-beta", "ishikawa" };
    for (keywords) |keyword| {
        if (line.len < keyword.len) continue;
        if (!std.ascii.eqlIgnoreCase(line[0..keyword.len], keyword)) continue;
        const rest = line[keyword.len..];
        if (rest.len == 0) return rest;
        if (rest[0] != ' ' and rest[0] != '\t') return error.InvalidSyntax;
        const body = mem.trim(u8, rest, " \t");
        if (mem.startsWith(u8, body, "%%")) return "";
        return body;
    }
    return error.InvalidSyntax;
}

fn leadingIndent(line: []const u8) i64 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    return @intCast(i);
}

fn addStatement(
    arena: Allocator,
    nodes: *std.ArrayList(Node),
    frames: *std.ArrayList(Frame),
    base_indent: *?i64,
    indent: i64,
    text: []const u8,
) !void {
    if (nodes.items.len == 0) {
        try nodes.append(arena, .{ .text = text, .depth = 0 });
        try frames.append(arena, .{ .level = 0, .depth = 0 });
        return;
    }
    const base = base_indent.* orelse blk: {
        base_indent.* = indent;
        break :blk indent;
    };
    const level = @max(indent - base + 1, 1);
    while (frames.items.len > 1 and frames.items[frames.items.len - 1].level >= level) {
        _ = frames.pop();
    }
    const parent = frames.items[frames.items.len - 1];
    const depth = parent.depth + 1;
    try nodes.append(arena, .{ .text = text, .depth = depth });
    try frames.append(arena, .{ .level = level, .depth = depth });
}

const DescGeom = struct {
    row_h: f32,
    parent_h: f32,
    u_start: f32,
    u_end: f32,
    label_right_u: f32,
    width: f32,
    slanted: bool,
};

const CatInfo = struct {
    node_index: u32,
    subtree_len: u32,
    box_w: f32,
    box_h: f32,
    cat_center: f32,
    rel_left: f32,
    rel_right: f32,
    anchor_x: f32,
    sign: f32,
};

const Metrics = struct {
    font_size: f32,
    small: f32,
    head_w: f32,
    head_h: f32,
    row_step: f32,
    first_row: f32,
};

const Tables = struct {
    rd: []u32,
    parent: []i32,
    child_count: []u32,
    child_ord: []u32,
    row: []u32,
    by_row: []u32,
    max_rd: u32,
};

const Bounds = struct {
    min_x: f32,
    max_x: f32,
    min_y: f32,
    max_y: f32,
};

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    const nodes = model.nodes;
    try validateModel(nodes);
    if (!math.isFinite(th.font_size) or th.font_size <= 0) return error.InvalidModel;

    const metrics = try computeMetrics(opts.measurer, th.font_size, nodes[0].text);
    var cat_count: usize = 0;
    for (nodes[1..]) |node| {
        if (node.depth == 1) cat_count += 1;
    }
    const cats = try arena.alloc(CatInfo, cat_count);
    const geom = try arena.alloc(DescGeom, nodes.len);
    try solveAll(arena, nodes, cats, geom, metrics, opts.measurer);
    const last_anchor = assignAnchors(cats);
    const bounds = try measureBounds(cats, metrics, last_anchor);
    const pad = @max(th.diagram_padding, 0.0);
    const width = bounds.max_x - bounds.min_x + 2 * pad;
    const height = bounds.max_y - bounds.min_y + 2 * pad;
    if (!math.isFinite(width) or !math.isFinite(height)) return error.InvalidGeometry;
    if (width <= 0 or height <= 0) return error.InvalidGeometry;
    const ox = pad - bounds.min_x;
    const oy = pad - bounds.min_y;
    const tail_x = if (cat_count > 0) last_anchor - tail_margin else -head_gap;

    const items = try arena.alloc(scene.Item, 3 + 2 * cat_count + nodes.len);
    const ops = try arena.alloc(scene.PathOp, 2 * nodes.len + 4);
    var item_index = emitPaths(items, ops, cats, geom, tail_x, ox, oy, th);
    item_index = emitBoxes(items, item_index, cats, metrics, ox, oy, th);
    item_index = emitTexts(items, item_index, cats, geom, nodes, metrics, ox, oy, th);
    std.debug.assert(item_index == items.len);

    return .{
        .view_box = .{ .x = 0, .y = 0, .w = width, .h = height },
        .items = items,
        .background = th.background,
        .font_family = th.font_family,
    };
}

fn validateModel(nodes: []const Node) !void {
    if (nodes.len == 0) return error.MissingEffect;
    if (nodes[0].depth != 0) return error.InvalidModel;
    var prev: u32 = 0;
    for (nodes[1..]) |node| {
        if (node.depth == 0) return error.InvalidModel;
        if (node.depth > prev + 1) return error.InvalidModel;
        prev = node.depth;
    }
}

fn layoutWidth(meas: TextMeasurer, label: []const u8, size: f32, style: TextStyle) f32 {
    return meas.width(label, size, style) * fallback_width_scale;
}

fn computeMetrics(meas: TextMeasurer, font_size: f32, effect: []const u8) !Metrics {
    const effect_w = layoutWidth(meas, effect, font_size, .{ .bold = true });
    if (!math.isFinite(effect_w) or effect_w < 0) return error.InvalidGeometry;
    const small = @max(@round(font_size * 0.875), 1.0);
    const head_w = effect_w + 2 * head_pad_x;
    const head_h = font_size + 2 * head_pad_y;
    const row_step = small * row_fraction;
    const first_row = @max(head_h / 2 + 12.0, small + 12.0);
    return .{
        .font_size = font_size,
        .small = small,
        .head_w = head_w,
        .head_h = head_h,
        .row_step = row_step,
        .first_row = first_row,
    };
}

fn solveAll(
    arena: Allocator,
    nodes: []const Node,
    cats: []CatInfo,
    geom: []DescGeom,
    metrics: Metrics,
    meas: TextMeasurer,
) !void {
    var cat_i: usize = 0;
    var i: usize = 1;
    while (i < nodes.len) {
        std.debug.assert(nodes[i].depth == 1);
        var end = i + 1;
        while (end < nodes.len and nodes[end].depth > 1) end += 1;
        const sign: f32 = if (cat_i % 2 == 0) -1.0 else 1.0;
        cats[cat_i] = try solveCategory(
            arena,
            nodes,
            geom,
            metrics,
            meas,
            i + 1,
            end,
            @intCast(i),
            sign,
        );
        cat_i += 1;
        i = end;
    }
    std.debug.assert(cat_i == cats.len);
}

fn solveCategory(
    arena: Allocator,
    nodes: []const Node,
    geom: []DescGeom,
    metrics: Metrics,
    meas: TextMeasurer,
    start: usize,
    end: usize,
    node_index: u32,
    sign: f32,
) !CatInfo {
    const count = end - start;
    const bold_w = layoutWidth(
        meas,
        nodes[node_index].text,
        metrics.font_size,
        .{ .bold = true },
    );
    if (!math.isFinite(bold_w) or bold_w < 0) return error.InvalidGeometry;
    var rel_left: f32 = 0;
    var rel_right: f32 = 0;
    if (count > 0) {
        const tables = try buildTables(arena, nodes, start, end);
        for (0..count) |r| {
            const local: usize = tables.by_row[r];
            const gi = start + local;
            const width = layoutWidth(meas, nodes[gi].text, metrics.small, .{});
            if (!math.isFinite(width) or width < 0) return error.InvalidGeometry;
            const g = placeDesc(&tables, geom, start, local, @intCast(r), metrics, width);
            geom[gi] = g;
            extendExtents(&rel_left, &rel_right, g);
        }
    }
    const box_w = bold_w + 2 * box_pad_x;
    const box_h = metrics.font_size + 2 * box_pad_y;
    const last_h = if (count == 0)
        metrics.first_row
    else
        metrics.first_row + @as(f32, @floatFromInt(count - 1)) * metrics.row_step;
    const cat_edge = if (count == 0)
        metrics.first_row
    else
        last_h + metrics.small / 2 + label_gap;
    const cat_center = cat_edge + box_h / 2;
    const box_cx = -cat_center * slant;
    rel_left = @min(rel_left, box_cx - box_w / 2);
    rel_right = @max(rel_right, box_cx + box_w / 2);
    return .{
        .node_index = node_index,
        .subtree_len = @intCast(count),
        .box_w = box_w,
        .box_h = box_h,
        .cat_center = cat_center,
        .rel_left = rel_left,
        .rel_right = rel_right,
        .anchor_x = 0,
        .sign = sign,
    };
}

fn buildTables(
    arena: Allocator,
    nodes: []const Node,
    start: usize,
    end: usize,
) !Tables {
    const count = end - start;
    const rd = try arena.alloc(u32, count);
    const parent = try arena.alloc(i32, count);
    const child_count = try arena.alloc(u32, count);
    const child_ord = try arena.alloc(u32, count);
    const row = try arena.alloc(u32, count);
    const by_row = try arena.alloc(u32, count);
    const last_at_rd = try arena.alloc(i32, count + 1);
    @memset(child_count, 0);
    @memset(child_ord, 0);
    @memset(last_at_rd, -1);
    var max_rd: u32 = 0;
    for (start..end) |gi| {
        const local = gi - start;
        const depth = nodes[gi].depth - 1;
        if (depth == 0 or depth > count) return error.InvalidModel;
        rd[local] = depth;
        if (depth == 1) {
            parent[local] = -1;
        } else {
            const p = last_at_rd[depth - 2];
            if (p < 0) return error.InvalidModel;
            parent[local] = p;
            const pu: usize = @intCast(p);
            child_ord[local] = child_count[pu];
            child_count[pu] += 1;
        }
        last_at_rd[depth - 1] = @intCast(local);
        max_rd = @max(max_rd, depth);
    }
    try assignRows(arena, rd, row, by_row, max_rd);
    return .{
        .rd = rd,
        .parent = parent,
        .child_count = child_count,
        .child_ord = child_ord,
        .row = row,
        .by_row = by_row,
        .max_rd = max_rd,
    };
}

fn assignRows(
    arena: Allocator,
    rd: []const u32,
    row: []u32,
    by_row: []u32,
    max_rd: u32,
) !void {
    const counts = try arena.alloc(u32, max_rd + 1);
    @memset(counts, 0);
    for (rd) |depth| counts[depth] += 1;
    const base = try arena.alloc(u32, max_rd + 1);
    base[0] = 0;
    var acc: u32 = 0;
    var depth: usize = 1;
    while (depth <= max_rd) : (depth += 1) {
        base[depth] = acc;
        acc += counts[depth];
    }
    const cursor = try arena.alloc(u32, max_rd + 1);
    @memcpy(cursor, base);
    for (rd, 0..) |d, local| {
        const r = cursor[d];
        cursor[d] += 1;
        row[local] = r;
        by_row[r] = @intCast(local);
    }
}

fn placeDesc(
    tables: *const Tables,
    geom: []const DescGeom,
    start: usize,
    local: usize,
    row_index: u32,
    metrics: Metrics,
    width: f32,
) DescGeom {
    const h = metrics.first_row + @as(f32, @floatFromInt(row_index)) * metrics.row_step;
    const depth = tables.rd[local];
    if (depth == 1) {
        const span = @as(f32, @floatFromInt(tables.child_count[local] + 1)) * twig_step;
        const u_end = -@max(stub, span);
        return .{
            .row_h = h,
            .parent_h = h,
            .u_start = 0,
            .u_end = u_end,
            .label_right_u = u_end - text_gap,
            .width = width,
            .slanted = false,
        };
    }
    const parent_local: usize = @intCast(tables.parent[local]);
    const parent_geom = geom[start + parent_local];
    if (depth % 2 == 0) {
        const slot = @as(f32, @floatFromInt(tables.child_ord[local] + 1));
        const u = parent_geom.u_start - slot * twig_step;
        return .{
            .row_h = h,
            .parent_h = parent_geom.row_h,
            .u_start = u,
            .u_end = u,
            .label_right_u = u - text_gap,
            .width = width,
            .slanted = true,
        };
    }
    const span = @as(f32, @floatFromInt(tables.child_count[local] + 1)) * twig_step;
    const u_start = parent_geom.u_start;
    const u_end = u_start - @max(stub, span);
    return .{
        .row_h = h,
        .parent_h = h,
        .u_start = u_start,
        .u_end = u_end,
        .label_right_u = u_end - text_gap,
        .width = width,
        .slanted = false,
    };
}

fn extendExtents(rel_left: *f32, rel_right: *f32, g: DescGeom) void {
    const label_right_x = g.label_right_u - g.row_h * slant;
    rel_left.* = @min(rel_left.*, label_right_x - g.width);
    rel_right.* = @max(rel_right.*, label_right_x);
    if (g.slanted) {
        rel_left.* = @min(rel_left.*, g.u_start - g.row_h * slant);
        rel_right.* = @max(rel_right.*, g.u_start - g.parent_h * slant);
    } else {
        rel_left.* = @min(rel_left.*, g.u_end - g.row_h * slant);
        rel_right.* = @max(rel_right.*, g.u_start - g.row_h * slant);
    }
}

fn assignAnchors(cats: []CatInfo) f32 {
    const pair_count = (cats.len + 1) / 2;
    var prev_anchor: f32 = -head_gap;
    var pair: usize = 0;
    while (pair < pair_count) : (pair += 1) {
        var anchor: f32 = -head_gap;
        if (pair > 0) {
            var shift: f32 = min_pair_shift;
            for (0..2) |side| {
                const next_i = 2 * pair + side;
                if (next_i >= cats.len) continue;
                const prev_i = next_i - 2;
                const need = cats[next_i].rel_right - cats[prev_i].rel_left + pair_gap;
                shift = @max(shift, need);
            }
            anchor = prev_anchor - shift;
        }
        for (0..2) |side| {
            const ci = 2 * pair + side;
            if (ci < cats.len) cats[ci].anchor_x = anchor;
        }
        prev_anchor = anchor;
    }
    return prev_anchor;
}

fn measureBounds(cats: []const CatInfo, metrics: Metrics, last_anchor: f32) !Bounds {
    var min_x: f32 = 0;
    var max_x: f32 = metrics.head_w;
    var min_y: f32 = -metrics.head_h / 2;
    var max_y: f32 = metrics.head_h / 2;
    for (cats) |cat| {
        min_x = @min(min_x, cat.anchor_x + cat.rel_left);
        max_x = @max(max_x, cat.anchor_x + cat.rel_right);
        const outer = cat.cat_center + cat.box_h / 2;
        if (cat.sign < 0) {
            min_y = @min(min_y, -outer);
        } else {
            max_y = @max(max_y, outer);
        }
    }
    const tail_x = if (cats.len > 0) last_anchor - tail_margin else -head_gap;
    min_x = @min(min_x, tail_x);
    if (!math.isFinite(min_x) or !math.isFinite(max_x)) return error.InvalidGeometry;
    if (!math.isFinite(min_y) or !math.isFinite(max_y)) return error.InvalidGeometry;
    return .{ .min_x = min_x, .max_x = max_x, .min_y = min_y, .max_y = max_y };
}

fn emitPaths(
    items: []scene.Item,
    ops: []scene.PathOp,
    cats: []const CatInfo,
    geom: []const DescGeom,
    tail_x: f32,
    ox: f32,
    oy: f32,
    th: Theme,
) usize {
    const spine_ops = ops[0..2];
    spine_ops[0] = .{ .move_to = .{ .x = tail_x + ox, .y = oy } };
    spine_ops[1] = .{ .line_to = .{ .x = -arrow_len + ox, .y = oy } };
    items[0] = .{ .path = .{
        .ops = spine_ops,
        .paint = .{ .stroke = th.line_color, .stroke_width = spine_width, .line_cap = .round },
    } };
    const arrow_ops = ops[2..6];
    arrow_ops[0] = .{ .move_to = .{ .x = ox, .y = oy } };
    arrow_ops[1] = .{ .line_to = .{ .x = -arrow_len + ox, .y = -arrow_half + oy } };
    arrow_ops[2] = .{ .line_to = .{ .x = -arrow_len + ox, .y = arrow_half + oy } };
    arrow_ops[3] = .close;
    items[1] = .{ .path = .{ .ops = arrow_ops, .paint = .{ .fill = th.line_color } } };

    const bone_paint: scene.Paint = .{
        .stroke = th.line_color,
        .stroke_width = bone_width,
        .line_cap = .round,
        .line_join = .round,
    };
    var item_index: usize = 2;
    var op_index: usize = 6;
    for (cats) |cat| {
        const op_len = 2 + 2 * @as(usize, cat.subtree_len);
        const bone_ops = ops[op_index..][0..op_len];
        writeCategoryOps(bone_ops, cat, geom, @as(usize, cat.node_index) + 1, ox, oy);
        items[item_index] = .{ .path = .{ .ops = bone_ops, .paint = bone_paint } };
        item_index += 1;
        op_index += op_len;
    }
    std.debug.assert(op_index == ops.len);
    return item_index;
}

fn writeCategoryOps(
    out: []scene.PathOp,
    cat: CatInfo,
    geom: []const DescGeom,
    start: usize,
    ox: f32,
    oy: f32,
) void {
    const ax = cat.anchor_x;
    const sign = cat.sign;
    var n: usize = 0;
    out[n] = .{ .move_to = .{ .x = ax + ox, .y = oy } };
    n += 1;
    out[n] = .{ .line_to = .{
        .x = ax - cat.cat_center * slant + ox,
        .y = sign * cat.cat_center + oy,
    } };
    n += 1;
    for (0..@as(usize, cat.subtree_len)) |local| {
        const g = geom[start + local];
        if (g.slanted) {
            out[n] = .{ .move_to = .{
                .x = ax + g.u_start - g.parent_h * slant + ox,
                .y = sign * g.parent_h + oy,
            } };
            n += 1;
            out[n] = .{ .line_to = .{
                .x = ax + g.u_start - g.row_h * slant + ox,
                .y = sign * g.row_h + oy,
            } };
            n += 1;
        } else {
            out[n] = .{ .move_to = .{
                .x = ax + g.u_start - g.row_h * slant + ox,
                .y = sign * g.row_h + oy,
            } };
            n += 1;
            out[n] = .{ .line_to = .{
                .x = ax + g.u_end - g.row_h * slant + ox,
                .y = sign * g.row_h + oy,
            } };
            n += 1;
        }
    }
    std.debug.assert(n == out.len);
}

fn emitBoxes(
    items: []scene.Item,
    start: usize,
    cats: []const CatInfo,
    metrics: Metrics,
    ox: f32,
    oy: f32,
    th: Theme,
) usize {
    var item_index = start;
    items[item_index] = .{ .rect = .{
        .rect = .{
            .x = ox,
            .y = -metrics.head_h / 2 + oy,
            .w = metrics.head_w,
            .h = metrics.head_h,
        },
        .radius = th.radius,
        .paint = .{
            .fill = th.primary_color,
            .stroke = th.primary_border,
            .stroke_width = th.stroke_width,
        },
    } };
    item_index += 1;
    for (cats) |cat| {
        const cx = cat.anchor_x - cat.cat_center * slant + ox;
        const cy = cat.sign * cat.cat_center + oy;
        items[item_index] = .{ .rect = .{
            .rect = .{
                .x = cx - cat.box_w / 2,
                .y = cy - cat.box_h / 2,
                .w = cat.box_w,
                .h = cat.box_h,
            },
            .radius = th.radius,
            .paint = .{
                .fill = th.secondary_color,
                .stroke = th.secondary_border,
                .stroke_width = th.stroke_width,
            },
        } };
        item_index += 1;
    }
    return item_index;
}

fn emitTexts(
    items: []scene.Item,
    start: usize,
    cats: []const CatInfo,
    geom: []const DescGeom,
    nodes: []const Node,
    metrics: Metrics,
    ox: f32,
    oy: f32,
    th: Theme,
) usize {
    var item_index = start;
    items[item_index] = .{ .text = .{
        .pos = .{ .x = metrics.head_w / 2 + ox, .y = oy },
        .text = nodes[0].text,
        .size = metrics.font_size,
        .weight = .bold,
        .color = th.primary_text,
    } };
    item_index += 1;
    for (cats) |cat| {
        items[item_index] = .{ .text = .{
            .pos = .{
                .x = cat.anchor_x - cat.cat_center * slant + ox,
                .y = cat.sign * cat.cat_center + oy,
            },
            .text = nodes[cat.node_index].text,
            .size = metrics.font_size,
            .weight = .bold,
            .color = th.primary_text,
        } };
        item_index += 1;
        const subtree_start = @as(usize, cat.node_index) + 1;
        for (0..@as(usize, cat.subtree_len)) |local| {
            const gi = subtree_start + local;
            const g = geom[gi];
            items[item_index] = .{ .text = .{
                .pos = .{
                    .x = cat.anchor_x + g.label_right_u - g.row_h * slant + ox,
                    .y = cat.sign * g.row_h + oy,
                },
                .text = nodes[gi].text,
                .size = metrics.small,
                .anchor = .end,
                .color = th.text_color,
            } };
            item_index += 1;
        }
    }
    return item_index;
}

const docs_ishikawa =
    "ishikawa-beta\n" ++
    "    Blurry Photo\n" ++
    "    Process\n" ++
    "        Out of focus\n" ++
    "        Shutter speed too slow\n" ++
    "        Protective film not removed\n" ++
    "        Beautification filter applied\n" ++
    "    User\n" ++
    "        Shaky hands\n" ++
    "    Equipment\n" ++
    "        LENS\n" ++
    "            Inappropriate lens\n" ++
    "            Damaged lens\n" ++
    "            Dirty lens\n" ++
    "        SENSOR\n" ++
    "            Damaged sensor\n" ++
    "            Dirty sensor\n" ++
    "    Environment\n" ++
    "        Subject moved too quickly\n" ++
    "        Too dark\n";

fn renderToString(
    arena: Allocator,
    source: []const u8,
    opts: Options,
    buffer: []u8,
) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var writer: std.Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    return writer.buffered();
}

fn expectValidScene(sc: *const scene.Scene) !void {
    const box = sc.view_box;
    try std.testing.expect(box.isFinite());
    try std.testing.expect(box.w > 0);
    try std.testing.expect(box.h > 0);
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| try expectRectInside(r.rect, box),
            .ellipse => |e| try expectRectInside(e.rect, box),
            .path => |p| {
                for (p.ops) |op| switch (op) {
                    .move_to => |point| try expectPointInside(point, box),
                    .line_to => |point| try expectPointInside(point, box),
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

fn expectPointInside(point: scene.Point, box: scene.Rect) !void {
    try std.testing.expect(point.isFinite());
    try std.testing.expect(point.x >= box.x);
    try std.testing.expect(point.x <= box.x + box.w);
    try std.testing.expect(point.y >= box.y);
    try std.testing.expect(point.y <= box.y + box.h);
}

fn expectRectInside(rect: scene.Rect, box: scene.Rect) !void {
    try std.testing.expect(rect.isFinite());
    try std.testing.expect(rect.x >= box.x);
    try std.testing.expect(rect.y >= box.y);
    try std.testing.expect(rect.x + rect.w <= box.x + box.w);
    try std.testing.expect(rect.y + rect.h <= box.y + box.h);
}

test "ishikawa: parse indented hierarchy" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "ishikawa-beta\n" ++
        "    Blurry Photo\n" ++
        "        Process\n" ++
        "            Out of focus\n" ++
        "        User\n" ++
        "            Shaky hands\n";
    const model = try parse(arena, source);
    try std.testing.expectEqual(@as(usize, 5), model.nodes.len);
    try std.testing.expectEqualStrings("Blurry Photo", model.nodes[0].text);
    try std.testing.expectEqual(@as(u32, 0), model.nodes[0].depth);
    try std.testing.expectEqualStrings("Process", model.nodes[1].text);
    try std.testing.expectEqual(@as(u32, 1), model.nodes[1].depth);
    try std.testing.expectEqualStrings("Out of focus", model.nodes[2].text);
    try std.testing.expectEqual(@as(u32, 2), model.nodes[2].depth);
    try std.testing.expectEqualStrings("User", model.nodes[3].text);
    try std.testing.expectEqual(@as(u32, 1), model.nodes[3].depth);
    try std.testing.expectEqualStrings("Shaky hands", model.nodes[4].text);
    try std.testing.expectEqual(@as(u32, 2), model.nodes[4].depth);
}

test "ishikawa: parse unindented root with nested causes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "ishikawa-beta\n" ++
        "Problem\n" ++
        "Cause A\n" ++
        "  Subcause A1\n" ++
        "Cause B\n";
    const model = try parse(arena, source);
    try std.testing.expectEqual(@as(usize, 4), model.nodes.len);
    const want = [_]struct { text: []const u8, depth: u32 }{
        .{ .text = "Problem", .depth = 0 },
        .{ .text = "Cause A", .depth = 1 },
        .{ .text = "Subcause A1", .depth = 2 },
        .{ .text = "Cause B", .depth = 1 },
    };
    for (want, model.nodes) |expected, actual| {
        try std.testing.expectEqualStrings(expected.text, actual.text);
        try std.testing.expectEqual(expected.depth, actual.depth);
    }
}

test "ishikawa: effect indented more than causes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "ishikawa-beta\n" ++
        "    Problem\n" ++
        "Cause A\n" ++
        "  Subcause A1\n" ++
        "Cause B\n";
    const model = try parse(arena, source);
    try std.testing.expectEqual(@as(usize, 4), model.nodes.len);
    try std.testing.expectEqualStrings("Problem", model.nodes[0].text);
    try std.testing.expectEqual(@as(u32, 0), model.nodes[0].depth);
    try std.testing.expectEqual(@as(u32, 1), model.nodes[1].depth);
    try std.testing.expectEqual(@as(u32, 2), model.nodes[2].depth);
    try std.testing.expectEqual(@as(u32, 1), model.nodes[3].depth);
}

test "ishikawa: parse docs example and comments" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try parse(arena, docs_ishikawa);
    try std.testing.expectEqual(@as(usize, 19), model.nodes.len);
    try std.testing.expectEqualStrings("Blurry Photo", model.nodes[0].text);
    var categories: usize = 0;
    var causes: usize = 0;
    for (model.nodes[1..]) |node| {
        if (node.depth == 1) categories += 1 else causes += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), categories);
    try std.testing.expectEqual(@as(usize, 14), causes);
    const commented =
        "%% leading\n" ++
        "ISHIKAWA\n" ++
        "  Effect\n" ++
        "\n" ++
        "  %% category follows\n" ++
        "    Cause\n";
    const other = try parse(arena, commented);
    try std.testing.expectEqual(@as(usize, 2), other.nodes.len);
    try std.testing.expectEqualStrings("Effect", other.nodes[0].text);
    try std.testing.expectEqual(@as(u32, 1), other.nodes[1].depth);
}

test "ishikawa: parse errors and edge cases" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "ishikawa-beta:\n  A\n"));
    try std.testing.expectError(error.MissingEffect, parse(arena, "ishikawa-beta\n"));
    try std.testing.expectError(error.MissingEffect, parse(arena, "ishikawa\n\n%% only\n"));
    const single = try parse(arena, "ishikawa-beta\n  Just an effect\n");
    try std.testing.expectEqual(@as(usize, 1), single.nodes.len);
    const header_only_text = try parse(arena, "ishikawa-beta Effect\n");
    try std.testing.expectEqual(@as(usize, 1), header_only_text.nodes.len);
    try std.testing.expectEqualStrings("Effect", header_only_text.nodes[0].text);
}

test "ishikawa: renders docs example with every label" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [65536]u8 = undefined;
    const svg = try renderToString(arena, docs_ishikawa, .{}, &buffer);
    try std.testing.expectStringStartsWith(svg, "<svg ");
    try std.testing.expect(mem.find(u8, svg, "NaN") == null);
    try std.testing.expect(mem.find(u8, svg, "inf") == null);
    const labels = [_][]const u8{
        "Blurry Photo",
        "Process",
        "Out of focus",
        "Shutter speed too slow",
        "Protective film not removed",
        "Beautification filter applied",
        "User",
        "Shaky hands",
        "Equipment",
        "LENS",
        "Inappropriate lens",
        "Damaged lens",
        "Dirty lens",
        "SENSOR",
        "Damaged sensor",
        "Dirty sensor",
        "Environment",
        "Subject moved too quickly",
        "Too dark",
    };
    for (labels) |label| {
        try std.testing.expect(mem.find(u8, svg, label) != null);
    }
    try std.testing.expect(mem.find(u8, svg, "#ececff") != null);
    try std.testing.expect(mem.find(u8, svg, "#9370db") != null);
    try std.testing.expect(mem.find(u8, svg, "#ffffde") != null);
    try std.testing.expect(mem.find(u8, svg, "<path ") != null);
    try std.testing.expect(mem.find(u8, svg, "<rect ") != null);
}

test "ishikawa: corpus docs example renders deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs_json = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "corpus/mermaid-12.1.0/docs/ishikawa-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const items = parsed.array.items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    const source = items[0].string;
    const sc = try renderScene(arena, source, .{});
    try expectValidScene(&sc);
    var first: [65536]u8 = undefined;
    var second: [65536]u8 = undefined;
    const a = try renderToString(arena, source, .{}, &first);
    const b = try renderToString(arena, source, .{}, &second);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(mem.find(u8, a, "Beautification filter applied") != null);
}

test "ishikawa: labels do not overlap and stay inside the view box" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sc = try renderScene(arena, docs_ishikawa, .{});
    const meas: TextMeasurer = .{};
    const boxes = try arena.alloc(LabelBox, countTexts(&sc));
    var n: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .text => |t| {
                const bold = t.weight == .bold;
                const w = meas.width(t.text, t.size, .{ .bold = bold });
                const half_h = t.size / 2;
                var x0: f32 = undefined;
                var x1: f32 = undefined;
                switch (t.anchor) {
                    .start => {
                        x0 = t.pos.x;
                        x1 = t.pos.x + w;
                    },
                    .middle => {
                        x0 = t.pos.x - w / 2;
                        x1 = t.pos.x + w / 2;
                    },
                    .end => {
                        x0 = t.pos.x - w;
                        x1 = t.pos.x;
                    },
                }
                boxes[n] = .{
                    .left = x0,
                    .right = x1,
                    .top = t.pos.y - half_h,
                    .bottom = t.pos.y + half_h,
                };
                n += 1;
                try std.testing.expect(x0 >= sc.view_box.x);
                try std.testing.expect(x1 <= sc.view_box.x + sc.view_box.w);
                try std.testing.expect(t.pos.y - half_h >= sc.view_box.y);
                try std.testing.expect(t.pos.y + half_h <= sc.view_box.y + sc.view_box.h);
            },
            else => {},
        }
    }
    try std.testing.expectEqual(boxes.len, n);
    for (boxes, 0..) |a, i| {
        for (boxes[i + 1 ..]) |b| {
            const apart = a.right <= b.left or b.right <= a.left or
                a.bottom <= b.top or b.bottom <= a.top;
            try std.testing.expect(apart);
        }
    }
}

const LabelBox = struct {
    left: f32,
    right: f32,
    top: f32,
    bottom: f32,
};

const test_fallback_scale: f32 = 1.18;

/// Re-measures text at DejaVu Sans's wider advance ratio with headroom above
/// the widest measured run, to check the layout's fallback allowance.
fn wideMeasure(_: ?*anyopaque, label: []const u8, size: f32, style: TextStyle) f32 {
    const base: TextMeasurer = .{};
    return base.width(label, size, style) * test_fallback_scale;
}

fn wideLabelBox(t: scene.Text, wide: TextMeasurer) LabelBox {
    const width = wide.width(t.text, t.size, .{ .bold = t.weight == .bold });
    const half_h = t.size / 2;
    const left = switch (t.anchor) {
        .start => t.pos.x,
        .middle => t.pos.x - width / 2,
        .end => t.pos.x - width,
    };
    return .{
        .left = left,
        .right = left + width,
        .top = t.pos.y - half_h,
        .bottom = t.pos.y + half_h,
    };
}

test "ishikawa: fallback font labels stay inside the view box with margin" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sc = try renderScene(arena, docs_ishikawa, .{});
    const box = sc.view_box;
    const wide: TextMeasurer = .{ .measureFn = wideMeasure };
    var texts: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .text => |t| {
                const label = wideLabelBox(t, wide);
                try std.testing.expect(label.left >= box.x + 4);
                try std.testing.expect(label.right <= box.x + box.w - 4);
                try std.testing.expect(label.top >= box.y + 4);
                try std.testing.expect(label.bottom <= box.y + box.h - 4);
                texts += 1;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 19), texts);
}

fn countTexts(sc: *const scene.Scene) usize {
    var n: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .text => n += 1,
            else => {},
        }
    }
    return n;
}

test "ishikawa: generated 10 categories and 50 causes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "ishikawa-beta\n  Late delivery\n");
    var category: usize = 0;
    while (category < 10) : (category += 1) {
        try source.print(arena, "  Category {d}\n", .{category});
        var cause: usize = 0;
        while (cause < 5) : (cause += 1) {
            try source.print(arena, "    Cause {d}.{d}\n", .{ category, cause });
        }
    }
    const model = try parse(arena, source.items);
    try std.testing.expectEqual(@as(usize, 61), model.nodes.len);
    const sc = try layout(arena, model, .{});
    try expectValidScene(&sc);
    var buffer: [131072]u8 = undefined;
    var first: [131072]u8 = undefined;
    const svg = try renderToString(arena, source.items, .{}, &buffer);
    const again = try renderToString(arena, source.items, .{}, &first);
    try std.testing.expectEqualStrings(svg, again);
    try std.testing.expect(mem.find(u8, svg, "Category 9") != null);
    try std.testing.expect(mem.find(u8, svg, "Cause 9.4") != null);
    try std.testing.expect(mem.find(u8, svg, "NaN") == null);
}

test "ishikawa: deep nesting and root only render finite scenes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep =
        "ishikawa-beta\n" ++
        "  Effect\n" ++
        "    A\n" ++
        "      B\n" ++
        "        C\n" ++
        "          D\n" ++
        "            E\n" ++
        "      F\n" ++
        "    G\n";
    const deep_scene = try renderScene(arena, deep, .{});
    try expectValidScene(&deep_scene);
    const only = try renderScene(arena, "ishikawa-beta\n  Effect\n", .{});
    try expectValidScene(&only);
    var texts: usize = 0;
    for (only.items) |item| {
        switch (item) {
            .text => texts += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), texts);
    try std.testing.expectError(error.InvalidModel, layout(arena, .{
        .nodes = &.{.{ .text = "B", .depth = 1 }},
    }, .{}));
    try std.testing.expectError(error.MissingEffect, layout(arena, .{}, .{}));
    try std.testing.expectError(error.InvalidModel, layout(arena, .{
        .nodes = &.{
            .{ .text = "A", .depth = 0 },
            .{ .text = "B", .depth = 2 },
        },
    }, .{}));
}

pub fn renderScene(
    arena: Allocator,
    text: []const u8,
    opts: Options,
) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}
