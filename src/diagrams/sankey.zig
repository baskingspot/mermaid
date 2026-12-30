//! Sankey diagram: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0` (`sankey` or `sankey-beta` header, then CSV
//! rows `source,target,value`). Fields follow RFC 4180 as the upstream Jison
//! lexer does: quoted fields may hold commas, newlines, and `""`-escaped
//! quotes; unquoted fields are trimmed; blank lines are ignored. Values must
//! be finite and non-negative; a zero value keeps the row and renders a
//! minimum-height node. Frontmatter `sankey` options (`showValues`,
//! `nodeWidth`, `nodePadding`, `nodeColors`, `labelStyle`) are stripped by
//! `preprocess.zig` and not read here, so nodes show their name and rounded
//! total flow (Mermaid's default `showValues: true`).
//!
//! The model is arena-owned: node names borrow `text` or decoded copies in
//! `arena`. Keep both alive while the model or a scene built from it is used.
//! Layout allocates its scene arrays in the same arena.
//!
//! Layout: columns are longest-path depths from the sources; cycles are broken
//! deterministically by forcing the lowest-index unplaced node in Kahn's
//! algorithm, so a back edge simply flows right-to-left. Node heights are
//! proportional to total flow with a minimum height, columns are placed to fit
//! a 600x400 chart, and six barycenter sweeps reduce crossings. Links are
//! cubic Bezier bands (thickness proportional to flow, low opacity) drawn
//! behind the node bars; node labels sit toward the chart center. The final
//! viewBox is the tight union of the chart and its labels plus diagram padding.
//!
//! Divergences from upstream Mermaid: cycles render through the deterministic
//! fallback rather than erroring; values are parsed strictly (JS `parseFloat`
//! prefixes such as `50%` become `error.InvalidNumber`); UTF-8 fields are
//! accepted beyond ASCII TEXTDATA; body `title`/`accTitle`/`accDescr` lines are
//! read as metadata because the pipeline strips frontmatter first; and link
//! bands carry no `<title>` tooltip because `scene.Item` has no tooltip field.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const options_mod = @import("../options.zig");
const Options = options_mod.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");

/// Mermaid's default sankey palette: d3's `schemeCategory10`.
const palette = [_]scene.Color{
    hex(0x4e79a7),
    hex(0xf28e2c),
    hex(0xe15759),
    hex(0x76b7b2),
    hex(0x59a14f),
    hex(0xedc949),
    hex(0xaf7aa1),
    hex(0xff9da7),
    hex(0x9c755f),
    hex(0xbab0ab),
};

const base_chart_width: f64 = 600.0;
const base_chart_height: f64 = 400.0;
const node_width: f64 = 10.0;
const node_padding: f64 = 12.0;
const min_node_height: f64 = 2.0;
const label_gap: f64 = 6.0;
const label_base_ratio: f64 = 0.875;
const label_min_ratio: f64 = 0.625;
const label_room: f64 = 1.8;
const label_half_factor: f64 = 0.75;
const link_opacity: f32 = 0.4;
const min_link_thickness: f64 = 1.0;
const barycenter_passes: u32 = 6;
const title_size_delta: f32 = 2.0;
const title_gap: f64 = 6.0;

fn hex(rgb: u24) scene.Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
        .a = 1.0,
    };
}

pub const Node = struct {
    name: []const u8,
};

pub const Link = struct {
    source: u32,
    target: u32,
    value: f64,
};

pub const Model = struct {
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    nodes: []const Node,
    links: []const Link,

    pub const empty: Model = .{
        .title = null,
        .acc_title = null,
        .acc_descr = null,
        .nodes = &.{},
        .links = &.{},
    };
};

const ParsedField = struct {
    slice: []const u8,
    next: usize,
};

const ParsedRow = struct {
    source: []const u8,
    target: []const u8,
    value: f64,
    next: usize,
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var model: Model = .empty;
    const trimmed = mem.trimStart(u8, text, " \t\r\n");
    const header_end = mem.findScalar(u8, trimmed, '\n') orelse trimmed.len;
    const header = mem.trim(u8, trimmed[0..header_end], " \t\r");
    if (!std.ascii.eqlIgnoreCase(header, "sankey") and
        !std.ascii.eqlIgnoreCase(header, "sankey-beta")) return error.InvalidSyntax;
    var cursor: usize = if (header_end < trimmed.len) header_end + 1 else trimmed.len;

    var nodes: std.ArrayList(Node) = .empty;
    var links: std.ArrayList(Link) = .empty;
    var lookup: std.StringHashMapUnmanaged(u32) = .empty;

    while (true) {
        cursor = skipIgnorableLines(trimmed, cursor);
        if (cursor >= trimmed.len) break;
        if (parseMetaLine(trimmed, cursor, &model)) |next| {
            cursor = next;
            continue;
        }
        const row = try parseRow(arena, trimmed, cursor);
        cursor = row.next;
        const source = try internNode(arena, &lookup, &nodes, row.source);
        const target = try internNode(arena, &lookup, &nodes, row.target);
        try links.append(arena, .{ .source = source, .target = target, .value = row.value });
    }
    if (links.items.len == 0) return error.NoLinks;
    if (links.items.len > math.maxInt(u32)) return error.TooManyLinks;
    model.nodes = try nodes.toOwnedSlice(arena);
    model.links = try links.toOwnedSlice(arena);
    return model;
}

fn internNode(
    arena: Allocator,
    lookup: *std.StringHashMapUnmanaged(u32),
    nodes: *std.ArrayList(Node),
    name: []const u8,
) !u32 {
    const gop = try lookup.getOrPut(arena, name);
    if (gop.found_existing) return gop.value_ptr.*;
    if (nodes.items.len >= math.maxInt(u32)) return error.TooManyNodes;
    const index: u32 = @intCast(nodes.items.len);
    try nodes.append(arena, .{ .name = name });
    gop.value_ptr.* = index;
    return index;
}

/// Skips lines that hold only spaces and tabs, and full-line `%%` comments
/// (which `preprocess.zig` removes before render, but direct callers may not).
/// Quoted fields may span lines; this only runs at record boundaries, so their
/// newlines stay inside fields.
fn skipIgnorableLines(text: []const u8, start: usize) usize {
    var cursor = start;
    while (cursor < text.len) {
        const end = mem.findScalarPos(u8, text, cursor, '\n') orelse text.len;
        const line = mem.trim(u8, text[cursor..end], " \t\r");
        const comment = mem.startsWith(u8, line, "%%");
        if (line.len > 0 and !comment) break;
        cursor = if (end < text.len) end + 1 else text.len;
    }
    return cursor;
}

fn lineEnd(text: []const u8, start: usize) usize {
    const end = mem.findScalarPos(u8, text, start, '\n') orelse text.len;
    return if (end > start and text[end - 1] == '\r') end - 1 else end;
}

fn nextLine(text: []const u8, start: usize) usize {
    const end = mem.findScalarPos(u8, text, start, '\n') orelse text.len;
    return if (end < text.len) end + 1 else text.len;
}

