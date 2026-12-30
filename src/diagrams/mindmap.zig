//! Mindmap diagram: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0`'s mindmap grammar: a `mindmap` header, then
//! an indentation-based tree where each line is a node. A node is plain text or
//! `id[text]` / `id(text)` / `id((text))` / `id))text((` / `id)text(` /
//! `id{{text}}`; quoted descriptions may span lines, `<br/>` splits label
//! lines, and `::icon(...)` / `:::class` decorate the previous node. Blank
//! lines and `%%` comments are ignored.
//!
//! The model is arena-owned: `parse` borrows slices of `text` or arena copies
//! for multi-line quoted labels and allocates the node array in `arena`.
//! `layout` allocates every scene array in `arena`. Keep `text` and `arena`
//! alive while the model or a scene built from it is used.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const Options = @import("../options.zig").Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");
const Theme = @import("../theme.zig").Theme;

pub const Shape = enum { default, rounded_rect, rect, circle, cloud, bang, hexagon };

/// Sentinel parent value for the root node.
pub const no_parent: u32 = math.maxInt(u32);

pub const Node = struct {
    /// Node identifier as written; equals the description for plain nodes.
    node_id: []const u8,
    /// Label text with delimiters and quotes removed; `<br/>` and newlines stay.
    text: []const u8,
    shape: Shape,
    /// Zero-based nesting depth; the root is 0.
    depth: u32,
    /// Index into `Model.nodes`, or `no_parent` for the root.
    parent: u32,
    icon: ?[]const u8,
    class: ?[]const u8,

    pub fn init(node_id: []const u8, text: []const u8) Node {
        return .{
            .node_id = node_id,
            .text = text,
            .shape = .default,
            .depth = 0,
            .parent = no_parent,
            .icon = null,
            .class = null,
        };
    }
};

pub const Model = struct {
    nodes: []const Node,

    pub const empty: Model = .{
        .nodes = &.{},
    };
};

/// Branch colors for the first-level sections. Mermaid derives these from the
/// theme's `cScale` palette, which `theme.Theme` does not model, so a fixed
/// categorical palette stands in for it.
const branch_palette = [_]scene.Color{
    hex(0x4C78A8),
    hex(0xF58518),
    hex(0x54A24B),
    hex(0xE45756),
    hex(0x72B7B2),
    hex(0xEECA3B),
    hex(0xB279A2),
    hex(0x9D755D),
};

const horizontal_gap: f32 = 48.0;
const sibling_gap: f32 = 16.0;
const node_pad_x: f32 = 10.0;
const node_pad_y: f32 = 6.0;
const pill_pad_x: f32 = 12.0;
const line_height_factor: f32 = 1.3;
const branch_fill_alpha: f32 = 0.22;
const edge_width: f32 = 1.5;
const hexagon_ops: usize = 7;
const star_ops: usize = 13;
const star_points: usize = 12;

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

const Opener = struct {
    pos: usize,
    len: usize,
    shape: Shape,
    closer: []const u8,
};

const OpenEntry = struct {
    index: u32,
    indent: u32,
};

const ParsedNode = struct {
    node_id: []const u8,
    text: []const u8,
    shape: Shape,
};

/// Parses preprocessed mindmap text. Every returned slice borrows `text` or is
/// allocated in `arena`; callers keep both alive for the model's lifetime.
pub fn parse(arena: Allocator, text: []const u8) !Model {
    var nodes: std.ArrayList(Node) = .empty;
    var open: std.ArrayList(OpenEntry) = .empty;
    var lines: LineIterator = .{ .rest = text };
    var header_seen = false;

    while (lines.next()) |raw_line| {
        const stripped = stripComment(raw_line);
        const trimmed_end = mem.trimEnd(u8, stripped, " \t");
        const indent = countIndent(trimmed_end);
        const content = trimmed_end[indent..];
        if (content.len == 0) continue;
        if (!header_seen) {
            if (!std.ascii.eqlIgnoreCase(content, "mindmap")) return error.InvalidSyntax;
            header_seen = true;
            continue;
        }
        if (mem.startsWith(u8, content, "::icon(")) {
            try parseIconDecoration(content, &nodes);
            continue;
        }
        if (mem.startsWith(u8, content, ":::")) {
            const class = mem.trim(u8, content[3..], " \t");
            if (nodes.items.len > 0 and class.len > 0) {
                nodes.items[nodes.items.len - 1].class = class;
            }
            continue;
        }
        const parsed = try parseNodeLine(arena, content, &lines);
        try addNode(arena, &nodes, &open, indent, parsed);
    }

    if (!header_seen) return error.InvalidSyntax;
    if (nodes.items.len == 0) return error.EmptyMindmap;
    return .{ .nodes = try nodes.toOwnedSlice(arena) };
}

fn parseIconDecoration(content: []const u8, nodes: *std.ArrayList(Node)) !void {
    const prefix_len = "::icon(".len;
    const close = mem.findScalar(u8, content[prefix_len..], ')') orelse return error.InvalidSyntax;
    const icon = mem.trim(u8, content[prefix_len .. prefix_len + close], " \t");
    if (nodes.items.len > 0) nodes.items[nodes.items.len - 1].icon = icon;
}

