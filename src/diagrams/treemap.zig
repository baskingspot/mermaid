//! Treemap diagram: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0`'s `treemap-beta` grammar, which is a
//! Langium grammar upstream (`corpus/mermaid-12.1.0/docs/treemap-docs.json`):
//! quoted section and item names, indentation for nesting, `"Leaf": value`
//! (or `"Leaf", value`), `:::class` selectors on sections and leaves,
//! `classDef` declarations, and optional `title`/`accTitle`/`accDescr` lines.
//! Frontmatter is stripped by `preprocess.zig`; `parse` also tolerates `%%`
//! comments and CRLF for direct callers.
//!
//! Config keys such as `valueFormat` and `diagramPadding` are not read here;
//! values print with thousands separators and the canvas uses fixed Mermaid
//! defaults (640 x 400) with the theme's padding.
//!
//! Lifetime: model names, class selectors and style values borrow `text` or
//! live in the arena passed to `parse`. Child index slices, property slices,
//! scene items, formatted values and legend strings live in the arena too.
//!
//! Determinism: nodes keep document order, sibling rows sort by leaf sum
//! descending with the node index as tie-break, and no hash-map iteration
//! reaches the output.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");

const palette = [_]scene.Color{
    hex(0x4C78A8),
    hex(0xF58518),
    hex(0x54A24B),
    hex(0xE45756),
    hex(0x72B7B2),
    hex(0xEECA3B),
    hex(0xB279A2),
    hex(0x9D755D),
};

/// Mermaid sizes the treemap canvas as ten times `nodeWidth` by ten times
/// `nodeHeight` (64 x 40 defaults).
const canvas_w: f64 = 640;
const canvas_h: f64 = 400;
const gap: f64 = 3;
const header_height: f64 = 28;
const short_header: f64 = 18;
const side_inset: f64 = 6;
const section_alpha: f32 = 0.18;
const leaf_alpha: f32 = 0.85;
const title_size_delta: f32 = 2;
const line_height: f32 = 1.25;
const title_gap: f32 = 8;
const leaf_font_scale: f32 = 0.875;
const leaf_font_min_scale: f32 = 0.5;
const section_font_min_scale: f32 = 0.5625;
const legend_font_scale: f32 = 0.75;
const legend_gap: f32 = 16;

pub const StyleProp = struct {
    key: []const u8,
    value: []const u8,
};

pub const NodeKind = enum { section, leaf };

pub const Node = struct {
    name: []const u8,
    kind: NodeKind,
    /// Leaf value; zero for sections.
    value: f64,
    /// Sum of the leaf values under this node.
    total: f64,
    children: []const u32,
    depth: u32,
    class_name: ?[]const u8,
    /// Resolved `classDef` declarations for `class_name`.
    props: []const StyleProp,

    pub fn init(name: []const u8, kind: NodeKind) Node {
        return .{
            .name = name,
            .kind = kind,
            .value = 0,
            .total = 0,
            .children = &.{},
            .depth = 0,
            .class_name = null,
            .props = &.{},
        };
    }
};

pub const Model = struct {
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    nodes: []const Node,
    roots: []const u32,

    pub const empty: Model = .{
        .title = null,
        .acc_title = null,
        .acc_descr = null,
        .nodes = &.{},
        .roots = &.{},
    };
};

// ---------------------------------------------------------------------------
// Parsing

const Cursor = struct {
    src: []const u8,
    pos: usize = 0,

    fn skipWs(self: *Cursor) void {
        while (self.pos < self.src.len and
            (self.src[self.pos] == ' ' or self.src[self.pos] == '\t'))
        {
            self.pos += 1;
        }
    }

    fn atEnd(self: *const Cursor) bool {
        return self.pos >= self.src.len;
    }

    fn peek(self: *const Cursor) ?u8 {
        return if (self.pos < self.src.len) self.src[self.pos] else null;
    }
};

const Row = struct {
    indent: u32,
    name: []const u8,
    kind: NodeKind,
    value: f64 = 0,
    class_name: ?[]const u8 = null,
};

const ClassDef = struct {
    name: []const u8,
    props: []const StyleProp,
};

const ParseState = struct {
    arena: Allocator,
    rows: std.ArrayList(Row) = .empty,
    classes: std.ArrayList(ClassDef) = .empty,
    title: ?[]const u8 = null,
    acc_title: ?[]const u8 = null,
    acc_descr: ?[]const u8 = null,
    header_seen: bool = false,
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var st: ParseState = .{ .arena = arena };
    var rest = text;
    while (nextLine(&rest)) |raw| {
        const line = mem.trimEnd(u8, stripLineComment(raw), " \t\r");
        const body = mem.trimStart(u8, line, " \t");
        if (body.len == 0) continue;
        if (!st.header_seen) {
            if (!isHeader(body)) return error.InvalidSyntax;
            st.header_seen = true;
            continue;
        }
        const indent = @intFromPtr(body.ptr) - @intFromPtr(line.ptr);
        try parseLine(&st, body, indent);
    }
    if (!st.header_seen) return error.InvalidSyntax;
    if (st.rows.items.len == 0) return error.NoNodes;
    return buildModel(arena, &st);
}

fn nextLine(rest: *[]const u8) ?[]const u8 {
    if (rest.*.len == 0) return null;
    const end = mem.findScalar(u8, rest.*, '\n') orelse rest.*.len;
    const line = rest.*[0..end];
    rest.* = if (end >= rest.*.len) "" else rest.*[end + 1 ..];
    return line;
}

fn stripLineComment(line: []const u8) []const u8 {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const byte = line[i];
        if (quote != 0) {
            if (byte == quote) quote = 0;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            quote = byte;
            continue;
        }
        if (byte == '%' and i + 1 < line.len and line[i + 1] == '%') return line[0..i];
    }
    return line;
}

fn isHeader(body: []const u8) bool {
    return std.ascii.eqlIgnoreCase(body, "treemap-beta") or
        std.ascii.eqlIgnoreCase(body, "treemap");
}

fn isIdentStart(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_';
}

fn isIdentChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn keywordRest(body: []const u8, word: []const u8) ?[]const u8 {
    if (body.len < word.len) return null;
    if (!std.ascii.eqlIgnoreCase(body[0..word.len], word)) return null;
    if (body.len > word.len and isIdentChar(body[word.len])) return null;
    return body[word.len..];
}

fn parseLine(st: *ParseState, body: []const u8, indent: usize) !void {
    if (keywordRest(body, "classDef")) |rest| {
        return parseClassDef(st, rest);
    }
    if (keywordRest(body, "title")) |rest| {
        const title = mem.trim(u8, rest, " \t");
        if (title.len == 0) return error.InvalidSyntax;
        st.title = try normalizeQuoted(title);
        return;
    }
    if (accessorRest(body, "accTitle")) |rest| {
        st.acc_title = try accessorValue(rest);
        return;
    }
    if (accessorRest(body, "accDescr")) |rest| {
        st.acc_descr = try accessorValue(rest);
        return;
    }
    try parseNodeRow(st, body, indent);
}

fn accessorRest(body: []const u8, word: []const u8) ?[]const u8 {
    const rest = keywordRest(body, word) orelse return null;
    const trimmed = mem.trimStart(u8, rest, " \t");
    if (trimmed.len > 0 and trimmed[0] == ':') return trimmed[1..];
    if (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) return rest;
    return null;
}

fn accessorValue(rest: []const u8) !?[]const u8 {
    const value = mem.trim(u8, rest, " \t\r");
    if (value.len == 0) return null;
    const normalized = try normalizeQuoted(value);
    return normalized;
}

fn normalizeQuoted(text: []const u8) ![]const u8 {
    const trimmed = mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return error.InvalidSyntax;
    if (trimmed.len >= 2 and (trimmed[0] == '"' or trimmed[0] == '\'') and
        trimmed[trimmed.len - 1] == trimmed[0])
    {
        return trimmed[1 .. trimmed.len - 1];
    }
    return trimmed;
}