/// Accepts Mermaid's body accessibility and title lines so a stripped
/// frontmatter title still has a home: `title <text>`, `accTitle: <text>`,
/// and `accDescr: <text>`. Upstream's sankey grammar has no such productions;
/// a line with a comma is always a CSV row, and a CSV row whose source starts
/// with one of these words still wins because the keyword needs a boundary or
/// colon.
fn parseMetaLine(text: []const u8, start: usize, model: *Model) ?usize {
    const line = mem.trim(u8, text[start..lineEnd(text, start)], " \t\r");
    if (mem.findScalar(u8, line, ',') != null) return null;
    if (keywordValue(line, "title")) |value| {
        model.title = if (value.len > 0) value else null;
        return nextLine(text, start);
    }
    if (colonValue(line, "accTitle")) |value| {
        model.acc_title = if (value.len > 0) value else null;
        return nextLine(text, start);
    }
    if (colonValue(line, "accDescr")) |value| {
        model.acc_descr = if (value.len > 0) value else null;
        return nextLine(text, start);
    }
    return null;
}

fn keywordValue(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    if (line.len == word.len) return "";
    const next = line[word.len];
    if (next != ' ' and next != '\t') return null;
    return mem.trim(u8, line[word.len..], " \t");
}

fn colonValue(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    const rest = mem.trimStart(u8, line[word.len..], " \t");
    if (rest.len == 0 or rest[0] != ':') return null;
    return mem.trim(u8, rest[1..], " \t");
}

fn parseRow(arena: Allocator, text: []const u8, start: usize) !ParsedRow {
    const first = try parseField(arena, text, start);
    if (first.next >= text.len or text[first.next] != ',') return error.InvalidSyntax;
    const second = try parseField(arena, text, first.next + 1);
    if (second.next >= text.len or text[second.next] != ',') return error.InvalidSyntax;
    const third = try parseField(arena, text, second.next + 1);
    var pos = skipHorizontal(text, third.next);
    if (pos < text.len and text[pos] == '\r') pos += 1;
    if (pos < text.len and text[pos] == '\n') {
        pos += 1;
    } else if (pos != text.len) {
        return error.InvalidSyntax;
    }
    const value = try parseValue(third.slice);
    return .{
        .source = first.slice,
        .target = second.slice,
        .value = value,
        .next = pos,
    };
}

fn skipHorizontal(text: []const u8, start: usize) usize {
    var cursor = start;
    while (cursor < text.len and (text[cursor] == ' ' or text[cursor] == '\t')) cursor += 1;
    return cursor;
}

fn parseField(arena: Allocator, text: []const u8, start: usize) !ParsedField {
    const begin = skipHorizontal(text, start);
    if (begin < text.len and text[begin] == '"') return parseQuotedField(arena, text, begin);
    var end = begin;
    while (end < text.len) : (end += 1) {
        const byte = text[end];
        if (byte == ',' or byte == '\n' or byte == '\r') break;
        if (byte == '"') return error.InvalidSyntax;
    }
    return .{ .slice = mem.trim(u8, text[begin..end], " \t"), .next = end };
}

fn parseQuotedField(arena: Allocator, text: []const u8, quote_pos: usize) !ParsedField {
    const content_start = quote_pos + 1;
    var cursor = content_start;
    var needs_unescape = false;
    var close: usize = undefined;
    while (cursor < text.len) {
        if (text[cursor] != '"') {
            cursor += 1;
            continue;
        }
        if (cursor + 1 < text.len and text[cursor + 1] == '"') {
            needs_unescape = true;
            cursor += 2;
            continue;
        }
        close = cursor;
        break;
    } else {
        return error.UnterminatedQuote;
    }
    const raw = text[content_start..close];
    var unescaped: []const u8 = raw;
    if (needs_unescape) {
        const buffer = try arena.alloc(u8, raw.len);
        var out: usize = 0;
        var index: usize = 0;
        while (index < raw.len) {
            if (raw[index] == '"' and index + 1 < raw.len and raw[index + 1] == '"') {
                buffer[out] = '"';
                out += 1;
                index += 2;
                continue;
            }
            buffer[out] = raw[index];
            out += 1;
            index += 1;
        }
        unescaped = buffer[0..out];
    }
    return .{
        .slice = mem.trim(u8, unescaped, " \t\r\n"),
        .next = skipHorizontal(text, close + 1),
    };
}

fn parseValue(raw: []const u8) !f64 {
    if (raw.len == 0) return error.InvalidNumber;
    const value = std.fmt.parseFloat(f64, raw) catch return error.InvalidNumber;
    if (!math.isFinite(value)) return error.InvalidNumber;
    if (value < 0) return error.NegativeValue;
    return if (value == 0) 0 else value;
}

const Graph = struct {
    in_start: []u32,
    in_links: []u32,
    out_start: []u32,
    out_links: []u32,
    weights: []f64,
    flow: []f64,
    raw: []f64,
};

const Columns = struct {
    layer: []u32,
    count: u32,
    start: []u32,
    nodes: []u32,
};

const Vertical = struct {
    heights: []f64,
    ys: []f64,
    scale: f64,
    gap: f64,
};

const Bands = struct {
    thickness: []f64,
    source_offset: []f64,
    target_offset: []f64,
};

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    if (model.links.len > opts.limits.max_edges) return error.TooManyEdges;
    const graph = try buildGraph(arena, model);
    const columns = try assignColumns(arena, model, graph);
    const vertical = try placeVertical(arena, graph, columns);
    try orderColumns(arena, model, graph, columns, vertical);
    const bands = try computeBands(arena, model, graph, vertical);
    return buildScene(arena, model, opts, graph, columns, vertical, bands);
}

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

fn prefixStarts(arena: Allocator, counts: []const u32) ![]u32 {
    const starts = try arena.alloc(u32, counts.len + 1);
    starts[0] = 0;
    var total: u64 = 0;
    for (counts, 0..) |count, index| {
        total += count;
        if (total > math.maxInt(u32)) return error.TooManyLinks;
        starts[index + 1] = @intCast(total);
    }
    return starts;
}

const Adjacency = struct {
    in_start: []u32,
    in_links: []u32,
    out_start: []u32,
    out_links: []u32,
};

fn buildAdjacency(
    arena: Allocator,
    model: Model,
    out_counts: []u32,
    in_counts: []u32,
) !Adjacency {
    const link_count = model.links.len;
    const out_start = try prefixStarts(arena, out_counts);
    const in_start = try prefixStarts(arena, in_counts);
    const out_links = try arena.alloc(u32, link_count);
    const in_links = try arena.alloc(u32, link_count);
    const out_cursor = try arena.dupe(u32, out_start[0..out_counts.len]);
    const in_cursor = try arena.dupe(u32, in_start[0..in_counts.len]);
    for (model.links, 0..) |link, index| {
        const link_index: u32 = @intCast(index);
        out_links[out_cursor[link.source]] = link_index;
        out_cursor[link.source] += 1;
        in_links[in_cursor[link.target]] = link_index;
        in_cursor[link.target] += 1;
    }
    return .{
        .in_start = in_start,
        .in_links = in_links,
        .out_start = out_start,
        .out_links = out_links,
    };
}