fn addNode(
    arena: Allocator,
    nodes: *std.ArrayList(Node),
    open: *std.ArrayList(OpenEntry),
    indent: u32,
    parsed: ParsedNode,
) !void {
    const is_root = nodes.items.len == 0;
    var depth: usize = open.items.len;
    while (depth > 0 and open.items[depth - 1].indent >= indent) depth -= 1;
    if (depth == 0 and !is_root) return error.MultipleRoots;

    var parent: u32 = no_parent;
    var tree_depth: u32 = 0;
    if (depth > 0) {
        parent = open.items[depth - 1].index;
        tree_depth = nodes.items[@intCast(parent)].depth + 1;
    }
    const index: u32 = @intCast(nodes.items.len);
    var node: Node = .init(parsed.node_id, parsed.text);
    node.shape = parsed.shape;
    node.depth = tree_depth;
    node.parent = parent;
    try nodes.append(arena, node);
    open.shrinkRetainingCapacity(depth);
    try open.append(arena, .{ .index = index, .indent = indent });
}

fn parseNodeLine(arena: Allocator, first: []const u8, lines: *LineIterator) !ParsedNode {
    var source = first;
    if (quoteNeedsMore(source)) {
        var buffer: std.ArrayList(u8) = .empty;
        try buffer.appendSlice(arena, source);
        while (quoteNeedsMore(buffer.items)) {
            const next = lines.next() orelse return error.InvalidSyntax;
            try buffer.append(arena, '\n');
            try buffer.appendSlice(arena, next);
        }
        source = try buffer.toOwnedSlice(arena);
    }
    return parseNodeText(source);
}

fn quoteNeedsMore(text: []const u8) bool {
    const opener = findOpener(text) orelse return false;
    const rest = text[opener.pos + opener.len ..];
    if (rest.len == 0 or rest[0] != '"') return false;
    if (rest.len > 1 and rest[1] == '`') {
        return mem.find(u8, rest[2..], "`\"") == null;
    }
    return mem.findScalar(u8, rest[1..], '"') == null;
}

fn findOpener(text: []const u8) ?Opener {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const two = i + 1 < text.len;
        if (text[i] == '{' and two and text[i + 1] == '{') {
            return .{ .pos = i, .len = 2, .shape = .hexagon, .closer = "}}" };
        }
        if (text[i] == '(' and two and text[i + 1] == '(') {
            return .{ .pos = i, .len = 2, .shape = .circle, .closer = "))" };
        }
        if (text[i] == ')' and two and text[i + 1] == ')') {
            return .{ .pos = i, .len = 2, .shape = .bang, .closer = "((" };
        }
        switch (text[i]) {
            '[' => return .{ .pos = i, .len = 1, .shape = .rect, .closer = "]" },
            '(' => return .{ .pos = i, .len = 1, .shape = .rounded_rect, .closer = ")" },
            ')' => return .{ .pos = i, .len = 1, .shape = .cloud, .closer = "(" },
            else => {},
        }
    }
    return null;
}

fn parseNodeText(text: []const u8) !ParsedNode {
    const opener = findOpener(text) orelse return .{
        .node_id = text,
        .text = text,
        .shape = .default,
    };
    const prefix = mem.trimEnd(u8, text[0..opener.pos], " \t");
    const rest = text[opener.pos + opener.len ..];
    var descr: []const u8 = undefined;
    var after: []const u8 = undefined;
    if (rest.len > 0 and rest[0] == '"') {
        const quoted = try parseQuoted(rest);
        descr = quoted.descr;
        after = quoted.after;
        if (!mem.startsWith(u8, after, opener.closer)) return error.InvalidSyntax;
        after = after[opener.closer.len..];
    } else {
        const close = mem.find(u8, rest, opener.closer) orelse return error.InvalidSyntax;
        descr = rest[0..close];
        after = rest[close + opener.closer.len ..];
    }
    const trailing = mem.trim(u8, stripComment(after), " \t");
    if (trailing.len > 0) return error.InvalidSyntax;
    return .{
        .node_id = if (prefix.len > 0) prefix else descr,
        .text = descr,
        .shape = opener.shape,
    };
}

const Quoted = struct {
    descr: []const u8,
    after: []const u8,
};

fn parseQuoted(rest: []const u8) !Quoted {
    if (rest.len > 1 and rest[1] == '`') {
        const close = mem.find(u8, rest[2..], "`\"") orelse return error.InvalidSyntax;
        return .{
            .descr = rest[2 .. 2 + close],
            .after = rest[2 + close + 2 ..],
        };
    }
    const close = mem.findScalar(u8, rest[1..], '"') orelse return error.InvalidSyntax;
    return .{
        .descr = rest[1 .. 1 + close],
        .after = rest[1 + close + 1 ..],
    };
}