fn parseNodeRow(st: *ParseState, body: []const u8, indent: usize) !void {
    var cur: Cursor = .{ .src = body };
    cur.skipWs();
    const quote = cur.peek() orelse return error.InvalidSyntax;
    if (quote != '"' and quote != '\'') return error.InvalidSyntax;
    cur.pos += 1;
    const start = cur.pos;
    const end = mem.findScalarPos(u8, cur.src, start, quote) orelse return error.InvalidSyntax;
    const name = cur.src[start..end];
    cur.pos = end + 1;
    cur.skipWs();

    var kind: NodeKind = .section;
    var value: f64 = 0;
    if (!startsWith(cur.src[cur.pos..], ":::")) {
        if (cur.peek() == ':' or cur.peek() == ',') {
            cur.pos += 1;
            cur.skipWs();
            const number_start = cur.pos;
            try scanValueNumber(&cur);
            value = try parseTreemapNumber(cur.src[number_start..cur.pos]);
            kind = .leaf;
            cur.skipWs();
        }
    }
    const class_name = try parseClassSelector(&cur);
    cur.skipWs();
    if (!cur.atEnd()) return error.InvalidSyntax;
    try st.rows.append(st.arena, .{
        .indent = @intCast(@min(indent, 0xFFFF_FFFF)),
        .name = name,
        .kind = kind,
        .value = value,
        .class_name = class_name,
    });
}

fn startsWith(haystack: []const u8, prefix: []const u8) bool {
    return mem.startsWith(u8, haystack, prefix);
}

fn parseClassSelector(cur: *Cursor) !?[]const u8 {
    cur.skipWs();
    if (!startsWith(cur.src[cur.pos..], ":::")) return null;
    cur.pos += 3;
    cur.skipWs();
    if (cur.pos >= cur.src.len or !isIdentStart(cur.src[cur.pos])) return error.InvalidSyntax;
    const start = cur.pos;
    cur.pos += 1;
    while (cur.pos < cur.src.len and isIdentChar(cur.src[cur.pos])) cur.pos += 1;
    return cur.src[start..cur.pos];
}

fn scanValueNumber(cur: *Cursor) !void {
    var digits: usize = 0;
    if (cur.pos < cur.src.len and (cur.src[cur.pos] == '+' or cur.src[cur.pos] == '-')) {
        cur.pos += 1;
    }
    while (cur.pos < cur.src.len) : (cur.pos += 1) {
        const byte = cur.src[cur.pos];
        if (std.ascii.isDigit(byte)) {
            digits += 1;
        } else if (byte != ',' and byte != '_') {
            break;
        }
    }
    if (cur.pos < cur.src.len and cur.src[cur.pos] == '.') {
        cur.pos += 1;
        while (cur.pos < cur.src.len) : (cur.pos += 1) {
            const byte = cur.src[cur.pos];
            if (std.ascii.isDigit(byte)) {
                digits += 1;
            } else if (byte != '_') {
                break;
            }
        }
    }
    if (digits == 0) return error.InvalidNumber;
}

/// Parses a treemap number, allowing commas and underscores as digit
/// grouping the way Mermaid's `NUMBER2` token does.
fn parseTreemapNumber(raw: []const u8) !f64 {
    var index: usize = 0;
    var negative = false;
    if (index < raw.len and (raw[index] == '+' or raw[index] == '-')) {
        negative = raw[index] == '-';
        index += 1;
    }
    var value: f64 = 0;
    var digits: usize = 0;
    while (index < raw.len) : (index += 1) {
        const byte = raw[index];
        if (byte == ',' or byte == '_') continue;
        if (byte == '.') break;
        value = value * 10 + @as(f64, @floatFromInt(byte - '0'));
        digits += 1;
    }
    if (index < raw.len and raw[index] == '.') {
        index += 1;
        var scale: f64 = 0.1;
        while (index < raw.len) : (index += 1) {
            const byte = raw[index];
            if (byte == '_') continue;
            value += @as(f64, @floatFromInt(byte - '0')) * scale;
            scale *= 0.1;
            digits += 1;
        }
    }
    if (digits == 0) return error.InvalidNumber;
    if (negative) value = -value;
    if (!math.isFinite(value)) return error.InvalidNumber;
    if (value < 0) return error.InvalidNumber;
    return value;
}

fn parseClassDef(st: *ParseState, rest: []const u8) !void {
    var cur: Cursor = .{ .src = rest };
    cur.skipWs();
    if (cur.pos >= cur.src.len or !isIdentStart(cur.src[cur.pos])) return error.InvalidSyntax;
    const start = cur.pos;
    cur.pos += 1;
    while (cur.pos < cur.src.len and isIdentChar(cur.src[cur.pos])) cur.pos += 1;
    const name = cur.src[start..cur.pos];
    cur.skipWs();
    const style_text = mem.trimEnd(u8, cur.src[cur.pos..], " \t;");
    const props = try parseStyleDecls(st.arena, style_text);
    try st.classes.append(st.arena, .{ .name = name, .props = props });
}

fn parseStyleDecls(arena: Allocator, text: []const u8) ![]const StyleProp {
    var props: std.ArrayList(StyleProp) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        if (i < text.len) {
            if (text[i] == '\\' and i + 1 < text.len and text[i + 1] == ',') {
                i += 1;
                continue;
            }
            if (text[i] != ',' and text[i] != ';') continue;
        }
        const decl = mem.trim(u8, text[start..i], " \t");
        if (decl.len > 0) try appendDeclaration(arena, &props, decl);
        start = i + 1;
    }
    return props.toOwnedSlice(arena);
}

fn appendDeclaration(
    arena: Allocator,
    props: *std.ArrayList(StyleProp),
    decl: []const u8,
) !void {
    const colon = mem.findScalar(u8, decl, ':') orelse return;
    const key = mem.trim(u8, decl[0..colon], " \t");
    if (key.len == 0) return;
    const raw_value = mem.trim(u8, decl[colon + 1 ..], " \t");
    const value = try unescapeComma(arena, raw_value);
    try props.append(arena, .{ .key = key, .value = value });
}

fn unescapeComma(arena: Allocator, raw: []const u8) ![]const u8 {
    if (mem.find(u8, raw, "\\,") == null) return raw;
    const out = try arena.alloc(u8, raw.len);
    var write: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len and raw[i + 1] == ',') {
            i += 1;
        }
        out[write] = raw[i];
        write += 1;
    }
    return out[0..write];
}

const StackEntry = struct {
    node: u32,
    indent: u32,
};

fn buildModel(arena: Allocator, st: *ParseState) !Model {
    var nodes: std.ArrayList(Node) = .empty;
    var child_lists: std.ArrayList(std.ArrayList(u32)) = .empty;
    var roots: std.ArrayList(u32) = .empty;
    var stack: std.ArrayList(StackEntry) = .empty;
    for (st.rows.items) |row| {
        while (stack.items.len > 0 and stack.items[stack.items.len - 1].indent >= row.indent) {
            stack.items.len -= 1;
        }
        const index: u32 = @intCast(nodes.items.len);
        var depth: u32 = 0;
        if (stack.items.len > 0) {
            const parent = stack.items[stack.items.len - 1];
            try child_lists.items[parent.node].append(arena, index);
            depth = nodes.items[parent.node].depth + 1;
        } else {
            try roots.append(arena, index);
        }
        try nodes.append(arena, .{
            .name = row.name,
            .kind = row.kind,
            .value = row.value,
            .depth = depth,
            .class_name = row.class_name,
        });
        try child_lists.append(arena, .empty);
        if (row.kind == .section) {
            try stack.append(arena, .{ .node = index, .indent = row.indent });
        }
    }
    for (nodes.items, 0..) |*node, index| {
        node.children = try child_lists.items[index].toOwnedSlice(arena);
    }
    try computeTotals(nodes.items);
    for (nodes.items) |*node| {
        if (node.class_name) |name| {
            for (st.classes.items) |class_def| {
                if (mem.eql(u8, class_def.name, name)) {
                    node.props = class_def.props;
                    break;
                }
            }
        }
    }
    return .{
        .title = st.title,
        .acc_title = st.acc_title,
        .acc_descr = st.acc_descr,
        .nodes = try nodes.toOwnedSlice(arena),
        .roots = try roots.toOwnedSlice(arena),
    };
}