fn buildGraph(arena: Allocator, model: Model) !Graph {
    const node_count = model.nodes.len;
    const link_count = model.links.len;
    if (node_count == 0 or link_count == 0) return error.EmptyModel;
    if (node_count > math.maxInt(u32) or link_count > math.maxInt(u32)) {
        return error.TooManyLinks;
    }
    var largest: f64 = 0;
    for (model.links) |link| {
        if (link.source >= node_count or link.target >= node_count) return error.InvalidModel;
        if (!math.isFinite(link.value) or link.value < 0) return error.InvalidModel;
        if (link.value > largest) largest = link.value;
    }
    // Normalize by the largest link so sums of huge values stay finite.
    const unit: f64 = if (largest > 0) 1.0 / largest else 0.0;
    const weights = try arena.alloc(f64, link_count);
    const out_counts = try arena.alloc(u32, node_count);
    const in_counts = try arena.alloc(u32, node_count);
    @memset(out_counts, 0);
    @memset(in_counts, 0);
    for (model.links, 0..) |link, index| {
        weights[index] = link.value * unit;
        out_counts[link.source] += 1;
        in_counts[link.target] += 1;
    }
    const adjacency = try buildAdjacency(arena, model, out_counts, in_counts);
    const in_flow = try arena.alloc(f64, node_count);
    const out_flow = try arena.alloc(f64, node_count);
    const in_raw = try arena.alloc(f64, node_count);
    const out_raw = try arena.alloc(f64, node_count);
    @memset(in_flow, 0);
    @memset(out_flow, 0);
    @memset(in_raw, 0);
    @memset(out_raw, 0);
    for (model.links, 0..) |link, index| {
        const weight = weights[index];
        in_flow[link.target] += weight;
        out_flow[link.source] += weight;
        in_raw[link.target] += link.value;
        out_raw[link.source] += link.value;
    }
    const flow = try arena.alloc(f64, node_count);
    const raw = try arena.alloc(f64, node_count);
    for (0..node_count) |index| {
        if (!math.isFinite(in_raw[index]) or !math.isFinite(out_raw[index])) {
            return error.InvalidNumber;
        }
        flow[index] = @max(in_flow[index], out_flow[index]);
        raw[index] = @max(in_raw[index], out_raw[index]);
    }
    return .{
        .in_start = adjacency.in_start,
        .in_links = adjacency.in_links,
        .out_start = adjacency.out_start,
        .out_links = adjacency.out_links,
        .weights = weights,
        .flow = flow,
        .raw = raw,
    };
}

/// Longest-path columns from the sources. Kahn's algorithm processes nodes in
/// a deterministic stack order; when a cycle leaves no ready node the lowest
/// unplaced index is forced, which turns the edge into a right-to-left band
/// instead of an error.
fn assignColumns(arena: Allocator, model: Model, graph: Graph) !Columns {
    const node_count = model.nodes.len;
    const indegree = try arena.alloc(u32, node_count);
    for (0..node_count) |index| {
        const node: u32 = @intCast(index);
        var degree: u32 = 0;
        for (graph.in_links[graph.in_start[index]..graph.in_start[index + 1]]) |k| {
            if (model.links[k].source != node) degree += 1;
        }
        indegree[index] = degree;
    }
    const layer = try arena.alloc(u32, node_count);
    @memset(layer, 0);
    const placed = try arena.alloc(bool, node_count);
    @memset(placed, false);
    var ready: std.ArrayList(u32) = .empty;
    for (0..node_count) |index| {
        if (indegree[index] == 0) try ready.append(arena, @intCast(index));
    }
    var placed_count: usize = 0;
    var scan: usize = 0;
    while (placed_count < node_count) {
        var current: u32 = undefined;
        if (ready.pop()) |popped| {
            current = popped;
        } else {
            while (scan < node_count and placed[scan]) scan += 1;
            if (scan >= node_count) break;
            current = @intCast(scan);
        }
        if (placed[current]) continue;
        placed[current] = true;
        placed_count += 1;
        const outgoing = graph.out_links[graph.out_start[current]..graph.out_start[current + 1]];
        for (outgoing) |k| {
            const target = model.links[k].target;
            if (target == current or placed[target]) continue;
            const candidate = layer[current] + 1;
            if (candidate > layer[target]) layer[target] = candidate;
            indegree[target] -= 1;
            if (indegree[target] == 0) try ready.append(arena, target);
        }
    }
    if (placed_count != node_count) return error.InvalidModel;
    return groupColumns(arena, layer);
}

fn groupColumns(arena: Allocator, layer: []u32) !Columns {
    const node_count = layer.len;
    var layer_count: u32 = 1;
    for (layer) |value| {
        if (value + 1 > layer_count) layer_count = value + 1;
    }
    const counts = try arena.alloc(u32, layer_count);
    @memset(counts, 0);
    for (layer) |value| counts[value] += 1;
    const start = try prefixStarts(arena, counts);
    const nodes = try arena.alloc(u32, node_count);
    const cursor = try arena.dupe(u32, start[0..layer_count]);
    for (layer, 0..) |value, index| {
        const pos = cursor[value];
        nodes[pos] = @intCast(index);
        cursor[value] = pos + 1;
    }
    return .{
        .layer = layer,
        .count = layer_count,
        .start = start,
        .nodes = nodes,
    };
}

fn maxColumnCount(columns: Columns) u32 {
    var result: u32 = 1;
    var col: u32 = 0;
    while (col < columns.count) : (col += 1) {
        const count = columns.start[col + 1] - columns.start[col];
        if (count > result) result = count;
    }
    return result;
}

fn placeVertical(arena: Allocator, graph: Graph, columns: Columns) !Vertical {
    const node_count = columns.layer.len;
    const max_col = maxColumnCount(columns);
    const max_col_f: f64 = @floatFromInt(max_col);
    const min_height = @min(min_node_height, base_chart_height / max_col_f);
    const gap = if (max_col > 1) blk: {
        const available = base_chart_height - max_col_f * min_height;
        const raw_gap = available / @as(f64, @floatFromInt(max_col - 1));
        break :blk @max(0.0, @min(node_padding, raw_gap));
    } else node_padding;
    var max_flow: f64 = 0;
    for (graph.flow) |value| {
        if (value > max_flow) max_flow = value;
    }
    const scale = solveScale(graph.flow, columns, max_flow, min_height, gap);
    const heights = try arena.alloc(f64, node_count);
    for (graph.flow, 0..) |value, index| {
        heights[index] = @max(value * scale, min_height);
        if (!math.isFinite(heights[index])) return error.InvalidGeometry;
    }
    const ys = try arena.alloc(f64, node_count);
    var col: u32 = 0;
    while (col < columns.count) : (col += 1) {
        const nodes = columns.nodes[columns.start[col]..columns.start[col + 1]];
        placeColumn(nodes, heights, ys, gap);
    }
    return .{ .heights = heights, .ys = ys, .scale = scale, .gap = gap };
}

fn solveScale(
    flow: []const f64,
    columns: Columns,
    max_flow: f64,
    min_height: f64,
    gap: f64,
) f64 {
    if (max_flow <= 0) return 0;
    var low: f64 = 0;
    var high: f64 = base_chart_height / max_flow;
    if (scaleFits(flow, columns, high, min_height, gap)) return high;
    var iteration: u32 = 0;
    while (iteration < 60) : (iteration += 1) {
        const mid = (low + high) * 0.5;
        if (scaleFits(flow, columns, mid, min_height, gap)) {
            low = mid;
        } else {
            high = mid;
        }
    }
    return low;
}

fn scaleFits(
    flow: []const f64,
    columns: Columns,
    scale: f64,
    min_height: f64,
    gap: f64,
) bool {
    var col: u32 = 0;
    while (col < columns.count) : (col += 1) {
        const nodes = columns.nodes[columns.start[col]..columns.start[col + 1]];
        const gaps: f64 = if (nodes.len > 1)
            gap * @as(f64, @floatFromInt(nodes.len - 1))
        else
            0;
        var extent: f64 = gaps;
        for (nodes) |node| extent += @max(flow[node] * scale, min_height);
        if (extent > base_chart_height + 1e-9) return false;
    }
    return true;
}