/// Drops a trailing `%%` comment that is not inside a quoted description.
fn stripComment(line: []const u8) []const u8 {
    var in_quote = false;
    var in_backtick = false;
    var i: usize = 0;
    while (i < line.len) {
        const byte = line[i];
        if (in_backtick) {
            if (byte == '`' and i + 1 < line.len and line[i + 1] == '"') {
                in_backtick = false;
                i += 2;
                continue;
            }
            i += 1;
            continue;
        }
        if (in_quote) {
            if (byte == '"') in_quote = false;
            i += 1;
            continue;
        }
        if (byte == '"') {
            if (i + 1 < line.len and line[i + 1] == '`') {
                in_backtick = true;
                i += 2;
                continue;
            }
            in_quote = true;
            i += 1;
            continue;
        }
        if (byte == '%' and i + 1 < line.len and line[i + 1] == '%') return line[0..i];
        i += 1;
    }
    return line;
}

fn countIndent(line: []const u8) u32 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return @intCast(i);
}

const TreeLinks = struct {
    first_child: []i32,
    next_sibling: []i32,
};

const NodeMetrics = struct {
    width: []f32,
    height: []f32,
    lines: [][]const []const u8,
};

const Size = struct {
    width: f32,
    height: f32,
};

const Columns = struct {
    x_left: []f32,
    width: f32,
};

const Vertical = struct {
    extent: []f32,
    center_y: []f32,
};

const Frame = struct {
    nodes: []const Node,
    links: TreeLinks,
    metrics: NodeMetrics,
    columns: Columns,
    vertical: Vertical,
    branches: []const u32,
    pad: f32,
};

/// Builds the scene for a parsed mindmap: a left-to-right tree with curved
/// branch links and shape-appropriate node outlines.
pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    const nodes = model.nodes;
    const n = nodes.len;
    if (n == 0) return error.EmptyMindmap;

    const links = try buildLinks(arena, nodes);
    const metrics = try measureNodes(arena, nodes, links, opts);
    const columns = try computeColumns(arena, nodes, metrics);
    const vertical = try placeVertically(arena, nodes, links, metrics);
    const branches = try computeBranches(arena, nodes);
    const pad = th.diagram_padding;
    const frame: Frame = .{
        .nodes = nodes,
        .links = links,
        .metrics = metrics,
        .columns = columns,
        .vertical = vertical,
        .branches = branches,
        .pad = pad,
    };

    const edge_ops = (n - 1) * 2;
    const polygon_ops = countPolygonOps(nodes);
    const ops = try arena.alloc(scene.PathOp, edge_ops + polygon_ops);
    const items = try arena.alloc(scene.Item, countItems(nodes, links, metrics));
    const edge_item_count = emitEdges(items, ops[0..edge_ops], frame);
    emitNodes(items[edge_item_count..], ops[edge_ops..], frame, opts);

    return .{
        .view_box = .{
            .x = 0,
            .y = 0,
            .w = columns.width + pad * 2.0,
            .h = vertical.extent[0] + pad * 2.0,
        },
        .items = items,
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = null,
        .desc = null,
    };
}

fn buildLinks(arena: Allocator, nodes: []const Node) !TreeLinks {
    const n = nodes.len;
    const first_child = try arena.alloc(i32, n);
    const next_sibling = try arena.alloc(i32, n);
    const last_child = try arena.alloc(i32, n);
    @memset(first_child, -1);
    @memset(next_sibling, -1);
    @memset(last_child, -1);
    if (nodes[0].parent != no_parent) return error.InvalidModel;
    var i: usize = 1;
    while (i < n) : (i += 1) {
        const parent = nodes[i].parent;
        if (parent == no_parent or parent >= i) return error.InvalidModel;
        const p: usize = @intCast(parent);
        if (nodes[i].depth != nodes[p].depth + 1) return error.InvalidModel;
        if (first_child[p] < 0) {
            first_child[p] = @intCast(i);
        } else {
            next_sibling[@intCast(last_child[p])] = @intCast(i);
        }
        last_child[p] = @intCast(i);
    }
    return .{ .first_child = first_child, .next_sibling = next_sibling };
}

fn measureNodes(
    arena: Allocator,
    nodes: []const Node,
    links: TreeLinks,
    opts: Options,
) !NodeMetrics {
    const n = nodes.len;
    const width = try arena.alloc(f32, n);
    const height = try arena.alloc(f32, n);
    const lines = try arena.alloc([]const []const u8, n);
    const line_height = opts.theme.font_size * line_height_factor;
    for (nodes, 0..) |node, i| {
        const label_lines = try splitLabel(arena, node.text);
        lines[i] = label_lines;
        var label_width: f32 = 0;
        for (label_lines) |line| {
            const measured = opts.measurer.width(line, opts.theme.font_size, .{});
            label_width = @max(label_width, measured);
        }
        const block_height = @as(f32, @floatFromInt(label_lines.len)) * line_height;
        const size = nodeSize(node, i, links.first_child[i] >= 0, label_width, block_height);
        width[i] = size.width;
        height[i] = size.height;
    }
    return .{ .width = width, .height = height, .lines = lines };
}