fn computeTotals(nodes: []Node) !void {
    var i: usize = nodes.len;
    while (i > 0) {
        i -= 1;
        if (nodes[i].kind == .leaf) {
            nodes[i].total = nodes[i].value;
            continue;
        }
        var total: f64 = 0;
        for (nodes[i].children) |child| {
            if (!math.isFinite(nodes[child].total)) return error.InvalidNumber;
            total += nodes[child].total;
        }
        if (!math.isFinite(total)) return error.InvalidNumber;
        nodes[i].total = total;
    }
}

// ---------------------------------------------------------------------------
// Layout geometry

const NodeStyle = struct {
    fill: ?scene.Color = null,
    stroke: ?scene.Color = null,
    color: ?scene.Color = null,
    stroke_width: ?f32 = null,
    fill_opacity: ?f32 = null,
};

const RectF = struct {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
};

const Placement = struct {
    rects: []RectF,
    headed: []bool,
    header_h: []f32,
    series: []u32,
};

const DrawChoice = struct {
    drawn: bool = false,
    value_drawn: bool = false,
    label_size: f32 = 0,
    value_size: f32 = 0,
};

const Fit = struct {
    drawn: []bool,
    draw_value: []bool,
    label_size: []f32,
    value_size: []f32,
    legend: []u32,
    legend_texts: []const []const u8,
};

const Frame = struct {
    width: f32,
    height: f32,
    content_x: f32,
    content_y: f32,
    legend_x: f32,
    legend_y: f32,
    title_band: f32,
};

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    if (model.nodes.len == 0 or model.roots.len == 0) return error.NoNodes;
    for (model.nodes) |node| {
        if (!math.isFinite(node.value) or node.value < 0) return error.InvalidModel;
        if (!math.isFinite(node.total) or node.total < 0) return error.InvalidModel;
    }
    const styles = try arena.alloc(NodeStyle, model.nodes.len);
    for (model.nodes, 0..) |node, index| styles[index] = resolveNodeStyle(node);
    const placement = try placeBoxes(arena, model);
    const value_texts = try arena.alloc([]const u8, model.nodes.len);
    for (model.nodes, 0..) |node, index| {
        const value = if (node.kind == .leaf) node.value else node.total;
        value_texts[index] = try formatValue(arena, value);
    }
    const fit = try decideFits(arena, model, opts, placement, value_texts);
    return emitScene(arena, model, opts, placement, styles, value_texts, fit);
}

fn positive(rect: RectF) bool {
    return rect.w > 0 and rect.h > 0 and math.isFinite(rect.w) and math.isFinite(rect.h);
}

fn placeBoxes(arena: Allocator, model: Model) !Placement {
    const count = model.nodes.len;
    const rects = try arena.alloc(RectF, count);
    @memset(rects, .{ .x = 0, .y = 0, .w = 0, .h = 0 });
    const headed = try arena.alloc(bool, count);
    @memset(headed, false);
    const header_h = try arena.alloc(f32, count);
    @memset(header_h, 0);
    const series = try arena.alloc(u32, count);
    @memset(series, 0);
    const scratch = try arena.alloc(u32, count);
    var queue: std.ArrayList(u32) = .empty;

    var root_count: usize = 0;
    for (model.roots, 0..) |root, root_index| {
        if (model.nodes[root].total > 0) {
            scratch[root_count] = root;
            series[root] = @intCast(root_index);
            root_count += 1;
        }
    }
    sortByValue(scratch[0..root_count], &model);
    squarify(
        scratch[0..root_count],
        &model,
        .{ .x = 0, .y = 0, .w = canvas_w, .h = canvas_h },
        rects,
    );
    for (scratch[0..root_count]) |root| {
        if (positive(rects[root])) try queue.append(arena, root);
    }
    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        try placeChildren(
            arena,
            model,
            queue.items[head],
            &queue,
            scratch,
            rects,
            headed,
            header_h,
            series,
        );
    }
    return .{
        .rects = rects,
        .headed = headed,
        .header_h = header_h,
        .series = series,
    };
}

fn placeChildren(
    arena: Allocator,
    model: Model,
    parent: u32,
    queue: *std.ArrayList(u32),
    scratch: []u32,
    rects: []RectF,
    headed: []bool,
    header_h: []f32,
    series: []u32,
) !void {
    const children = model.nodes[parent].children;
    if (children.len == 0) return;
    const rect = rects[parent];
    if (!positive(rect)) return;
    const top: f64 = if (rect.h - header_height - side_inset >= 12)
        header_height
    else
        short_header;
    const is_headed = rect.w > @max(24.0, 2 * side_inset) and
        rect.h - top - side_inset >= 8;
    if (is_headed) {
        headed[parent] = true;
        header_h[parent] = @floatCast(top);
    }
    const inner: RectF = if (is_headed) .{
        .x = rect.x + side_inset,
        .y = rect.y + top,
        .w = rect.w - 2 * side_inset,
        .h = rect.h - top - side_inset,
    } else rect;
    if (!(inner.w > 0) or !(inner.h > 0)) return;
    var count: usize = 0;
    for (children) |child| {
        if (model.nodes[child].total > 0) {
            scratch[count] = child;
            series[child] = series[parent];
            count += 1;
        }
    }
    if (count == 0) return;
    sortByValue(scratch[0..count], &model);
    squarify(scratch[0..count], &model, inner, rects);
    for (scratch[0..count]) |child| {
        if (positive(rects[child])) try queue.append(arena, child);
    }
}

fn sortByValue(items: []u32, model: *const Model) void {
    mem.sort(u32, items, model, lessThanValue);
}

fn lessThanValue(model: *const Model, lhs: u32, rhs: u32) bool {
    const left = model.nodes[lhs].total;
    const right = model.nodes[rhs].total;
    if (left != right) return left > right;
    return lhs < rhs;
}

/// One squarified-treemap pass over `items` (already sorted by value
/// descending) into `bounds`, leaving each node's rectangle in `rects`.
fn squarify(items: []const u32, model: *const Model, bounds: RectF, rects: []RectF) void {
    if (items.len == 0) return;
    var total: f64 = 0;
    for (items) |index| total += model.nodes[index].total;
    if (!(total > 0) or !math.isFinite(total)) return;
    var x = bounds.x - gap / 2;
    var y = bounds.y - gap / 2;
    var w = bounds.w + gap;
    var h = bounds.h + gap;
    var rest = total;
    var from: usize = 0;
    while (from < items.len and w > 0 and h > 0 and rest > 0) {
        const scale = (w * h) / rest;
        if (!(scale > 0) or !math.isFinite(scale)) return;
        const side = @min(w, h);
        const first_total = model.nodes[items[from]].total;
        const largest = first_total * scale;
        var sum = largest;
        var raw_sum = first_total;
        var worst = rowWorst(side, largest, sum, largest);
        var to = from + 1;
        while (to < items.len) : (to += 1) {
            const total_next = model.nodes[items[to]].total;
            const smallest = total_next * scale;
            const next = sum + smallest;
            const ratio = rowWorst(side, largest, next, smallest);
            if (ratio > worst) break;
            worst = ratio;
            sum = next;
            raw_sum += total_next;
        }
        if (!placeRow(items[from..to], model, x, y, w, h, side, scale, sum, bounds, rects)) {
            break;
        }
        rest -= raw_sum;
        const thickness = sum / side;
        if (w >= h) {
            x += thickness;
            w -= thickness;
        } else {
            y += thickness;
            h -= thickness;
        }
        from = to;
    }
}

fn rowWorst(side: f64, largest: f64, sum: f64, smallest: f64) f64 {
    const a = side * side * largest / (sum * sum);
    const b = sum * sum / (side * side * smallest);
    return @max(a, b);
}