fn placeColumn(nodes: []const u32, heights: []const f64, ys: []f64, gap: f64) void {
    if (nodes.len == 0) return;
    var extent: f64 = gap * @as(f64, @floatFromInt(nodes.len - 1));
    for (nodes) |node| extent += heights[node];
    const spare = @max(0.0, base_chart_height - extent);
    const slot = spare / @as(f64, @floatFromInt(nodes.len + 1));
    var y: f64 = slot;
    for (nodes) |node| {
        ys[node] = y;
        y += heights[node] + gap + slot;
    }
}

const SortRec = struct {
    key: f64,
    order: u32,
    node: u32,
};

fn sortRecLess(_: void, a: SortRec, b: SortRec) bool {
    if (a.key != b.key) return a.key < b.key;
    return a.order < b.order;
}

fn orderColumns(
    arena: Allocator,
    model: Model,
    graph: Graph,
    columns: Columns,
    vertical: Vertical,
) !void {
    if (columns.count <= 1) return;
    const recs = try arena.alloc(SortRec, columns.layer.len);
    var pass: u32 = 0;
    while (pass < barycenter_passes) : (pass += 1) {
        var col: u32 = 1;
        while (col < columns.count) : (col += 1) {
            sortColumn(columns, col, model, graph, vertical, recs, true);
        }
        col = columns.count - 1;
        while (col > 0) {
            col -= 1;
            sortColumn(columns, col, model, graph, vertical, recs, false);
        }
    }
}

fn sortColumn(
    columns: Columns,
    col: u32,
    model: Model,
    graph: Graph,
    vertical: Vertical,
    recs: []SortRec,
    forward: bool,
) void {
    const nodes = columns.nodes[columns.start[col]..columns.start[col + 1]];
    if (nodes.len <= 1) return;
    for (nodes, 0..) |node, order| {
        recs[order] = .{
            .key = barycenter(node, col, columns, model, graph, vertical, forward),
            .order = @intCast(order),
            .node = node,
        };
    }
    std.sort.pdq(SortRec, recs[0..nodes.len], {}, sortRecLess);
    for (recs[0..nodes.len], 0..) |rec, index| nodes[index] = rec.node;
    placeColumn(nodes, vertical.heights, vertical.ys, vertical.gap);
}

fn barycenter(
    node: u32,
    col: u32,
    columns: Columns,
    model: Model,
    graph: Graph,
    vertical: Vertical,
    forward: bool,
) f64 {
    const adjacency = if (forward)
        graph.in_links[graph.in_start[node]..graph.in_start[node + 1]]
    else
        graph.out_links[graph.out_start[node]..graph.out_start[node + 1]];
    var total: f64 = 0;
    var weight: f64 = 0;
    for (adjacency) |link_index| {
        const link = model.links[link_index];
        const other = if (forward) link.source else link.target;
        if (forward) {
            if (columns.layer[other] >= col) continue;
        } else {
            if (columns.layer[other] <= col) continue;
        }
        const link_weight = graph.weights[link_index];
        total += link_weight * centerOf(vertical.ys[other], vertical.heights[other]);
        weight += link_weight;
    }
    if (weight > 0) return total / weight;
    return centerOf(vertical.ys[node], vertical.heights[node]);
}

fn centerOf(y: f64, height: f64) f64 {
    return y + height * 0.5;
}

const AdjContext = struct {
    links: []const Link,
    ys: []const f64,
    heights: []const f64,
    incoming: bool,
};

fn adjLess(context: AdjContext, a: u32, b: u32) bool {
    const link_a = context.links[a];
    const link_b = context.links[b];
    const node_a = if (context.incoming) link_a.source else link_a.target;
    const node_b = if (context.incoming) link_b.source else link_b.target;
    const center_a = centerOf(context.ys[node_a], context.heights[node_a]);
    const center_b = centerOf(context.ys[node_b], context.heights[node_b]);
    if (center_a != center_b) return center_a < center_b;
    return a < b;
}

fn computeBands(
    arena: Allocator,
    model: Model,
    graph: Graph,
    vertical: Vertical,
) !Bands {
    const link_count = model.links.len;
    const thickness = try arena.alloc(f64, link_count);
    for (graph.weights, 0..) |weight, index| thickness[index] = weight * vertical.scale;
    const out_ctx: AdjContext = .{
        .links = model.links,
        .ys = vertical.ys,
        .heights = vertical.heights,
        .incoming = false,
    };
    const in_ctx: AdjContext = .{
        .links = model.links,
        .ys = vertical.ys,
        .heights = vertical.heights,
        .incoming = true,
    };
    var node: u32 = 0;
    const node_count: u32 = @intCast(model.nodes.len);
    while (node < node_count) : (node += 1) {
        std.sort.pdq(
            u32,
            graph.out_links[graph.out_start[node]..graph.out_start[node + 1]],
            out_ctx,
            adjLess,
        );
        std.sort.pdq(
            u32,
            graph.in_links[graph.in_start[node]..graph.in_start[node + 1]],
            in_ctx,
            adjLess,
        );
    }
    const source_offset = try arena.alloc(f64, link_count);
    const target_offset = try arena.alloc(f64, link_count);
    node = 0;
    while (node < node_count) : (node += 1) {
        const height = vertical.heights[node];
        stackOffsets(
            graph.out_links[graph.out_start[node]..graph.out_start[node + 1]],
            thickness,
            height,
            source_offset,
        );
        stackOffsets(
            graph.in_links[graph.in_start[node]..graph.in_start[node + 1]],
            thickness,
            height,
            target_offset,
        );
    }
    return .{
        .thickness = thickness,
        .source_offset = source_offset,
        .target_offset = target_offset,
    };
}

fn stackOffsets(
    adjacency: []const u32,
    thickness: []const f64,
    height: f64,
    offsets: []f64,
) void {
    var total: f64 = 0;
    for (adjacency) |link_index| total += thickness[link_index];
    var cursor = (height - total) * 0.5;
    for (adjacency) |link_index| {
        const band = thickness[link_index];
        offsets[link_index] = cursor + band * 0.5;
        cursor += band;
    }
}

const Bounds = struct {
    step: f64,
    chart_span: f64,
    label_size: f32,
    pad: f64,
    title_size: f32,
    title_band: f64,
    outer_w: f64,
    outer_h: f64,
    translate_x: f64,
    translate_y: f64,
};

fn chooseLabelSize(font_size: f32, max_col: u32) f32 {
    const base = @as(f64, font_size) * label_base_ratio;
    const least = @max(1.0, @as(f64, font_size) * label_min_ratio);
    const col_f: f64 = @floatFromInt(@max(max_col, 1));
    const crowded = @max(least, base_chart_height / col_f / label_room);
    const chosen = @min(base, crowded);
    return if (chosen >= 1.0) @floatCast(chosen) else 1.0;
}

fn buildLabels(arena: Allocator, model: Model, graph: Graph) ![]const []const u8 {
    const labels = try arena.alloc([]const u8, model.nodes.len);
    for (model.nodes, 0..) |node, index| {
        labels[index] = try arena.print("{s} {d}", .{ node.name, roundedValue(graph.raw[index]) });
    }
    return labels;
}