fn nodeSize(
    node: Node,
    index: usize,
    has_children: bool,
    label_width: f32,
    block_height: f32,
) Size {
    return switch (node.shape) {
        .rect, .rounded_rect => .{
            .width = label_width + 2.0 * node_pad_x,
            .height = block_height + 2.0 * node_pad_y,
        },
        .circle => blk: {
            const side = @max(label_width, block_height) + 2.0 * node_pad_x;
            break :blk .{ .width = side, .height = side };
        },
        .cloud => .{
            .width = label_width + 2.0 * node_pad_x + 8.0,
            .height = block_height + 2.0 * node_pad_y + 6.0,
        },
        .hexagon => blk: {
            const inset = (block_height + 2.0 * node_pad_y) * 0.25;
            break :blk .{
                .width = label_width + 2.0 * node_pad_x + 2.0 * inset,
                .height = block_height + 2.0 * node_pad_y,
            };
        },
        .bang => .{
            .width = label_width + 2.0 * node_pad_x + 16.0,
            .height = block_height + 2.0 * node_pad_y + 16.0,
        },
        .default => if (index == 0 or has_children) .{
            .width = label_width + 2.0 * pill_pad_x,
            .height = block_height + 2.0 * node_pad_y,
        } else .{
            .width = @max(label_width, 4.0),
            .height = block_height,
        },
    };
}

/// Splits a label on `<br/>`-style tags and newlines. Returned slices borrow
/// `label`; the outer line array is allocated in `arena`.
fn splitLabel(arena: Allocator, label: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i < label.len) {
        if (label[i] == '\n') {
            try lines.append(arena, label[start..i]);
            i += 1;
            start = i;
            continue;
        }
        if (label[i] == '<') {
            if (brTagLen(label[i..])) |len| {
                try lines.append(arena, label[start..i]);
                i += len;
                start = i;
                continue;
            }
        }
        i += 1;
    }
    try lines.append(arena, label[start..]);
    return lines.toOwnedSlice(arena);
}

fn brTagLen(text: []const u8) ?usize {
    if (text.len < 3 or text[0] != '<') return null;
    if (!std.ascii.eqlIgnoreCase(text[1..3], "br")) return null;
    var i: usize = 3;
    while (i < text.len and text[i] == ' ') i += 1;
    if (i < text.len and text[i] == '/') i += 1;
    while (i < text.len and text[i] == ' ') i += 1;
    if (i < text.len and text[i] == '>') return i + 1;
    return null;
}

fn computeColumns(arena: Allocator, nodes: []const Node, metrics: NodeMetrics) !Columns {
    var max_depth: u32 = 0;
    for (nodes) |node| max_depth = @max(max_depth, node.depth);
    const depth_count: usize = @as(usize, max_depth) + 1;
    const depth_width = try arena.alloc(f32, depth_count);
    @memset(depth_width, 0);
    for (nodes, 0..) |node, i| {
        const d: usize = @intCast(node.depth);
        depth_width[d] = @max(depth_width[d], metrics.width[i]);
    }
    const x_left = try arena.alloc(f32, depth_count);
    x_left[0] = 0;
    var d: usize = 1;
    while (d < depth_count) : (d += 1) {
        x_left[d] = x_left[d - 1] + depth_width[d - 1] + horizontal_gap;
    }
    return .{
        .x_left = x_left,
        .width = x_left[depth_count - 1] + depth_width[depth_count - 1],
    };
}

fn placeVertically(
    arena: Allocator,
    nodes: []const Node,
    links: TreeLinks,
    metrics: NodeMetrics,
) !Vertical {
    const n = nodes.len;
    const extent = try arena.alloc(f32, n);
    const band_top = try arena.alloc(f32, n);
    const center_y = try arena.alloc(f32, n);
    @memset(band_top, 0);
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        const first = links.first_child[i];
        if (first < 0) {
            extent[i] = metrics.height[i];
            continue;
        }
        var total: f32 = 0;
        var count: u32 = 0;
        var child = first;
        while (child >= 0) {
            const ci: usize = @intCast(child);
            if (count > 0) total += sibling_gap;
            total += extent[ci];
            count += 1;
            child = links.next_sibling[ci];
        }
        extent[i] = @max(metrics.height[i], total);
    }
    i = 0;
    while (i < n) : (i += 1) {
        center_y[i] = band_top[i] + extent[i] / 2.0;
        const first = links.first_child[i];
        if (first < 0) continue;
        var total: f32 = 0;
        var count: u32 = 0;
        var child = first;
        while (child >= 0) {
            const ci: usize = @intCast(child);
            if (count > 0) total += sibling_gap;
            total += extent[ci];
            count += 1;
            child = links.next_sibling[ci];
        }
        var cursor = band_top[i] + (extent[i] - total) / 2.0;
        child = first;
        while (child >= 0) {
            const ci: usize = @intCast(child);
            band_top[ci] = cursor;
            cursor += extent[ci] + sibling_gap;
            child = links.next_sibling[ci];
        }
    }
    return .{ .extent = extent, .center_y = center_y };
}