fn placeRow(
    row: []const u32,
    model: *const Model,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    side: f64,
    scale: f64,
    sum: f64,
    bounds: RectF,
    rects: []RectF,
) bool {
    const thickness = sum / side;
    if (!(thickness > 0) or !math.isFinite(thickness)) return false;
    var offset: f64 = 0;
    for (row, 0..) |index, position| {
        const value = model.nodes[index].total;
        const length = if (position == row.len - 1)
            side - offset
        else
            value * scale / thickness;
        const bx = if (w >= h) x else x + offset;
        const by = if (w >= h) y + offset else y;
        const bw = if (w >= h) thickness else length;
        const bh = if (w >= h) length else thickness;
        rects[index] = insetAndClamp(bx, by, bw, bh, bounds);
        offset += length;
    }
    return true;
}

fn insetAndClamp(
    bx: f64,
    by: f64,
    bw: f64,
    bh: f64,
    bounds: RectF,
) RectF {
    const need_gap = 2 * gap;
    const gx = if (bw > need_gap) gap / 2 else 0;
    const gy = if (bh > need_gap) gap / 2 else 0;
    const x0 = @max(bounds.x, @min(bounds.x + bounds.w, bx + gx));
    const y0 = @max(bounds.y, @min(bounds.y + bounds.h, by + gy));
    const x1 = @max(x0, @min(bounds.x + bounds.w, bx + bw - gx));
    const y1 = @max(y0, @min(bounds.y + bounds.h, by + bh - gy));
    return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

fn resolveNodeStyle(node: Node) NodeStyle {
    var style: NodeStyle = .{};
    for (node.props) |prop| {
        if (std.ascii.eqlIgnoreCase(prop.key, "fill")) {
            if (parseColor(prop.value)) |color| style.fill = color;
        } else if (std.ascii.eqlIgnoreCase(prop.key, "color")) {
            if (parseColor(prop.value)) |color| style.color = color;
        } else if (std.ascii.eqlIgnoreCase(prop.key, "stroke")) {
            if (parseColor(prop.value)) |color| style.stroke = color;
        } else if (std.ascii.eqlIgnoreCase(prop.key, "stroke-width")) {
            if (parseLength(prop.value)) |width| style.stroke_width = width;
        } else if (std.ascii.eqlIgnoreCase(prop.key, "fill-opacity")) {
            if (parseAlpha(prop.value)) |alpha| style.fill_opacity = alpha;
        }
    }
    return style;
}

fn parseLength(raw: []const u8) ?f32 {
    var text = mem.trim(u8, raw, " \t");
    if (text.len >= 2 and std.ascii.eqlIgnoreCase(text[text.len - 2 ..], "px")) {
        text = mem.trimEnd(u8, text[0 .. text.len - 2], " \t");
    }
    const value = std.fmt.parseFloat(f32, text) catch return null;
    if (!math.isFinite(value) or value < 0) return null;
    return value;
}

fn parseAlpha(raw: []const u8) ?f32 {
    const value = std.fmt.parseFloat(f32, mem.trim(u8, raw, " \t")) catch return null;
    if (!math.isFinite(value)) return null;
    return @max(0, @min(1, value));
}

// ---------------------------------------------------------------------------
// Label fitting and legend

fn decideFits(
    arena: Allocator,
    model: Model,
    opts: Options,
    placement: Placement,
    value_texts: []const []const u8,
) !Fit {
    const count = model.nodes.len;
    const drawn = try arena.alloc(bool, count);
    @memset(drawn, false);
    const draw_value = try arena.alloc(bool, count);
    @memset(draw_value, false);
    const label_size = try arena.alloc(f32, count);
    @memset(label_size, 0);
    const value_size = try arena.alloc(f32, count);
    @memset(value_size, 0);
    var legend: std.ArrayList(u32) = .empty;
    var legend_texts: std.ArrayList([]const u8) = .empty;
    for (model.nodes, 0..) |node, index| {
        const choice: DrawChoice = switch (node.kind) {
            .section => if (placement.headed[index] and positive(placement.rects[index]))
                chooseSection(
                    node,
                    placement.rects[index],
                    placement.header_h[index],
                    value_texts[index],
                    opts,
                )
            else
                .{},
            .leaf => if (positive(placement.rects[index]))
                chooseLeaf(node, placement.rects[index], value_texts[index], opts)
            else
                .{},
        };
        drawn[index] = choice.drawn;
        draw_value[index] = choice.value_drawn;
        label_size[index] = choice.label_size;
        value_size[index] = choice.value_size;
        if (!choice.drawn) {
            try legend.append(arena, @intCast(index));
            try legend_texts.append(arena, try legendLabel(arena, node, value_texts[index]));
        }
    }
    return .{
        .drawn = drawn,
        .draw_value = draw_value,
        .label_size = label_size,
        .value_size = value_size,
        .legend = try legend.toOwnedSlice(arena),
        .legend_texts = try legend_texts.toOwnedSlice(arena),
    };
}

fn chooseSection(
    node: Node,
    rect: RectF,
    header_h: f32,
    value_text: []const u8,
    opts: Options,
) DrawChoice {
    const avail_w: f32 = @floatCast(rect.w - 2 * side_inset - 4);
    if (avail_w <= 0) return .{};
    const th = opts.theme;
    var size = th.font_size * leaf_font_scale;
    const min_size = th.font_size * section_font_min_scale;
    while (size >= min_size) : (size -= 1) {
        const name_w = opts.measurer.width(node.name, size, .{ .bold = true });
        if (name_w <= avail_w and size * line_height <= header_h) {
            var choice: DrawChoice = .{ .drawn = true, .label_size = size };
            if (value_text.len > 0 and header_h >= 24) {
                const candidate = @max(min_size, size - 2);
                const value_w = opts.measurer.width(value_text, candidate, .{});
                if (name_w + value_w + 12 <= avail_w) {
                    choice.value_drawn = true;
                    choice.value_size = candidate;
                }
            }
            return choice;
        }
    }
    return .{};
}

fn chooseLeaf(
    node: Node,
    rect: RectF,
    value_text: []const u8,
    opts: Options,
) DrawChoice {
    const room_w: f32 = @floatCast(rect.w - 8);
    const room_h: f32 = @floatCast(rect.h - 4);
    if (room_w <= 0 or room_h <= 0) return .{};
    const th = opts.theme;
    var size = th.font_size * leaf_font_scale;
    const min_size = th.font_size * leaf_font_min_scale;
    while (size >= min_size) : (size -= 1) {
        const candidate = @max(min_size, @round(size * 0.8));
        const name_w = opts.measurer.width(node.name, size, .{});
        const value_w = opts.measurer.width(value_text, candidate, .{});
        const total_h = (size + candidate) * line_height;
        if (name_w <= room_w and value_w <= room_w and total_h <= room_h) {
            return .{
                .drawn = true,
                .value_drawn = true,
                .label_size = size,
                .value_size = candidate,
            };
        }
    }
    return .{};
}

fn legendLabel(arena: Allocator, node: Node, value_text: []const u8) ![]const u8 {
    if (node.kind == .section and node.total <= 0) return node.name;
    return arena.print("{s}: {s}", .{ node.name, value_text });
}

fn formatValue(arena: Allocator, value: f64) ![]const u8 {
    if (!math.isFinite(value)) return error.InvalidNumber;
    var buf: [512]u8 = undefined;
    const raw = mem.print(&buf, "{d}", .{value}) catch return error.InvalidNumber;
    const dot = mem.findScalar(u8, raw, '.') orelse raw.len;
    const int_part = raw[0..dot];
    const frac = raw[dot..];
    var negative = false;
    var digits = int_part;
    if (digits.len > 0 and digits[0] == '-') {
        negative = true;
        digits = digits[1..];
    }
    const commas = if (digits.len >= 3) (digits.len - 1) / 3 else 0;
    const out = try arena.alloc(u8, raw.len + commas);
    var write: usize = 0;
    if (negative) {
        out[write] = '-';
        write += 1;
    }
    for (digits, 0..) |byte, index| {
        if (index > 0 and (digits.len - index) % 3 == 0) {
            out[write] = ',';
            write += 1;
        }
        out[write] = byte;
        write += 1;
    }
    for (frac) |byte| {
        out[write] = byte;
        write += 1;
    }
    return out[0..write];
}

const LegendSize = struct {
    w: f32,
    h: f32,
};

fn measureLegend(fit: Fit, opts: Options) LegendSize {
    if (fit.legend.len == 0) return .{ .w = 0, .h = 0 };
    const font = opts.theme.font_size * legend_font_scale;
    var max_w: f32 = 0;
    for (fit.legend_texts) |text| {
        max_w = @max(max_w, opts.measurer.width(text, font, .{}));
    }
    const swatch = font * 0.85;
    const swatch_gap = font * 0.5;
    const row_h = font * 1.8;
    const rows: f32 = @floatFromInt(fit.legend.len);
    return .{
        .w = 4 + swatch + swatch_gap + max_w + 4,
        .h = 2 + rows * row_h + 2,
    };
}

// ---------------------------------------------------------------------------
// Scene emission

fn anyRect(model: Model, placement: Placement) bool {
    for (model.nodes, 0..) |_, index| {
        if (positive(placement.rects[index])) return true;
    }
    return false;
}

fn computeFrame(
    model: Model,
    legend: LegendSize,
    has_rects: bool,
    opts: Options,
) !Frame {
    const th = opts.theme;
    const pad: f64 = th.diagram_padding;
    const has_legend = legend.w > 0;
    const legend_w: f64 = legend.w;
    const legend_h: f64 = legend.h;
    const content_w: f64 = if (has_rects)
        canvas_w + (if (has_legend) @as(f64, legend_gap) + legend_w else 0)
    else
        legend_w;
    const content_h: f64 = if (has_rects) @max(canvas_h, legend_h) else legend_h;
    const title_size = th.font_size + title_size_delta;
    const title_w: f64 = if (model.title) |title|
        opts.measurer.width(title, title_size, .{ .bold = true })
    else
        0;
    const inner_w = @max(content_w, title_w);
    const title_band: f32 = if (model.title != null)
        title_size * th.label_line_height + title_gap
    else
        0;
    const width_f = @ceil(inner_w + 2 * pad);
    const height_f = @ceil(@as(f64, title_band) + content_h + 2 * pad);
    if (!math.isFinite(width_f) or !math.isFinite(height_f)) return error.InvalidGeometry;
    if (width_f <= 0 or height_f <= 0) return error.InvalidGeometry;
    const content_x = pad + (inner_w - content_w) / 2;
    const content_y = pad + @as(f64, title_band);
    const legend_x = if (has_rects) content_x + canvas_w + legend_gap else content_x;
    return .{
        .width = @floatCast(width_f),
        .height = @floatCast(height_f),
        .content_x = @floatCast(content_x),
        .content_y = @floatCast(content_y),
        .legend_x = @floatCast(legend_x),
        .legend_y = @floatCast(content_y),
        .title_band = title_band,
    };
}

fn sceneRect(rect: RectF, frame: Frame) scene.Rect {
    return .{
        .x = frame.content_x + @as(f32, @floatCast(rect.x)),
        .y = frame.content_y + @as(f32, @floatCast(rect.y)),
        .w = @floatCast(rect.w),
        .h = @floatCast(rect.h),
    };
}

fn emitScene(
    arena: Allocator,
    model: Model,
    opts: Options,
    placement: Placement,
    styles: []const NodeStyle,
    value_texts: []const []const u8,
    fit: Fit,
) !scene.Scene {
    const th = opts.theme;
    const has_rects = anyRect(model, placement);
    const legend = measureLegend(fit, opts);
    const frame = try computeFrame(model, legend, has_rects, opts);
    const total = countItems(model, placement, fit);
    const items = try arena.alloc(scene.Item, total);
    var index: usize = 0;
    if (model.title) |title| {
        const title_size = th.font_size + title_size_delta;
        items[index] = .{ .text = .{
            .pos = .{
                .x = frame.width / 2,
                .y = th.diagram_padding + (frame.title_band - title_gap) / 2,
            },
            .text = title,
            .size = title_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        index += 1;
    }
    emitSectionRects(items, &index, model, placement, styles, frame);
    emitLeafRects(items, &index, model, placement, styles, frame);
    emitSectionTexts(items, &index, model, placement, styles, fit, value_texts, frame, opts);
    emitLeafTexts(items, &index, model, placement, styles, fit, value_texts, frame, opts);
    emitLegend(items, &index, placement, styles, fit, frame, opts);
    assert(index == total);
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = frame.width, .h = frame.height },
        .items = items,
        .background = th.background,
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

fn countItems(model: Model, placement: Placement, fit: Fit) usize {
    var total: usize = if (model.title != null) 1 else 0;
    for (model.nodes, 0..) |node, index| {
        const placed = positive(placement.rects[index]);
        switch (node.kind) {
            .section => {
                if (placed and placement.headed[index]) total += 1;
                if (fit.drawn[index]) {
                    total += 1;
                    if (fit.draw_value[index]) total += 1;
                }
            },
            .leaf => {
                if (placed) total += 1;
                if (fit.drawn[index]) total += 2;
            },
        }
    }
    total += fit.legend.len * 2;
    return total;
}

fn sectionFill(style: NodeStyle, base: scene.Color) scene.Color {
    if (style.fill) |fill| return withAlpha(fill, style.fill_opacity orelse fill.a);
    return withAlpha(base, section_alpha);
}

fn leafFill(style: NodeStyle, base: scene.Color) scene.Color {
    if (style.fill) |fill| return withAlpha(fill, style.fill_opacity orelse fill.a);
    return withAlpha(base, leaf_alpha);
}

fn emitSectionRects(
    items: []scene.Item,
    index: *usize,
    model: Model,
    placement: Placement,
    styles: []const NodeStyle,
    frame: Frame,
) void {
    for (model.nodes, 0..) |node, i| {
        if (node.kind != .section or !placement.headed[i]) continue;
        if (!positive(placement.rects[i])) continue;
        const base = palette[placement.series[i] % palette.len];
        const style = styles[i];
        items[index.*] = .{ .rect = .{
            .rect = sceneRect(placement.rects[i], frame),
            .radius = 2,
            .paint = .{
                .fill = sectionFill(style, base),
                .stroke = style.stroke orelse base,
                .stroke_width = style.stroke_width orelse 1.0,
            },
        } };
        index.* += 1;
    }
}

fn emitLeafRects(
    items: []scene.Item,
    index: *usize,
    model: Model,
    placement: Placement,
    styles: []const NodeStyle,
    frame: Frame,
) void {
    for (model.nodes, 0..) |node, i| {
        if (node.kind != .leaf or !positive(placement.rects[i])) continue;
        const base = palette[placement.series[i] % palette.len];
        const style = styles[i];
        var paint: scene.Paint = .{ .fill = leafFill(style, base) };
        if (style.stroke) |stroke| {
            paint.stroke = stroke;
            paint.stroke_width = style.stroke_width orelse 1.0;
        }
        items[index.*] = .{ .rect = .{
            .rect = sceneRect(placement.rects[i], frame),
            .radius = 2,
            .paint = paint,
        } };
        index.* += 1;
    }
}

fn emitSectionTexts(
    items: []scene.Item,
    index: *usize,
    model: Model,
    placement: Placement,
    styles: []const NodeStyle,
    fit: Fit,
    value_texts: []const []const u8,
    frame: Frame,
    opts: Options,
) void {
    const th = opts.theme;
    for (model.nodes, 0..) |node, i| {
        if (node.kind != .section or !fit.drawn[i]) continue;
        const rect = sceneRect(placement.rects[i], frame);
        const base = palette[placement.series[i] % palette.len];
        const style = styles[i];
        const fill = sectionFill(style, base);
        const ink = style.color orelse
            (if (style.fill != null) inkOn(fill, th.text_color) else th.text_color);
        const y = rect.y + placement.header_h[i] / 2;
        const side: f32 = @floatCast(side_inset);
        items[index.*] = .{ .text = .{
            .pos = .{ .x = rect.x + side + 2, .y = y },
            .text = node.name,
            .size = fit.label_size[i],
            .anchor = .start,
            .baseline = .middle,
            .weight = .bold,
            .color = ink,
        } };
        index.* += 1;
        if (fit.draw_value[i]) {
            items[index.*] = .{ .text = .{
                .pos = .{ .x = rect.x + rect.w - side - 2, .y = y },
                .text = value_texts[i],
                .size = fit.value_size[i],
                .anchor = .end,
                .baseline = .middle,
                .color = ink,
            } };
            index.* += 1;
        }
    }
}

fn emitLeafTexts(
    items: []scene.Item,
    index: *usize,
    model: Model,
    placement: Placement,
    styles: []const NodeStyle,
    fit: Fit,
    value_texts: []const []const u8,
    frame: Frame,
    opts: Options,
) void {
    const th = opts.theme;
    for (model.nodes, 0..) |node, i| {
        if (node.kind != .leaf or !fit.drawn[i]) continue;
        const rect = sceneRect(placement.rects[i], frame);
        const base = palette[placement.series[i] % palette.len];
        const style = styles[i];
        const ink = style.color orelse inkOn(leafFill(style, base), th.text_color);
        const name_size = fit.label_size[i];
        const val_size = fit.value_size[i];
        const total_h = (name_size + val_size) * line_height;
        const top = rect.y + (rect.h - total_h) / 2;
        const cx = rect.x + rect.w / 2;
        items[index.*] = .{ .text = .{
            .pos = .{ .x = cx, .y = top + name_size * line_height / 2 },
            .text = node.name,
            .size = name_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = ink,
        } };
        index.* += 1;
        items[index.*] = .{ .text = .{
            .pos = .{
                .x = cx,
                .y = top + name_size * line_height + val_size * line_height / 2,
            },
            .text = value_texts[i],
            .size = val_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = ink,
        } };
        index.* += 1;
    }
}

fn emitLegend(
    items: []scene.Item,
    index: *usize,
    placement: Placement,
    styles: []const NodeStyle,
    fit: Fit,
    frame: Frame,
    opts: Options,
) void {
    const th = opts.theme;
    const font = th.font_size * legend_font_scale;
    const swatch = font * 0.85;
    const swatch_gap = font * 0.5;
    const row_h = font * 1.8;
    for (fit.legend, fit.legend_texts, 0..) |node_index, text, row| {
        const y = frame.legend_y + 2 + @as(f32, @floatFromInt(row)) * row_h;
        const base = palette[placement.series[node_index] % palette.len];
        const style = styles[node_index];
        const color = if (style.fill) |fill|
            withAlpha(fill, style.fill_opacity orelse fill.a)
        else
            withAlpha(base, leaf_alpha);
        var paint: scene.Paint = .{ .fill = color };
        if (style.stroke) |stroke| {
            paint.stroke = stroke;
            paint.stroke_width = style.stroke_width orelse 1.0;
        }
        items[index.*] = .{ .rect = .{
            .rect = .{
                .x = frame.legend_x + 4,
                .y = y + (row_h - swatch) / 2,
                .w = swatch,
                .h = swatch,
            },
            .radius = 2,
            .paint = paint,
        } };
        index.* += 1;
        items[index.*] = .{ .text = .{
            .pos = .{ .x = frame.legend_x + 4 + swatch + swatch_gap, .y = y + row_h / 2 },
            .text = text,
            .size = font,
            .anchor = .start,
            .baseline = .middle,
            .color = style.color orelse th.text_color,
        } };
        index.* += 1;
    }
}

// ---------------------------------------------------------------------------
// Style color parsing

fn hex(rgb: u24) scene.Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
        .a = 1.0,
    };
}

fn withAlpha(color: scene.Color, alpha: f32) scene.Color {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = alpha };
}