/// Rounds a displayed flow to two decimals, Mermaid's display precision;
/// values too large for that keep their full form. Zero never becomes `-0`.
fn roundedValue(value: f64) f64 {
    if (!math.isFinite(value)) return 0;
    if (@abs(value) >= 1e15) return if (value == 0) 0 else value;
    const rounded = @round(value * 100.0) / 100.0;
    return if (rounded == 0) 0 else rounded;
}

const Extent = struct {
    min_x: f64,
    max_x: f64,
    min_y: f64,
    max_y: f64,
};

fn measureLabelExtent(
    model: Model,
    opts: Options,
    columns: Columns,
    vertical: Vertical,
    labels: []const []const u8,
    label_size: f32,
    step: f64,
    chart_span: f64,
) !Extent {
    const label_half = @as(f64, label_size) * label_half_factor;
    var extent: Extent = .{
        .min_x = 0,
        .max_x = chart_span,
        .min_y = 0,
        .max_y = base_chart_height,
    };
    for (0..model.nodes.len) |index| {
        const left = @as(f64, @floatFromInt(columns.layer[index])) * step;
        const width = @as(f64, opts.measurer.width(labels[index], label_size, .{}));
        if (!math.isFinite(width) or width < 0) return error.InvalidGeometry;
        if (left < chart_span * 0.5) {
            extent.max_x = @max(extent.max_x, left + node_width + label_gap + width);
        } else {
            extent.min_x = @min(extent.min_x, left - label_gap - width);
        }
        const center = centerOf(vertical.ys[index], vertical.heights[index]);
        extent.min_y = @min(extent.min_y, center - label_half);
        extent.max_y = @max(extent.max_y, center + label_half);
    }
    return extent;
}

fn measureBounds(
    model: Model,
    opts: Options,
    columns: Columns,
    vertical: Vertical,
    labels: []const []const u8,
) !Bounds {
    const th = opts.theme;
    const max_col = maxColumnCount(columns);
    const label_size = chooseLabelSize(th.font_size, max_col);
    const chart_span: f64 = if (columns.count > 1) base_chart_width else node_width;
    const step: f64 = if (columns.count > 1)
        (chart_span - node_width) / @as(f64, @floatFromInt(columns.count - 1))
    else
        0;
    const extent = try measureLabelExtent(
        model,
        opts,
        columns,
        vertical,
        labels,
        label_size,
        step,
        chart_span,
    );
    const title_text = model.title;
    const title_size: f32 = th.font_size + title_size_delta;
    const title_w: f64 = if (title_text) |title|
        @as(f64, opts.measurer.width(title, title_size, .{ .bold = true }))
    else
        0;
    if (!math.isFinite(title_w) or title_w < 0) return error.InvalidGeometry;
    const pad: f64 = @max(0.0, @as(f64, th.diagram_padding));
    const title_band: f64 = if (title_text != null)
        @as(f64, title_size) * @as(f64, th.label_line_height) + title_gap
    else
        0;
    const content_w = extent.max_x - extent.min_x;
    const inner_w = @max(content_w, title_w);
    const outer_w = inner_w + pad * 2;
    const outer_h = (extent.max_y - extent.min_y) + title_band + pad * 2;
    if (!math.isFinite(outer_w) or !math.isFinite(outer_h)) return error.InvalidGeometry;
    if (outer_w <= 0 or outer_h <= 0) return error.InvalidGeometry;
    return .{
        .step = step,
        .chart_span = chart_span,
        .label_size = label_size,
        .pad = pad,
        .title_size = title_size,
        .title_band = title_band,
        .outer_w = outer_w,
        .outer_h = outer_h,
        .translate_x = pad + (inner_w - content_w) * 0.5 - extent.min_x,
        .translate_y = pad + title_band - extent.min_y,
    };
}

const SceneContext = struct {
    model: Model,
    opts: Options,
    columns: Columns,
    vertical: Vertical,
    bands: Bands,
    labels: []const []const u8,
    bounds: Bounds,
};

fn toF32(value: f64) !f32 {
    if (!math.isFinite(value)) return error.InvalidGeometry;
    const narrowed: f32 = @floatCast(value);
    if (!math.isFinite(narrowed)) return error.InvalidGeometry;
    return narrowed;
}

fn point(x: f64, y: f64, ctx: *const SceneContext) !scene.Point {
    return .{
        .x = try toF32(x + ctx.bounds.translate_x),
        .y = try toF32(y + ctx.bounds.translate_y),
    };
}

fn nodeX(node: u32, ctx: *const SceneContext) f64 {
    return @as(f64, @floatFromInt(ctx.columns.layer[node])) * ctx.bounds.step;
}

fn emitLinks(
    items: []scene.Item,
    ops: []scene.PathOp,
    start: usize,
    ctx: *const SceneContext,
) !usize {
    var item_index = start;
    for (ctx.model.links, 0..) |link, index| {
        const source = link.source;
        const target = link.target;
        const x0 = nodeX(source, ctx) + node_width;
        const x1 = nodeX(target, ctx);
        const exit_y = ctx.vertical.ys[source] + ctx.bands.source_offset[index];
        const entry_y = ctx.vertical.ys[target] + ctx.bands.target_offset[index];
        const half = @max(ctx.bands.thickness[index], min_link_thickness) * 0.5;
        const mid = (x0 + x1) * 0.5;
        const link_ops = ops[index * 5 ..][0..5];
        link_ops[0] = .{ .move_to = try point(x0, exit_y - half, ctx) };
        link_ops[1] = .{ .cubic_to = .{
            .c1 = try point(mid, exit_y - half, ctx),
            .c2 = try point(mid, entry_y - half, ctx),
            .to = try point(x1, entry_y - half, ctx),
        } };
        link_ops[2] = .{ .line_to = try point(x1, entry_y + half, ctx) };
        link_ops[3] = .{ .cubic_to = .{
            .c1 = try point(mid, entry_y + half, ctx),
            .c2 = try point(mid, exit_y + half, ctx),
            .to = try point(x0, exit_y + half, ctx),
        } };
        link_ops[4] = .close;
        items[item_index] = .{ .path = .{
            .ops = link_ops,
            .paint = .{
                .fill = palette[source % palette.len],
                .opacity = link_opacity,
            },
        } };
        item_index += 1;
    }
    return item_index;
}

fn emitNodes(items: []scene.Item, start: usize, ctx: *const SceneContext) !usize {
    var item_index = start;
    const width: f32 = @floatCast(node_width);
    for (0..ctx.model.nodes.len) |index| {
        const top = try point(nodeX(@intCast(index), ctx), ctx.vertical.ys[index], ctx);
        const height = try toF32(ctx.vertical.heights[index]);
        items[item_index] = .{ .rect = .{
            .rect = .{ .x = top.x, .y = top.y, .w = width, .h = height },
            .radius = @min(@as(f32, 2.0), height * 0.5),
            .paint = .{ .fill = palette[index % palette.len] },
        } };
        item_index += 1;
    }
    return item_index;
}