fn computeBranches(arena: Allocator, nodes: []const Node) ![]u32 {
    const palette_len: u32 = @intCast(branch_palette.len);
    const branches = try arena.alloc(u32, nodes.len);
    branches[0] = 0;
    var next_root_branch: u32 = 0;
    var i: usize = 1;
    while (i < nodes.len) : (i += 1) {
        if (nodes[i].parent == 0) {
            branches[i] = next_root_branch % palette_len;
            next_root_branch += 1;
        } else {
            branches[i] = branches[@intCast(nodes[i].parent)];
        }
    }
    return branches;
}

fn drawsShape(node: Node, index: usize, links: TreeLinks) bool {
    return node.shape != .default or index == 0 or links.first_child[index] >= 0;
}

fn countItems(nodes: []const Node, links: TreeLinks, metrics: NodeMetrics) usize {
    var count: usize = nodes.len - 1;
    for (nodes, 0..) |node, i| {
        if (drawsShape(node, i, links)) count += 1;
        count += metrics.lines[i].len;
    }
    return count;
}

fn countPolygonOps(nodes: []const Node) usize {
    var count: usize = 0;
    for (nodes) |node| {
        count += switch (node.shape) {
            .hexagon => hexagon_ops,
            .bang => star_ops,
            else => 0,
        };
    }
    return count;
}

fn nodeRect(frame: Frame, i: usize) scene.Rect {
    const depth: usize = @intCast(frame.nodes[i].depth);
    return .{
        .x = frame.pad + frame.columns.x_left[depth],
        .y = frame.pad + frame.vertical.center_y[i] - frame.metrics.height[i] / 2.0,
        .w = frame.metrics.width[i],
        .h = frame.metrics.height[i],
    };
}

fn emitEdges(items: []scene.Item, ops: []scene.PathOp, frame: Frame) usize {
    var item_index: usize = 0;
    var op_index: usize = 0;
    var i: usize = 1;
    while (i < frame.nodes.len) : (i += 1) {
        const parent: usize = @intCast(frame.nodes[i].parent);
        const from: scene.Point = .{
            .x = frame.pad + frame.columns.x_left[frame.nodes[parent].depth] +
                frame.metrics.width[parent],
            .y = frame.pad + frame.vertical.center_y[parent],
        };
        const to: scene.Point = .{
            .x = frame.pad + frame.columns.x_left[frame.nodes[i].depth],
            .y = frame.pad + frame.vertical.center_y[i],
        };
        const mid_x = (from.x + to.x) / 2.0;
        const edge_ops = ops[op_index..][0..2];
        edge_ops[0] = .{ .move_to = from };
        edge_ops[1] = .{ .cubic_to = .{
            .c1 = .{ .x = mid_x, .y = from.y },
            .c2 = .{ .x = mid_x, .y = to.y },
            .to = to,
        } };
        op_index += 2;
        items[item_index] = .{ .path = .{
            .ops = edge_ops,
            .paint = .{
                .stroke = branch_palette[frame.branches[i]],
                .stroke_width = edge_width,
                .line_cap = .round,
            },
        } };
        item_index += 1;
    }
    return item_index;
}

fn emitNodes(items: []scene.Item, ops: []scene.PathOp, frame: Frame, opts: Options) void {
    const th = opts.theme;
    const n = frame.nodes.len;
    var item_index: usize = 0;
    var op_index: usize = 0;
    var step: usize = 1;
    while (step <= n) : (step += 1) {
        const i = step % n;
        const node = frame.nodes[i];
        const rect = nodeRect(frame, i);
        if (drawsShape(node, i, frame.links)) {
            const shape_ops: []scene.PathOp = switch (node.shape) {
                .hexagon => blk: {
                    const slice_ops = ops[op_index..][0..hexagon_ops];
                    op_index += hexagon_ops;
                    break :blk slice_ops;
                },
                .bang => blk: {
                    const slice_ops = ops[op_index..][0..star_ops];
                    op_index += star_ops;
                    break :blk slice_ops;
                },
                else => ops[op_index..][0..0],
            };
            items[item_index] = writeShape(
                node,
                i,
                rect,
                branch_palette[frame.branches[i]],
                th,
                shape_ops,
            );
            item_index += 1;
        }
        item_index += writeNodeTexts(items[item_index..], i, frame, th);
    }
    assert(item_index == items.len);
    assert(op_index == ops.len);
}

fn writeNodeTexts(items: []scene.Item, index: usize, frame: Frame, th: Theme) usize {
    const lines = frame.metrics.lines[index];
    const line_height = th.font_size * line_height_factor;
    const depth: usize = @intCast(frame.nodes[index].depth);
    const cx = frame.pad + frame.columns.x_left[depth] + frame.metrics.width[index] / 2.0;
    const cy = frame.pad + frame.vertical.center_y[index];
    for (lines, 0..) |line, line_index| {
        const offset: f32 = (@as(f32, @floatFromInt(line_index)) -
            @as(f32, @floatFromInt(lines.len - 1)) / 2.0) * line_height;
        items[line_index] = .{ .text = .{
            .pos = .{ .x = cx, .y = cy + offset },
            .text = line,
            .size = th.font_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = th.text_color,
        } };
    }
    return lines.len;
}