fn inkOn(background: scene.Color, fallback: scene.Color) scene.Color {
    const alpha = background.a;
    const r = (@as(f32, @floatFromInt(background.r)) * alpha + 255.0 * (1 - alpha)) / 255.0;
    const g = (@as(f32, @floatFromInt(background.g)) * alpha + 255.0 * (1 - alpha)) / 255.0;
    const b = (@as(f32, @floatFromInt(background.b)) * alpha + 255.0 * (1 - alpha)) / 255.0;
    const luminance = 0.299 * r + 0.587 * g + 0.114 * b;
    if (luminance < 0.45) return .{ .r = 0xFF, .g = 0xFF, .b = 0xFF, .a = 1.0 };
    return fallback;
}

fn parseColor(raw: []const u8) ?scene.Color {
    const text = mem.trim(u8, raw, " \t");
    if (text.len == 0) return null;
    if (text[0] == '#') return parseHexColor(text);
    if (startsWithIgnoreCase(text, "rgb(") or startsWithIgnoreCase(text, "rgba(")) {
        return parseFunctionColor(text);
    }
    return namedColor(text);
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    return haystack.len >= prefix.len and std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn parseHexColor(text: []const u8) ?scene.Color {
    const digits = text[1..];
    if (digits.len != 3 and digits.len != 4 and digits.len != 6 and digits.len != 8) return null;
    var values: [4]u8 = .{ 0, 0, 0, 0xFF };
    if (digits.len <= 4) {
        var index: usize = 0;
        while (index < digits.len) : (index += 1) {
            const nibble = hexDigit(digits[index]) orelse return null;
            values[index] = nibble * 17;
        }
    } else {
        var index: usize = 0;
        while (index < digits.len / 2) : (index += 1) {
            const high = hexDigit(digits[index * 2]) orelse return null;
            const low = hexDigit(digits[index * 2 + 1]) orelse return null;
            values[index] = high * 16 + low;
        }
    }
    return .{
        .r = values[0],
        .g = values[1],
        .b = values[2],
        .a = @as(f32, @floatFromInt(values[3])) / 255.0,
    };
}

fn hexDigit(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

fn parseFunctionColor(text: []const u8) ?scene.Color {
    const open = mem.findScalar(u8, text, '(') orelse return null;
    const close = mem.findScalarPos(u8, text, open, ')') orelse return null;
    const body = text[open + 1 .. close];
    var parts: [4]f64 = .{ 0, 0, 0, 1 };
    var count: usize = 0;
    var start: usize = 0;
    var index: usize = 0;
    while (index <= body.len) : (index += 1) {
        if (index != body.len and body[index] != ',') continue;
        if (count >= parts.len) return null;
        const piece = mem.trim(u8, body[start..index], " \t");
        parts[count] = std.fmt.parseFloat(f64, piece) catch return null;
        if (!math.isFinite(parts[count])) return null;
        count += 1;
        start = index + 1;
    }
    if (count != 3 and count != 4) return null;
    return .{
        .r = @intFromFloat(@max(0, @min(255, @round(parts[0])))),
        .g = @intFromFloat(@max(0, @min(255, @round(parts[1])))),
        .b = @intFromFloat(@max(0, @min(255, @round(parts[2])))),
        .a = @floatCast(@max(0, @min(1, parts[3]))),
    };
}

const NamedColor = struct {
    name: []const u8,
    value: u24,
};

const named_colors = [_]NamedColor{
    .{ .name = "black", .value = 0x000000 },
    .{ .name = "white", .value = 0xFFFFFF },
    .{ .name = "red", .value = 0xFF0000 },
    .{ .name = "green", .value = 0x008000 },
    .{ .name = "blue", .value = 0x0000FF },
    .{ .name = "yellow", .value = 0xFFFF00 },
    .{ .name = "orange", .value = 0xFFA500 },
    .{ .name = "purple", .value = 0x800080 },
    .{ .name = "gray", .value = 0x808080 },
    .{ .name = "grey", .value = 0x808080 },
    .{ .name = "gold", .value = 0xFFD700 },
    .{ .name = "pink", .value = 0xFFC0CB },
    .{ .name = "cyan", .value = 0x00FFFF },
    .{ .name = "lime", .value = 0x00FF00 },
    .{ .name = "navy", .value = 0x000080 },
    .{ .name = "teal", .value = 0x008080 },
    .{ .name = "silver", .value = 0xC0C0C0 },
    .{ .name = "maroon", .value = 0x800000 },
    .{ .name = "olive", .value = 0x808000 },
    .{ .name = "brown", .value = 0xA52A2A },
};

fn namedColor(text: []const u8) ?scene.Color {
    for (named_colors) |entry| {
        if (std.ascii.eqlIgnoreCase(text, entry.name)) return hex(entry.value);
    }
    return null;
}

// ---------------------------------------------------------------------------
// Entry point

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

// ---------------------------------------------------------------------------
// Tests

const docs_treemap_0 = "treemap-beta\n\"Category A\"\n    \"Item A1\": 10\n" ++
    "    \"Item A2\": 20\n\"Category B\"\n    \"Item B1\": 15\n    \"Item B2\": 25\n";

const docs_treemap_1 = "treemap-beta\n\"Products\"\n    \"Electronics\"\n" ++
    "        \"Phones\": 50\n        \"Computers\": 30\n        \"Accessories\": 20\n" ++
    "    \"Clothing\"\n        \"Men's\": 40\n        \"Women's\": 40\n";

const docs_treemap_2 = "treemap-beta\n\"Section 1\"\n    \"Leaf 1.1\": 12\n" ++
    "    \"Section 1.2\":::class1\n      \"Leaf 1.2.1\": 12\n\"Section 2\"\n" ++
    "    \"Leaf 2.1\": 20:::class1\n    \"Leaf 2.2\": 25\n    \"Leaf 2.3\": 12\n\n" ++
    "classDef class1 fill:red,color:blue,stroke:#FFD600;\n";

const docs_treemap_3 = "treemap-beta\n\"Main\"\n    \"A\": 20\n    \"B\":::important\n" ++
    "        \"B1\": 10\n        \"B2\": 15\n    \"C\": 5\n\n" ++
    "classDef important fill:#f96,stroke:#333,stroke-width:2px;\n";

const docs_treemap_4 = "---\nconfig:\n    theme: 'forest'\n---\ntreemap-beta\n" ++
    "\"Category A\"\n    \"Item A1\": 10\n    \"Item A2\": 20\n\"Category B\"\n" ++
    "    \"Item B1\": 15\n    \"Item B2\": 25\n";

const docs_treemap_5 = "---\nconfig:\n  treemap:\n    diagramPadding: 200\n---\n" ++
    "treemap-beta\n\"Category A\"\n    \"Item A1\": 10\n    \"Item A2\": 20\n" ++
    "\"Category B\"\n    \"Item B1\": 15\n    \"Item B2\": 25\n";

const docs_treemap_6 = "---\nconfig:\n  treemap:\n    valueFormat: '$0,0'\n---\n" ++
    "treemap-beta\n\"Budget\"\n    \"Operations\"\n" ++
    "        \"Salaries\": 700000\n        \"Equipment\": 200000\n" ++
    "        \"Supplies\": 100000\n    \"Marketing\"\n" ++
    "        \"Advertising\": 400000\n        \"Events\": 100000\n";

const docs_treemap_7 = "---\nconfig:\n  treemap:\n    valueFormat: '$.1%'\n---\n" ++
    "treemap-beta\n\"Market Share\"\n    \"Company A\": 0.35\n    \"Company B\": 0.25\n" ++
    "    \"Company C\": 0.15\n    \"Others\": 0.25\n";

const docs_all = [_][]const u8{
    docs_treemap_0,
    docs_treemap_1,
    docs_treemap_2,
    docs_treemap_3,
    docs_treemap_4,
    docs_treemap_5,
    docs_treemap_6,
    docs_treemap_7,
};

fn stripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---\n")) return source;
    const rest = source[4..];
    const close = mem.find(u8, rest, "\n---\n") orelse return source;
    return rest[close + "\n---\n".len ..];
}

fn testArena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

fn renderSvg(arena: Allocator, source: []const u8, opts: Options, buffer: []u8) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var writer: Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    return writer.buffered();
}