fn emitLabels(items: []scene.Item, start: usize, ctx: *const SceneContext) !usize {
    var item_index = start;
    for (0..ctx.model.nodes.len) |index| {
        const left = nodeX(@intCast(index), ctx);
        const center = centerOf(ctx.vertical.ys[index], ctx.vertical.heights[index]);
        const on_right = left < ctx.bounds.chart_span * 0.5;
        const text_x = if (on_right) left + node_width + label_gap else left - label_gap;
        items[item_index] = .{ .text = .{
            .pos = try point(text_x, center, ctx),
            .text = ctx.labels[index],
            .size = ctx.bounds.label_size,
            .anchor = if (on_right) .start else .end,
            .baseline = .middle,
            .color = ctx.opts.theme.text_color,
        } };
        item_index += 1;
    }
    return item_index;
}

fn buildScene(
    arena: Allocator,
    model: Model,
    opts: Options,
    graph: Graph,
    columns: Columns,
    vertical: Vertical,
    bands: Bands,
) !scene.Scene {
    const th = opts.theme;
    const labels = try buildLabels(arena, model, graph);
    const bounds = try measureBounds(model, opts, columns, vertical, labels);
    const ctx: SceneContext = .{
        .model = model,
        .opts = opts,
        .columns = columns,
        .vertical = vertical,
        .bands = bands,
        .labels = labels,
        .bounds = bounds,
    };
    const title_count: usize = if (model.title != null) 1 else 0;
    const items = try arena.alloc(
        scene.Item,
        title_count + model.links.len + model.nodes.len * 2,
    );
    const ops = try arena.alloc(scene.PathOp, model.links.len * 5);
    var item_index: usize = 0;
    if (model.title) |title| {
        const title_y = bounds.pad +
            @as(f64, bounds.title_size) * @as(f64, th.label_line_height) * 0.5;
        items[item_index] = .{ .text = .{
            .pos = .{
                .x = try toF32(bounds.outer_w * 0.5),
                .y = try toF32(title_y),
            },
            .text = title,
            .size = bounds.title_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        item_index += 1;
    }
    item_index = try emitLinks(items, ops, item_index, &ctx);
    item_index = try emitNodes(items, item_index, &ctx);
    item_index = try emitLabels(items, item_index, &ctx);
    assert(item_index == items.len);
    return .{
        .view_box = .{
            .x = 0,
            .y = 0,
            .w = try toF32(bounds.outer_w),
            .h = try toF32(bounds.outer_h),
        },
        .items = items,
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn testStripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---\n")) return source;
    const rest = source[4..];
    const close = mem.find(u8, rest, "\n---\n") orelse return source;
    return rest[close + "\n---\n".len ..];
}

/// Mirrors preprocess for direct parse tests: drops YAML frontmatter and
/// full-line `%%` comments.
fn testClean(arena: Allocator, source: []const u8) ![]const u8 {
    const body = testStripFrontmatter(source);
    if (mem.find(u8, body, "%%") == null) return body;
    var out: std.ArrayList(u8) = .empty;
    var lines = mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (mem.startsWith(u8, mem.trim(u8, line, " \t\r"), "%%")) continue;
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    return out.items;
}

fn readDocs(arena: Allocator) ![]const std.json.Value {
    const bytes = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/sankey-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    return parsed.array.items;
}

fn renderBytes(arena: Allocator, source: []const u8, opts: Options) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var out: Io.Writer.Allocating = .init(arena);
    try svg_mod.write(&sc, &out.writer);
    return out.written();
}

fn expectInside(point_value: scene.Point, box: scene.Rect) !void {
    try testing.expect(point_value.isFinite());
    try testing.expect(point_value.x >= box.x - 1e-3);
    try testing.expect(point_value.x <= box.x + box.w + 1e-3);
    try testing.expect(point_value.y >= box.y - 1e-3);
    try testing.expect(point_value.y <= box.y + box.h + 1e-3);
}

fn expectItemInside(item: scene.Item, box: scene.Rect) !void {
    switch (item) {
        .rect => |shape| {
            try testing.expect(shape.rect.isFinite());
            try testing.expect(shape.rect.w >= 0 and shape.rect.h >= 0);
            try expectInside(.{ .x = shape.rect.x, .y = shape.rect.y }, box);
            try expectInside(.{
                .x = shape.rect.x + shape.rect.w,
                .y = shape.rect.y + shape.rect.h,
            }, box);
        },
        .text => |label| try expectInside(label.pos, box),
        .path => |path| {
            for (path.ops) |op| {
                switch (op) {
                    .move_to => |p| try expectInside(p, box),
                    .line_to => |p| try expectInside(p, box),
                    .quad_to => |q| {
                        try expectInside(q.ctrl, box);
                        try expectInside(q.to, box);
                    },
                    .cubic_to => |c| {
                        try expectInside(c.c1, box);
                        try expectInside(c.c2, box);
                        try expectInside(c.to, box);
                    },
                    .arc_to => |a| try expectInside(a.to, box),
                    .close => {},
                }
            }
        },
        .ellipse => |shape| try testing.expect(shape.rect.isFinite()),
    }
}

fn expectSceneValid(sc: scene.Scene, expected_links: usize, expected_nodes: usize) !void {
    const box = sc.view_box;
    try testing.expect(box.isFinite());
    try testing.expect(box.w > 0);
    try testing.expect(box.h > 0);
    var paths: usize = 0;
    var rects: usize = 0;
    var texts: usize = 0;
    for (sc.items) |item| {
        try expectItemInside(item, box);
        switch (item) {
            .path => paths += 1,
            .rect => rects += 1,
            .text => texts += 1,
            .ellipse => {},
        }
    }
    try testing.expectEqual(expected_links, paths);
    try testing.expectEqual(expected_nodes, rects);
    try testing.expect(texts >= expected_nodes);
}

test "parse docs example 1: energy network" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try readDocs(arena);
    try testing.expectEqual(@as(usize, 8), docs.len);
    const model = try parse(arena, try testClean(arena, docs[0].string));
    try testing.expectEqual(@as(usize, 48), model.nodes.len);
    try testing.expectEqual(@as(usize, 68), model.links.len);
    try testing.expectEqualStrings("Agricultural 'waste'", model.nodes[0].name);
    try testing.expectEqual(@as(u32, 0), model.links[0].source);
    try testing.expectEqual(@as(u32, 1), model.links[0].target);
    try testing.expectEqual(@as(f64, 124.729), model.links[0].value);
    try testing.expectEqualStrings("Wind", model.nodes[model.links[67].source].name);
    try testing.expectEqualStrings("Electricity grid", model.nodes[model.links[67].target].name);
    try testing.expectEqual(@as(f64, 289.366), model.links[67].value);
}

test "parse docs examples 2 to 5: comments, blank lines, quoted fields" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try readDocs(arena);

    const commented = try parse(arena, try testClean(arena, docs[1].string));
    try testing.expectEqual(@as(usize, 4), commented.nodes.len);
    try testing.expectEqual(@as(usize, 3), commented.links.len);
    try testing.expectEqualStrings("Over generation / exports", commented.nodes[1].name);
    try testing.expectEqual(@as(f64, 27.14), commented.links[2].value);

    const spaced = try parse(arena, try testClean(arena, docs[2].string));
    try testing.expectEqual(@as(usize, 4), spaced.nodes.len);
    try testing.expectEqual(@as(usize, 3), spaced.links.len);
    try testing.expectEqualStrings("Bio-conversion", spaced.nodes[0].name);
    try testing.expectEqual(@as(f64, 280.322), spaced.links[1].value);

    const quoted = try parse(arena, try testClean(arena, docs[3].string));
    try testing.expectEqual(@as(usize, 3), quoted.nodes.len);
    try testing.expectEqualStrings("Heating and cooling, homes", quoted.nodes[1].name);
    try testing.expectEqualStrings("Heating and cooling, commercial", quoted.nodes[2].name);

    const escapes = try parse(arena, try testClean(arena, docs[4].string));
    try testing.expectEqual(@as(usize, 3), escapes.nodes.len);
    try testing.expectEqualStrings("Heating and cooling, \"homes\"", escapes.nodes[1].name);
    try testing.expectEqualStrings("Heating and cooling, \"commercial\"", escapes.nodes[2].name);
    try testing.expectEqual(@as(f64, 193.026), escapes.links[0].value);
}