fn writeShape(
    node: Node,
    index: usize,
    rect: scene.Rect,
    branch_color: scene.Color,
    th: Theme,
    ops: []scene.PathOp,
) scene.Item {
    const paint: scene.Paint = if (index == 0) .{
        .fill = th.primary_color,
        .stroke = th.primary_border,
        .stroke_width = th.stroke_width,
    } else .{
        .fill = .{
            .r = branch_color.r,
            .g = branch_color.g,
            .b = branch_color.b,
            .a = branch_fill_alpha,
        },
        .stroke = branch_color,
        .stroke_width = th.stroke_width,
    };
    return switch (node.shape) {
        .rect => .{ .rect = .{ .rect = rect, .radius = 0, .paint = paint } },
        .rounded_rect => .{ .rect = .{ .rect = rect, .radius = th.radius, .paint = paint } },
        .circle, .cloud => .{ .ellipse = .{ .rect = rect, .paint = paint } },
        .hexagon => blk: {
            writeHexagon(ops, rect);
            break :blk .{ .path = .{
                .ops = ops,
                .paint = paintWithJoin(paint),
            } };
        },
        .bang => blk: {
            writeStar(ops, rect);
            break :blk .{ .path = .{
                .ops = ops,
                .paint = paintWithJoin(paint),
            } };
        },
        .default => .{ .rect = .{
            .rect = rect,
            .radius = rect.h / 2.0,
            .paint = paint,
        } },
    };
}

fn paintWithJoin(paint: scene.Paint) scene.Paint {
    var joined = paint;
    joined.line_join = .round;
    return joined;
}

fn writeHexagon(ops: []scene.PathOp, rect: scene.Rect) void {
    const inset = rect.h * 0.25;
    const cy = rect.y + rect.h / 2.0;
    const points = [6]scene.Point{
        .{ .x = rect.x, .y = cy },
        .{ .x = rect.x + inset, .y = rect.y },
        .{ .x = rect.x + rect.w - inset, .y = rect.y },
        .{ .x = rect.x + rect.w, .y = cy },
        .{ .x = rect.x + rect.w - inset, .y = rect.y + rect.h },
        .{ .x = rect.x + inset, .y = rect.y + rect.h },
    };
    writePolygonOps(ops, &points);
}

fn writeStar(ops: []scene.PathOp, rect: scene.Rect) void {
    const cx = rect.x + rect.w / 2.0;
    const cy = rect.y + rect.h / 2.0;
    const rx = rect.w / 2.0;
    const ry = rect.h / 2.0;
    var points: [star_points]scene.Point = undefined;
    for (0..star_points) |k| {
        const angle: f32 = @floatCast(@as(f64, @floatFromInt(k)) *
            (2.0 * math.pi / @as(f64, @floatFromInt(star_points))));
        const scale: f32 = if (k % 2 == 0) 1.0 else 0.86;
        points[k] = .{
            .x = cx + @cos(angle) * rx * scale,
            .y = cy + @sin(angle) * ry * scale,
        };
    }
    writePolygonOps(ops, &points);
}

fn writePolygonOps(ops: []scene.PathOp, points: []const scene.Point) void {
    assert(ops.len == points.len + 1);
    ops[0] = .{ .move_to = points[0] };
    for (points[1..], 1..) |point, index| {
        ops[index] = .{ .line_to = point };
    }
    ops[points.len] = .close;
}

fn hex(rgb: u24) scene.Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
        .a = 1.0,
    };
}

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

fn testStripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---\n")) return source;
    const rest = source[4..];
    const close = mem.find(u8, rest, "\n---\n") orelse return source;
    return rest[close + "\n---\n".len ..];
}

fn expectInsidePoint(point: scene.Point, box: scene.Rect) !void {
    const epsilon: f32 = 0.01;
    try testing.expect(point.isFinite());
    try testing.expect(point.x >= box.x - epsilon);
    try testing.expect(point.x <= box.x + box.w + epsilon);
    try testing.expect(point.y >= box.y - epsilon);
    try testing.expect(point.y <= box.y + box.h + epsilon);
}

fn expectInsideRect(rect: scene.Rect, box: scene.Rect) !void {
    const epsilon: f32 = 0.01;
    try testing.expect(rect.isFinite());
    try testing.expect(rect.x >= box.x - epsilon);
    try testing.expect(rect.y >= box.y - epsilon);
    try testing.expect(rect.x + rect.w <= box.x + box.w + epsilon);
    try testing.expect(rect.y + rect.h <= box.y + box.h + epsilon);
}