test "parse builds the hierarchy and totals" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "treemap-beta\n" ++
        "title My map\n" ++
        "\"Products\"\n" ++
        "    \"Electronics\"\n" ++
        "        \"Phones\": 50\n" ++
        "        \"Computers\": 30\n" ++
        "        \"Accessories\": 20\n" ++
        "    \"Clothing\"\n" ++
        "        \"Men's\": 40\n" ++
        "        \"Women's\": 40\n";
    const model = try parse(arena, source);
    try testing.expectEqualStrings("My map", model.title.?);
    try testing.expectEqual(@as(usize, 1), model.roots.len);
    const products = model.nodes[model.roots[0]];
    try testing.expectEqualStrings("Products", products.name);
    try testing.expectEqual(NodeKind.section, products.kind);
    try testing.expectEqual(@as(f64, 180), products.total);
    try testing.expectEqual(@as(usize, 2), products.children.len);
    const electronics = model.nodes[products.children[0]];
    try testing.expectEqualStrings("Electronics", electronics.name);
    try testing.expectEqual(@as(f64, 100), electronics.total);
    try testing.expectEqual(@as(usize, 3), electronics.children.len);
    const clothing = model.nodes[products.children[1]];
    try testing.expectEqualStrings("Clothing", clothing.name);
    try testing.expectEqual(@as(f64, 80), clothing.total);
    try testing.expectEqualStrings("Phones", model.nodes[electronics.children[0]].name);
    try testing.expectEqual(@as(f64, 50), model.nodes[electronics.children[0]].value);
    try testing.expectEqual(@as(u32, 2), model.nodes[electronics.children[0]].depth);
}