test "parse spec cases: __proto__, indented rows, headers, whitespace" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const proto = try parse(arena, "sankey-beta\n__proto__,A,0.597\nA,__proto__,0.403\n");
    try testing.expectEqual(@as(usize, 2), proto.nodes.len);
    try testing.expectEqual(@as(usize, 2), proto.links.len);
    try testing.expectEqualStrings("__proto__", proto.nodes[0].name);
    try testing.expectEqualStrings("A", proto.nodes[1].name);

    const indented =
        "sankey\n" ++
        "      Agricultural 'waste',Bio-conversion,124.729\n" ++
        "      Bio-conversion,Losses,26.862\n" ++
        "      Electricity grid,Lighting & appliances - commercial,113.726\n" ++
        "      Electricity grid,Lighting & appliances - homes,27.14\n";
    const issue = try parse(arena, indented);
    try testing.expectEqual(@as(usize, 6), issue.nodes.len);
    try testing.expectEqual(@as(usize, 4), issue.links.len);
    try testing.expectEqualStrings("Lighting & appliances - commercial", issue.nodes[4].name);

    const upper = try parse(arena, "SANKEY\nA,B,1\n");
    try testing.expectEqual(@as(usize, 2), upper.nodes.len);
    const spaced = try parse(arena, "sankey\n  A , B , 10 \n");
    try testing.expectEqualStrings("A", spaced.nodes[0].name);
    try testing.expectEqualStrings("B", spaced.nodes[1].name);
    try testing.expectEqual(@as(f64, 10), spaced.links[0].value);

    const empty_field = try parse(arena, "sankey\n,B,1\n");
    try testing.expectEqualStrings("", empty_field.nodes[0].name);
    const quoted_empty = try parse(arena, "sankey\n\"\",B,1\n");
    try testing.expectEqual(@as(usize, 2), quoted_empty.nodes.len);
    try testing.expectEqualStrings("", quoted_empty.nodes[0].name);
    // A full-line comment between rows is skipped even without preprocess.
    const with_comment = try parse(arena, "sankey\n%% skipped\nA,B,1\n");
    try testing.expectEqual(@as(usize, 2), with_comment.nodes.len);
}

test "parse rejects malformed input with clean errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "sankeyx\nA,B,1\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "sankey\nA,B\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "sankey\nA,B,1,2\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "sankey\nA, B 1\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "sankey\nA\"x,B,1\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "sankey\n\"A\"x,B,1\n"));
    try testing.expectError(error.UnterminatedQuote, parse(arena, "sankey\n\"A,B,1\n"));
    try testing.expectError(error.InvalidNumber, parse(arena, "sankey\nA,B,abc\n"));
    try testing.expectError(error.InvalidNumber, parse(arena, "sankey\nA,B,\n"));
    try testing.expectError(error.InvalidNumber, parse(arena, "sankey\nA,B,NaN\n"));
    try testing.expectError(error.InvalidNumber, parse(arena, "sankey\nA,B,inf\n"));
    try testing.expectError(error.NegativeValue, parse(arena, "sankey\nA,B,-1\n"));
    try testing.expectError(error.NoLinks, parse(arena, "sankey\n"));
    try testing.expectError(error.NoLinks, parse(arena, "sankey-beta\n\n \n"));
}

test "layout assigns longest-path columns and sizes nodes by flow" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try parse(arena, "sankey\nA,B,5\nA,C,3\nB,D,4\nC,D,1.239\n");
    const sc = try layout(arena, model, .{});
    try expectSceneValid(sc, 4, 4);
    // Items: 4 link paths, then 4 node rects, then 4 labels.
    const rect_a = sc.items[4].rect.rect;
    const rect_b = sc.items[5].rect.rect;
    const rect_c = sc.items[6].rect.rect;
    const rect_d = sc.items[7].rect.rect;
    try testing.expect(rect_a.x < rect_b.x);
    try testing.expectEqual(rect_b.x, rect_c.x);
    try testing.expect(rect_b.x < rect_d.x);
    // Heights are proportional to max(inflow, outflow) within one scale.
    try testing.expect(rect_b.h > rect_c.h);
    try testing.expect(rect_a.h > rect_d.h);
    try testing.expectApproxEqRel(@as(f32, 1.6), rect_a.h / rect_b.h, 0.01);
    try testing.expectApproxEqRel(@as(f32, 5.239 / 5.0), rect_d.h / rect_b.h, 0.01);
    // Labels show name plus two-decimal value.
    try testing.expectEqualStrings("A 8", sc.items[8].text.text);
    try testing.expectEqualStrings("B 5", sc.items[9].text.text);
    try testing.expectEqualStrings("C 3", sc.items[10].text.text);
    try testing.expectEqualStrings("D 5.24", sc.items[11].text.text);
    try testing.expectEqual(scene.TextAnchor.start, sc.items[8].text.anchor);
    try testing.expectEqual(scene.TextAnchor.end, sc.items[11].text.anchor);
    // Link thickness: A->B (5) is wider than A->C (3); band ops are cubic.
    try testing.expectEqual(@as(usize, 5), sc.items[0].path.ops.len);
    const path_ab = sc.items[0].path.ops;
    const path_ac = sc.items[1].path.ops;
    const width_ab = @abs(path_ab[3].cubic_to.to.y - path_ab[0].move_to.y);
    const width_ac = @abs(path_ac[3].cubic_to.to.y - path_ac[0].move_to.y);
    try testing.expect(width_ab > width_ac);
}