fn checkScene(sc: scene.Scene, opts: Options) !void {
    const box = sc.view_box;
    try testing.expect(box.isFinite());
    try testing.expect(box.w > 0);
    try testing.expect(box.h > 0);
    for (sc.items) |item| {
        switch (item) {
            .rect => |shape| try expectInsideRect(shape.rect, box),
            .ellipse => |shape| try expectInsideRect(shape.rect, box),
            .path => |path| {
                for (path.ops) |op| switch (op) {
                    .move_to => |p| try expectInsidePoint(p, box),
                    .line_to => |p| try expectInsidePoint(p, box),
                    .quad_to => |q| {
                        try expectInsidePoint(q.ctrl, box);
                        try expectInsidePoint(q.to, box);
                    },
                    .cubic_to => |c| {
                        try expectInsidePoint(c.c1, box);
                        try expectInsidePoint(c.c2, box);
                        try expectInsidePoint(c.to, box);
                    },
                    .arc_to => |a| try expectInsidePoint(a.to, box),
                    .close => {},
                };
            },
            .text => |t| {
                try expectInsidePoint(t.pos, box);
                try expectTextInside(t, opts, box);
            },
        }
    }
}

fn expectTextInside(t: scene.Text, opts: Options, box: scene.Rect) !void {
    const epsilon: f32 = 0.01;
    const width = opts.measurer.width(t.text, t.size, .{ .bold = t.weight == .bold });
    const left = switch (t.anchor) {
        .start => t.pos.x,
        .middle => t.pos.x - width / 2.0,
        .end => t.pos.x - width,
    };
    try testing.expect(left >= box.x - epsilon);
    try testing.expect(left + width <= box.x + box.w + epsilon);
    const half_height = t.size * 0.6;
    try testing.expect(t.pos.y - half_height >= box.y - epsilon);
    try testing.expect(t.pos.y + half_height <= box.y + box.h + epsilon);
}

fn checkRenderedSvg(
    arena: Allocator,
    source: []const u8,
    opts: Options,
) !void {
    const model = try parse(arena, source);
    const sc = try layout(arena, model, opts);
    try checkScene(sc, opts);
    const buffer = try arena.alloc(u8, 1 << 20);
    var writer: Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    const rendered = writer.buffered();
    try testing.expectStringStartsWith(rendered, "<svg xmlns=");
    try testing.expectStringEndsWith(rendered, "</svg>");
    for (model.nodes) |node| {
        const lines = try splitLabel(arena, node.text);
        for (lines) |line| {
            if (line.len == 0) continue;
            try testing.expect(mem.find(u8, rendered, line) != null);
        }
    }
    const again = try renderScene(arena, source, opts);
    const buffer2 = try arena.alloc(u8, 1 << 20);
    var writer2: Io.Writer = .fixed(buffer2);
    try svg_mod.write(&again, &writer2);
    try testing.expectEqualStrings(rendered, writer2.buffered());
}

test "every mindmap docs example parses, renders, and is deterministic" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs_json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/mindmap-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const examples = parsed.array.items;
    try testing.expectEqual(@as(usize, 13), examples.len);
    for (examples) |example| {
        try checkRenderedSvg(arena, testStripFrontmatter(example.string), .{});
    }
}