test "parse class selectors, classDef, commas, and comments" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "%% comment\n" ++
        "treemap-beta %% trailing\n" ++
        "accTitle: Budget map\n" ++
        "accDescr: A small map\n" ++
        "\"Root\"\n" ++
        "    \"With class\":::hot\n" ++
        "        \"Leaf\": 1,000.5\n" ++
        "    \"Other\" : 2\n" ++
        "\n" ++
        "classDef hot fill:#102030, stroke:#ff0000, stroke-width: 2px, color: white;\n";
    const model = try parse(arena, source);
    try testing.expectEqualStrings("Budget map", model.acc_title.?);
    try testing.expectEqualStrings("A small map", model.acc_descr.?);
    const root = model.nodes[model.roots[0]];
    const with_class = model.nodes[root.children[0]];
    try testing.expectEqualStrings("hot", with_class.class_name.?);
    try testing.expectEqual(@as(usize, 4), with_class.props.len);
    try testing.expectEqualStrings("fill", with_class.props[0].key);
    try testing.expectEqualStrings("#102030", with_class.props[0].value);
    try testing.expectEqual(@as(f64, 1000.5), model.nodes[with_class.children[0]].value);
    try testing.expectEqual(@as(f64, 2), model.nodes[root.children[1]].value);
    try testing.expectEqual(@as(f64, 1002.5), root.total);
}

test "parse errors are clean" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try testing.expectError(error.NoNodes, parse(arena, "treemap-beta\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "treemap-beta\nplain\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "treemap-beta\n\"open\n"));
    try testing.expectError(error.InvalidNumber, parse(arena, "treemap-beta\n\"A\": abc\n"));
    try testing.expectError(error.InvalidNumber, parse(arena, "treemap-beta\n\"A\": -5\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "treemap-beta\n\"A\": 5 junk\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "treemap-beta\nclassDef\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "treemap-beta\n\"A\":::\n"));
}