test "render all eight docs examples deterministically with finite geometry" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try readDocs(arena);
    for (docs, 0..) |doc, example_index| {
        const source = try testClean(arena, doc.string);
        const model = try parse(arena, source);
        const opts: Options = .{};
        const scene_a = try layout(arena, model, opts);
        const scene_b = try layout(arena, model, opts);
        try expectSceneValid(scene_a, model.links.len, model.nodes.len);
        try testing.expectEqual(scene_a.items.len, scene_b.items.len);
        const bytes_a = try renderBytes(arena, source, opts);
        const bytes_b = try renderBytes(arena, source, opts);
        try testing.expectEqualStrings(bytes_a, bytes_b);
        try testing.expectStringStartsWith(bytes_a, "<svg ");
        try testing.expectStringEndsWith(bytes_a, "</svg>");
        try testing.expect(mem.find(u8, bytes_a, "NaN") == null);
        try testing.expect(mem.find(u8, bytes_a, "Infinity") == null);
        try testing.expect(mem.find(u8, bytes_a, "-0\"") == null);
        // Every node name appears at the start of some label text.
        for (model.nodes) |node| {
            var found = false;
            for (scene_a.items) |item| {
                switch (item) {
                    .text => |label| {
                        if (mem.startsWith(u8, label.text, node.name)) {
                            found = true;
                            break;
                        }
                    },
                    else => {},
                }
            }
            try testing.expect(found);
        }
        if (example_index == 1) {
            // Electricity grid totals 104.453 + 113.726 + 27.14.
            try testing.expect(mem.find(u8, bytes_a, ">Electricity grid 245.32</text>") != null);
        }
        if (example_index == 2) {
            try testing.expect(mem.find(u8, bytes_a, ">Bio-conversion 388.33</text>") != null);
            try testing.expect(mem.find(u8, bytes_a, ">Losses 26.86</text>") != null);
        }
        if (example_index == 4) {
            try testing.expect(
                mem.find(u8, bytes_a, "Heating and cooling, &quot;homes&quot; 193.03") != null,
            );
        }
        if (example_index == 0) {
            try testing.expect(
                mem.find(u8, bytes_a, "Lighting &amp; appliances - commercial") != null,
            );
            try testing.expect(mem.find(u8, bytes_a, "Agricultural &apos;waste&apos;") != null);
            try testing.expect(mem.find(u8, bytes_a, ">Bio-conversion 388.93</text>") != null);
        }
    }
}

test "render handles cycles, self-loops, and disconnected components" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cycle_source = "sankey\nA,B,1\nB,C,1\nC,A,1\n";
    const cycle = try parse(arena, cycle_source);
    const cycle_scene = try layout(arena, cycle, .{});
    try expectSceneValid(cycle_scene, 3, 3);
    const cycle_bytes = try renderBytes(arena, cycle_source, .{});
    try testing.expect(mem.find(u8, cycle_bytes, "NaN") == null);

    const loop_source = "sankey\nA,A,2\nA,B,1\n";
    const loop = try parse(arena, loop_source);
    const loop_scene = try layout(arena, loop, .{});
    try expectSceneValid(loop_scene, 2, 2);
    try testing.expect(loop_scene.items[2].rect.rect.x < loop_scene.items[3].rect.rect.x);

    const split_source = "sankey\nA,B,1\nC,D,2\n";
    const split = try parse(arena, split_source);
    const split_scene = try layout(arena, split, .{});
    try expectSceneValid(split_scene, 2, 4);
    const rect_a = split_scene.items[2].rect.rect;
    const rect_b = split_scene.items[3].rect.rect;
    const rect_c = split_scene.items[4].rect.rect;
    const rect_d = split_scene.items[5].rect.rect;
    try testing.expectEqual(rect_a.x, rect_c.x);
    try testing.expectEqual(rect_b.x, rect_d.x);
    try testing.expect(rect_a.x < rect_b.x);

    // A self-loop on the only node leaves a single column with finite bands.
    const only_loop = try parse(arena, "sankey\nA,A,1\n");
    const only_loop_scene = try layout(arena, only_loop, .{});
    try expectSceneValid(only_loop_scene, 1, 1);
    try testing.expect(only_loop_scene.view_box.w > 0);
    try testing.expectEqualStrings("A 1", only_loop_scene.items[2].text.text);
}

test "title and accessibility metadata reach the scene" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "sankey\n" ++
        "title Energy flows\n" ++
        "accTitle: Energy network\n" ++
        "accDescr: Flows between sectors\n" ++
        "A,B,1\n";
    const sc = try renderScene(arena, source, .{});
    try testing.expectEqualStrings("Energy network", sc.title.?);
    try testing.expectEqualStrings("Flows between sectors", sc.desc.?);
    try testing.expectEqualStrings("Energy flows", sc.items[0].text.text);
    try testing.expectEqual(scene.FontWeight.bold, sc.items[0].text.weight);
    try expectSceneValid(sc, 1, 2);
    const bytes = try renderBytes(arena, source, .{});
    try testing.expect(mem.find(u8, bytes, "<title>Energy network</title>") != null);
    try testing.expect(mem.find(u8, bytes, "<desc>Flows between sectors</desc>") != null);
    try testing.expect(mem.find(u8, bytes, ">Energy flows</text>") != null);

    // A CSV source named "title" must still parse as a row, not metadata.
    const title_row = try parse(arena, "sankey\ntitle,B,1\n");
    try testing.expect(title_row.title == null);
    try testing.expectEqualStrings("title", title_row.nodes[0].name);
    const title_flow_row = try parse(arena, "sankey\ntitle flow,B,1\n");
    try testing.expect(title_flow_row.title == null);
    try testing.expectEqualStrings("title flow", title_flow_row.nodes[0].name);
}

test "zero flows render with minimum height and no non-finite geometry" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "sankey\nA,B,0\nB,C,0\n";
    const sc = try renderScene(arena, source, .{});
    try expectSceneValid(sc, 2, 3);
    try testing.expectEqualStrings("A 0", sc.items[5].text.text);
    const bytes = try renderBytes(arena, source, .{});
    try testing.expect(mem.find(u8, bytes, "NaN") == null);
    try testing.expect(mem.find(u8, bytes, "-0\"") == null);
    // Layout rejects empty models cleanly.
    try testing.expectError(error.EmptyModel, layout(arena, Model.empty, .{}));
}

test "crowded columns shrink labels but keep them visible" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const basic = try renderScene(arena, "sankey\nA,B,1\n", .{});
    const normal_size = basic.items[3].text.size;
    // 20 sibling nodes in one column force the crowding clamp.
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "sankey\n");
    for (0..20) |index| {
        try source.print(arena, "S{d},T{d},{d}\n", .{ index, index, index + 1 });
    }
    const crowded = try renderScene(arena, source.items, .{});
    const crowded_size = crowded.items[crowded.items.len - 1].text.size;
    try testing.expect(crowded_size < normal_size);
    try testing.expect(crowded_size >= 10.0);
}

test "generated larger network: 50 nodes and 80 links" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try makeLargeSource(arena);
    const model = try parse(arena, source);
    try testing.expectEqual(@as(usize, 50), model.nodes.len);
    try testing.expectEqual(@as(usize, 80), model.links.len);
    const opts: Options = .{};
    const sc = try layout(arena, model, opts);
    try expectSceneValid(sc, 80, 50);
    const bytes_a = try renderBytes(arena, source, opts);
    const bytes_b = try renderBytes(arena, source, opts);
    try testing.expectEqualStrings(bytes_a, bytes_b);
    try testing.expect(mem.find(u8, bytes_a, "NaN") == null);
    try testing.expectStringStartsWith(bytes_a, "<svg ");
}

fn makeLargeSource(arena: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "sankey\n");
    // Five layers of ten nodes; each node in layers 0..3 feeds two nodes in
    // the next layer, for 4 * 10 * 2 = 80 links and 50 nodes.
    for (0..4) |layer| {
        for (0..10) |node| {
            const source_index = layer * 10 + node;
            const first_target = (layer + 1) * 10 + (node * 2) % 10;
            const second_target = (layer + 1) * 10 + (node * 2 + 1) % 10;
            const first_value = 1 + (source_index * 7 + layer) % 9;
            const second_value = 1 + (source_index * 5 + node) % 9;
            try out.print(arena, "N{d},N{d},{d}\n", .{ source_index, first_target, first_value });
            try out.print(
                arena,
                "N{d},N{d},{d}\n",
                .{ source_index, second_target, second_value },
            );
        }
    }
    return out.items;
}