test "docs examples expose shapes, decorations, and tree structure" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs_json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/mindmap-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const examples = parsed.array.items;

    var models: std.ArrayList(Model) = .empty;
    for (examples) |example| {
        try models.append(arena, try parse(arena, example.string));
    }

    // Example 0: the full feature tour.
    const big = models.items[0];
    try testing.expectEqual(@as(usize, 15), big.nodes.len);
    try testing.expectEqualStrings("root", big.nodes[0].node_id);
    try testing.expectEqualStrings("mindmap", big.nodes[0].text);
    try testing.expectEqual(Shape.circle, big.nodes[0].shape);
    try testing.expectEqual(@as(u32, 0), big.nodes[0].depth);
    try testing.expectEqualStrings("Origins", big.nodes[1].text);
    try testing.expectEqual(@as(u32, 1), big.nodes[1].depth);
    try testing.expectEqualStrings("fa fa-book", big.nodes[2].icon.?);
    const br_lines = try splitLabel(arena, big.nodes[6].text);
    try testing.expectEqual(@as(usize, 2), br_lines.len);
    try testing.expectEqualStrings("On effectiveness", br_lines[0]);
    try testing.expectEqualStrings("and features", br_lines[1]);
    try testing.expectEqual(@as(u32, 2), big.nodes[6].depth);
    var deepest: u32 = 0;
    for (big.nodes) |node| deepest = @max(deepest, node.depth);
    try testing.expectEqual(@as(u32, 4), deepest);

    // Example 1: Root -> A -> B, C.
    const chain = models.items[1];
    try testing.expectEqual(@as(usize, 4), chain.nodes.len);
    try testing.expectEqual(@as(u32, 1), chain.nodes[1].depth);
    try testing.expectEqual(@as(u32, 2), chain.nodes[2].depth);
    try testing.expectEqual(@as(u32, 2), chain.nodes[3].depth);
    try testing.expectEqual(@as(u32, 1), chain.nodes[3].parent);

    // Examples 2-8: one shape per example.
    const shapes = [_]Shape{
        .rect, .rounded_rect, .circle, .bang, .cloud, .hexagon, .default,
    };
    for (shapes, 2..) |shape, index| {
        try testing.expectEqual(@as(usize, 1), models.items[index].nodes.len);
        try testing.expectEqual(shape, models.items[index].nodes[0].shape);
    }
    try testing.expectEqualStrings("id", models.items[2].nodes[0].node_id);
    try testing.expectEqualStrings("I am a square", models.items[2].nodes[0].text);
    try testing.expectEqualStrings("I am the default shape", models.items[8].nodes[0].text);

    // Example 9: icons decorate the preceding node.
    const icons = models.items[9];
    try testing.expectEqualStrings("fa fa-book", icons.nodes[1].icon.?);
    try testing.expectEqualStrings("mdi mdi-skull-outline", icons.nodes[2].icon.?);

    // Example 10: class decoration with spaces.
    const classes = models.items[10];
    try testing.expectEqualStrings("urgent large", classes.nodes[1].class.?);
    try testing.expectEqualStrings("A", classes.nodes[1].text);

    // Example 11: indentation jump attaches C to A, not B.
    const jump = models.items[11];
    try testing.expectEqual(@as(usize, 4), jump.nodes.len);
    try testing.expectEqualStrings("B", jump.nodes[2].text);
    try testing.expectEqualStrings("C", jump.nodes[3].text);
    try testing.expectEqual(@as(u32, 2), jump.nodes[3].depth);
    try testing.expectEqual(@as(u32, 1), jump.nodes[3].parent);

    // Example 12: backtick markdown labels span lines and keep newlines.
    const markdown = models.items[12];
    try testing.expectEqual(@as(usize, 3), markdown.nodes.len);
    try testing.expectEqualStrings("id1", markdown.nodes[0].node_id);
    try testing.expect(mem.find(u8, markdown.nodes[0].text, "\na second line\n") != null);
    try testing.expect(mem.find(u8, markdown.nodes[0].text, "🤓") != null);
    try testing.expectEqualStrings("id3", markdown.nodes[2].node_id);
    try testing.expectEqualStrings("Regular labels still works", markdown.nodes[2].text);
}

test "comments, blank lines, and trailing comments are tolerated" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "\n \nmindmap\n  root(Root)\n    Child(Child)\n      a(a)\n\n" ++
        "      %% This is a comment\n      b[New Stuff] %% trailing\n";
    const model = try parse(arena, source);
    try testing.expectEqual(@as(usize, 4), model.nodes.len);
    try testing.expectEqualStrings("Root", model.nodes[0].text);
    try testing.expectEqualStrings("a", model.nodes[2].text);
    try testing.expectEqualStrings("New Stuff", model.nodes[3].text);
    try testing.expectEqual(@as(u32, 1), model.nodes[3].parent);
}

test "malformed input returns clean errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\nA\n"));
    try testing.expectError(error.EmptyMindmap, parse(arena, "mindmap\n"));
    try testing.expectError(error.EmptyMindmap, parse(arena, "mindmap\n%% only a comment\n"));
    try testing.expectError(
        error.MultipleRoots,
        parse(arena, "mindmap\n    root\n    fakeRoot\n"),
    );
    try testing.expectError(
        error.MultipleRoots,
        parse(arena, "mindmap\n          root\n        fakeRoot\n    wrong\n"),
    );
    try testing.expectError(error.InvalidSyntax, parse(arena, "mindmap\n    root[unclosed\n"));
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "mindmap\n    root[ok] extra\n"),
    );
    try testing.expectError(error.InvalidSyntax, parse(arena, "mindmap\n    root[\"open\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "mindmap\n    root[`md\n"));
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "mindmap\n    root\n    ::icon(no\n"),
    );
    var bad_node: Node = .init("root", "root");
    bad_node.parent = 0;
    try testing.expectError(error.InvalidModel, layout(arena, .{
        .nodes = &.{bad_node},
    }, .{}));
}

test "generated 100-node mindmap renders within bounds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "mindmap\n    root((Large root))\n");
    for (0..100) |i| {
        const depth = i % 6;
        const indent = 8 + depth * 4;
        for (0..indent) |_| try source.append(arena, ' ');
        const line = try arena.print("node {d} label\n", .{i});
        try source.appendSlice(arena, line);
    }
    const model = try parse(arena, source.items);
    try testing.expectEqual(@as(usize, 101), model.nodes.len);
    const sc = try layout(arena, model, .{});
    try checkScene(sc, .{});
    const buffer = try arena.alloc(u8, 1 << 20);
    var writer: Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    const rendered = writer.buffered();
    try testing.expect(mem.find(u8, rendered, ">node 0 label</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">node 99 label</text>") != null);
    const again = try renderScene(arena, source.items, .{});
    try testing.expectEqual(sc.items.len, again.items.len);
}