test "squarified areas follow leaf sums" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const sc = try renderScene(arena, docs_treemap_0, .{});
    // The two root sections are the first two rect items: 30 vs 40.
    var widths: [2]f32 = undefined;
    var heights: [2]f32 = undefined;
    var found: usize = 0;
    for (sc.items) |item| {
        if (item == .rect) {
            widths[found] = item.rect.rect.w;
            heights[found] = item.rect.rect.h;
            found += 1;
        }
        if (found == 2) break;
    }
    try testing.expectEqual(@as(usize, 2), found);
    try testing.expectApproxEqAbs(@as(f32, 400), heights[0], 0.5);
    try testing.expectApproxEqAbs(@as(f32, 400), heights[1], 0.5);
    const ratio = widths[0] / widths[1];
    try testing.expectApproxEqAbs(@as(f32, 30.0 / 40.0), ratio, 0.02);
}

test "all docs examples render deterministically with labels" {
    const expected = [_][]const []const u8{
        &.{
            "Category A", "Category B", "Item A1", "Item A2",
            "Item B1",    "Item B2",    "10",      "20",
            "15",         "25",
        },
        &.{
            "Products",  "Electronics", "Clothing",   "Phones",
            "Computers", "Accessories", "Men&apos;s", "Women&apos;s",
            "50",        "40",
        },
        &.{
            "Section 1", "Leaf 1.1", "Section 1.2", "Leaf 1.2.1",
            "Section 2", "Leaf 2.1", "Leaf 2.2",    "Leaf 2.3",
            "#ff0000",   "#0000ff",  "#ffd600",
        },
        &.{ "Main", "A", "B", "B1", "B2", "C", "#ff9966", "#333333", "10", "15", "5" },
        &.{ "Category A", "Item B2" },
        &.{ "Category B", "Item A1" },
        &.{
            "Budget",   "Operations", "Salaries",    "Equipment",
            "Supplies", "Marketing",  "Advertising", "Events",
            "700,000",  "400,000",    "100,000",
        },
        &.{
            "Market Share", "Company A", "Company B", "Company C",
            "Others",       "0.35",      "0.25",      "0.15",
        },
    };
    for (docs_all, expected) |source, needles| {
        var state = testArena();
        defer state.deinit();
        const arena = state.allocator();
        var buffer: [64 * 1024]u8 = undefined;
        const svg = try renderSvg(arena, stripFrontmatter(source), .{}, &buffer);
        try testing.expectStringStartsWith(svg, "<svg ");
        try testing.expectStringEndsWith(svg, "</g></svg>");
        try testing.expect(mem.find(u8, svg, "NaN") == null);
        try testing.expect(mem.find(u8, svg, "inf") == null);
        for (needles) |needle| {
            if (mem.find(u8, svg, needle) == null) {
                print("missing '{s}' in:\n{s}\n", .{ needle, svg });
                return error.TestUnexpectedResult;
            }
        }
        var again: [64 * 1024]u8 = undefined;
        const second = try renderSvg(arena, stripFrontmatter(source), .{}, &again);
        try testing.expectEqualStrings(svg, second);
    }
}

test "docs corpus has eight examples that all parse" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const data = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/treemap-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{});
    const items = parsed.array.items;
    try testing.expectEqual(@as(usize, 8), items.len);
    for (items) |item| {
        const model = try parse(arena, stripFrontmatter(item.string));
        try testing.expect(model.nodes.len >= 1);
    }
}

fn checkFiniteItems(sc: scene.Scene) !void {
    const box = sc.view_box;
    try testing.expect(box.isFinite());
    try testing.expect(box.w > 0);
    try testing.expect(box.h > 0);
    for (sc.items) |item| {
        switch (item) {
            .rect => |rect| {
                try testing.expect(rect.rect.isFinite());
                try testing.expect(rect.rect.w >= 0);
                try testing.expect(rect.rect.h >= 0);
                try testing.expect(rect.rect.x >= box.x);
                try testing.expect(rect.rect.y >= box.y);
                try testing.expect(rect.rect.x + rect.rect.w <= box.x + box.w + 0.01);
                try testing.expect(rect.rect.y + rect.rect.h <= box.y + box.h + 0.01);
            },
            .text => |text| {
                try testing.expect(text.pos.isFinite());
                try testing.expect(text.pos.x >= box.x);
                try testing.expect(text.pos.x <= box.x + box.w);
                try testing.expect(text.pos.y >= box.y);
                try testing.expect(text.pos.y <= box.y + box.h);
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "geometry stays inside the view box" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    for (docs_all) |source| {
        const sc = try renderScene(arena, stripFrontmatter(source), .{});
        try checkFiniteItems(sc);
    }
    const empty_section = "treemap-beta\n\"Empty\"\n\"Lonely\": 0\n";
    try checkFiniteItems(try renderScene(arena, empty_section, .{}));
}

test "title and accessors reach the scene" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var buffer: [8192]u8 = undefined;
    const source = "treemap-beta\ntitle My map\naccTitle: Accessible\n" ++
        "accDescr: Long description\n\"Only\": 5\n";
    const svg = try renderSvg(arena, source, .{}, &buffer);
    try testing.expect(mem.find(u8, svg, "<title>Accessible</title>") != null);
    try testing.expect(mem.find(u8, svg, "<desc>Long description</desc>") != null);
    try testing.expect(mem.find(u8, svg, ">My map</text>") != null);
}

test "comma leaf separator and root leaf parse" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const model = try parse(arena, "treemap-beta\n\"Root\"\n    \"Leaf\", 4\n\"Lone\": 1.5\n");
    try testing.expectEqual(@as(usize, 2), model.roots.len);
    try testing.expectEqual(NodeKind.leaf, model.nodes[model.roots[1]].kind);
    try testing.expectEqual(@as(f64, 1.5), model.nodes[model.roots[1]].value);
    try testing.expectEqual(@as(f64, 4), model.nodes[model.nodes[0].children[0]].value);
}

test "tiny items fall back to the legend and keep every label" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "treemap-beta\n\"Root\"\n");
    for (0..40) |index| {
        try source.print(arena, "    \"Tiny {d}\": {d}\n", .{ index, index + 1 });
    }
    try source.appendSlice(arena, "    \"Dust\": 0.001\n");
    var buffer: [128 * 1024]u8 = undefined;
    const svg = try renderSvg(arena, source.items, .{}, &buffer);
    try testing.expect(mem.find(u8, svg, "Tiny 0") != null);
    try testing.expect(mem.find(u8, svg, "Dust: 0.001") != null);
    for (0..40) |index| {
        var needle_buf: [32]u8 = undefined;
        const needle = try mem.print(&needle_buf, "Tiny {d}", .{index});
        try testing.expect(mem.find(u8, svg, needle) != null);
    }
    const sc = try renderScene(arena, source.items, .{});
    try checkFiniteItems(sc);
}

test "class styles drive fills, strokes, and text colors" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "treemap-beta\n\"Root\"\n    \"Leaf\": 10:::dark\n" ++
        "classDef dark fill:#102030,color:white,stroke:#ff0000,stroke-width:2px;\n";
    var buffer: [32 * 1024]u8 = undefined;
    const svg = try renderSvg(arena, source, .{}, &buffer);
    try testing.expect(mem.find(u8, svg, "fill=\"#102030\"") != null);
    try testing.expect(mem.find(u8, svg, "stroke=\"#ff0000\"") != null);
    try testing.expect(mem.find(u8, svg, "stroke-width=\"2\"") != null);
    try testing.expect(mem.find(u8, svg, "fill=\"#ffffff\"") != null);
}

test "generated hundred-item treemap renders" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "treemap-beta\n\"Root\"\n");
    for (0..10) |group| {
        try source.print(arena, "    \"Group {d}\"\n", .{group});
        for (0..10) |item| {
            try source.print(
                arena,
                "        \"Item {d}-{d}\": {d}\n",
                .{ group, item, (group + 1) * 7 + item * 3 + 1 },
            );
        }
    }
    const sc = try renderScene(arena, source.items, .{});
    try checkFiniteItems(sc);
}
