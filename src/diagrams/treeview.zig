//! Treeview diagram: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0`'s `treeView-beta`: a `treeView-beta` header
//! followed by a pre-order file tree written as indented lines or with
//! box-drawing prefixes (`├──`, `└──`, `│`, and the heavy variants). Each row
//! is a file or directory name, optionally quoted, and may carry `:::class`,
//! `icon(name)`, and `## description` annotations in any order. `title`,
//! `accTitle:`, and `accDescr:` metadata lines are accepted
//! before the first row. Blank lines and `%%` comments are ignored.
//!
//! The model is arena-owned: `parse` borrows slices of `text` or arena copies
//! for box-drawing conversions and tab expansion, and allocates the node array
//! in `arena`. `layout` allocates every scene array in `arena`. Keep `text`
//! and `arena` alive while the model or a scene built from it is used.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const Options = @import("../options.zig").Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");
const Theme = @import("../theme.zig").Theme;

pub const NodeType = enum { file, directory };

/// Sentinel parent value for top-level rows.
pub const no_parent: u32 = math.maxInt(u32);

pub const Node = struct {
    /// Display name without surrounding quotes or the trailing directory slash.
    name: []const u8,
    node_type: NodeType = .file,
    /// Indentation width as written; box-drawing rows expand to 4 spaces per depth.
    indent: u32 = 0,
    /// Zero-based tree depth derived from the indentation stack.
    depth: u32 = 0,
    /// Index into `Model.nodes`, or `no_parent` for top-level rows.
    parent: u32 = no_parent,
    css_class: ?[]const u8 = null,
    /// Raw `icon(name)` annotation; `"none"` hides the row's icon.
    icon: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

pub const Model = struct {
    title: ?[]const u8 = null,
    acc_title: ?[]const u8 = null,
    acc_descr: ?[]const u8 = null,
    nodes: []const Node = &.{},
};

const box_chars = [_][]const u8{
    "\u{2500}", // ─
    "\u{2501}", // ━
    "\u{2502}", // │
    "\u{2503}", // ┃
    "\u{2514}", // └
    "\u{2517}", // ┗
    "\u{251c}", // ├
    "\u{2523}", // ┣
};
const branch_chars = [_][]const u8{ "\u{2514}", "\u{2517}", "\u{251c}", "\u{2523}" };
const dash_chars = [_][]const u8{ "\u{2500}", "\u{2501}" };
const vertical_chars = [_][]const u8{ "\u{2502}", "\u{2503}" };

const row_indent: f32 = 15.0;
const padding_x: f32 = 5.0;
const row_step: f32 = row_indent + padding_x;
const guide_inset: f32 = 7.0;
const tick_offset: f32 = row_indent;
const elbow: f32 = 4.0;
const icon_size: f32 = 14.0;
const icon_gap: f32 = 6.0;
const desc_gap: f32 = 16.0;
const highlight_overhang: f32 = 4.0;
const highlight_radius: f32 = 4.0;
const row_padding_y: f32 = 2.0;
const title_gap: f32 = 8.0;
const title_size_delta: f32 = 2.0;
const line_height_factor: f32 = 1.3;
const muted_alpha: f32 = 0.65;
const guide_alpha: f32 = 0.6;

const ParsedRow = struct {
    name: []const u8,
    css_class: ?[]const u8 = null,
    icon: ?[]const u8 = null,
    description: ?[]const u8 = null,
};

/// Parses preprocessed treeView text. Every returned slice borrows `text` or is
/// allocated in `arena`; callers keep both alive for the model's lifetime.
pub fn parse(arena: Allocator, text: []const u8) !Model {
    const lines = try splitLines(arena, text);
    var header_index: ?usize = null;
    for (lines, 0..) |line, index| {
        const header_text = mem.trim(u8, stripComment(line), " \t");
        if (header_text.len == 0) continue;
        if (!mem.eql(u8, header_text, "treeView-beta")) return error.InvalidSyntax;
        header_index = index;
        break;
    }
    const header = header_index orelse return error.InvalidSyntax;
    const prepared = try preprocessBoxDrawing(arena, lines[header + 1 ..]);
    return parsePrepared(arena, prepared);
}

fn splitLines(arena: Allocator, text: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (start <= text.len) {
        const end = mem.findScalarPos(u8, text, start, '\n') orelse text.len;
        var line = text[start..end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        try lines.append(arena, line);
        if (end == text.len) break;
        start = end + 1;
    }
    return lines.toOwnedSlice(arena);
}

fn trimmed(line: []const u8) []const u8 {
    return mem.trim(u8, line, " \t");
}

fn isCommentLine(line: []const u8) bool {
    return mem.startsWith(u8, trimmed(line), "%%");
}

const metadata_prefixes = [_][]const u8{ "accTitle", "accDescr" };

fn isMetadataLine(line: []const u8) bool {
    const t = trimmed(line);
    if (mem.startsWith(u8, t, "title") and t.len > 5 and (t[5] == ' ' or t[5] == '\t')) {
        return true;
    }
    for (metadata_prefixes) |prefix| {
        if (!mem.startsWith(u8, t, prefix)) continue;
        const rest = mem.trimStart(u8, t[prefix.len..], " \t");
        if (rest.len > 0 and rest[0] == ':') return true;
    }
    return false;
}

fn passes(line: []const u8) bool {
    return trimmed(line).len == 0 or isCommentLine(line) or isMetadataLine(line);
}

fn startsWithAny(text: []const u8, list: []const []const u8) bool {
    for (list) |prefix| {
        if (mem.startsWith(u8, text, prefix)) return true;
    }
    return false;
}

fn boxCharLenAt(text: []const u8, index: usize) ?usize {
    for (box_chars) |ch| {
        if (mem.startsWith(u8, text[index..], ch)) return ch.len;
    }
    return null;
}

fn containsBoxChar(text: []const u8) bool {
    for (box_chars) |ch| {
        if (mem.find(u8, text, ch) != null) return true;
    }
    return false;
}

fn decorationOnly(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == ' ' or line[i] == '\t') {
            i += 1;
            continue;
        }
        if (startsWithAny(line[i..], &vertical_chars)) {
            i += 3;
            continue;
        }
        return false;
    }
    return true;
}

fn boxOnly(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == ' ' or line[i] == '\t') {
            i += 1;
            continue;
        }
        if (boxCharLenAt(line, i)) |len| {
            i += len;
            continue;
        }
        return false;
    }
    return true;
}

fn expandTabs(arena: Allocator, line: []const u8) ![]const u8 {
    var tab_count: usize = 0;
    for (line) |byte| {
        if (byte == '\t') tab_count += 1;
    }
    if (tab_count == 0) return line;
    const out = try arena.alloc(u8, line.len + tab_count * 3);
    var n: usize = 0;
    for (line) |byte| {
        if (byte == '\t') {
            @memset(out[n .. n + 4], ' ');
            n += 4;
        } else {
            out[n] = byte;
            n += 1;
        }
    }
    return out[0..n];
}

const BranchAt = struct {
    column: usize,
    byte_index: usize,
};

fn nextCharEnd(text: []const u8, index: usize) usize {
    if (text[index] < 0x80) return index + 1;
    const len: usize = std.unicode.utf8ByteSequenceLength(text[index]) catch return index + 1;
    return @min(index + len, text.len);
}

fn findBranch(line: []const u8) ?BranchAt {
    var i: usize = 0;
    var column: usize = 0;
    while (i < line.len) {
        if (startsWithAny(line[i..], &branch_chars)) {
            return .{ .column = column, .byte_index = i };
        }
        i = nextCharEnd(line, i);
        column += 1;
    }
    return null;
}

fn roundDiv(value: usize, divisor: usize) usize {
    return (value + divisor / 2) / divisor;
}

/// Converts box-drawing rows into four-space indented rows. Indent-only input
/// is returned unchanged. All returned slices borrow `lines` or are allocated
/// in `arena`.
fn preprocessBoxDrawing(
    arena: Allocator,
    lines: []const []const u8,
) ![]const []const u8 {
    var has_box = false;
    for (lines) |line| {
        if (passes(line) or decorationOnly(line)) continue;
        if (containsBoxChar(line)) {
            has_box = true;
            break;
        }
    }
    if (!has_box) return lines;

    const expanded = try arena.alloc([]const u8, lines.len);
    for (lines, 0..) |line, index| {
        expanded[index] = if (passes(line)) line else try expandTabs(arena, line);
    }
    var segment_width: usize = 4;
    for (expanded) |line| {
        if (passes(line) or decorationOnly(line)) continue;
        if (findBranch(line)) |branch| {
            if (branch.column > 0) {
                segment_width = branch.column;
                break;
            }
        }
    }

    var out: std.ArrayList([]const u8) = .empty;
    for (lines, 0..) |original, index| {
        const line = expanded[index];
        if (passes(original)) {
            try out.append(arena, original);
            continue;
        }
        if (decorationOnly(line)) continue;
        if (findBranch(line)) |branch| {
            var pos = branch.byte_index + 3;
            while (pos < line.len and startsWithAny(line[pos..], &dash_chars)) pos += 3;
            while (pos < line.len and line[pos] == ' ') pos += 1;
            const content = mem.trimEnd(u8, line[pos..], " \t");
            if (content.len == 0) return error.InvalidSyntax;
            const depth = roundDiv(branch.column, segment_width) + 1;
            const indent_len = depth * 4;
            const converted = try arena.alloc(u8, indent_len + content.len);
            @memset(converted[0..indent_len], ' ');
            @memcpy(converted[indent_len..], content);
            try out.append(arena, converted);
            continue;
        }
        if (boxOnly(line)) continue;
        if (containsBoxChar(line)) {
            try out.append(arena, original);
            continue;
        }
        if (line.len > 0 and (line[0] == ' ' or line[0] == '\t')) return error.InvalidSyntax;
        try out.append(arena, original);
    }
    return out.toOwnedSlice(arena);
}

fn parsePrepared(arena: Allocator, lines: []const []const u8) !Model {
    var model: Model = .{};
    var nodes: std.ArrayList(Node) = .empty;
    var stack: std.ArrayList(u32) = .empty;
    for (lines) |raw_line| {
        const stripped = mem.trimEnd(u8, stripComment(raw_line), " \t");
        const indent = countIndent(stripped);
        const content = stripped[indent..];
        if (content.len == 0) continue;
        if (nodes.items.len == 0 and parseMetadataLine(content, &model)) continue;
        const parsed = try parseNodeContent(content);
        const is_directory = mem.endsWith(u8, parsed.name, "/");
        const name = if (is_directory) parsed.name[0 .. parsed.name.len - 1] else parsed.name;
        while (stack.items.len > 0) {
            const top = stack.items[stack.items.len - 1];
            if (nodes.items[top].indent < indent) break;
            _ = stack.pop();
        }
        var parent: u32 = no_parent;
        var depth: u32 = 0;
        if (stack.items.len > 0) {
            parent = stack.items[stack.items.len - 1];
            depth = nodes.items[parent].depth + 1;
        }
        const index: u32 = @intCast(nodes.items.len);
        try nodes.append(arena, .{
            .name = name,
            .node_type = if (is_directory) .directory else .file,
            .indent = indent,
            .depth = depth,
            .parent = parent,
            .css_class = parsed.css_class,
            .icon = parsed.icon,
            .description = parsed.description,
        });
        try stack.append(arena, index);
    }
    model.nodes = try nodes.toOwnedSlice(arena);
    return model;
}

fn parseMetadataLine(content: []const u8, model: *Model) bool {
    if (mem.startsWith(u8, content, "title") and
        content.len > 5 and (content[5] == ' ' or content[5] == '\t'))
    {
        const value = mem.trim(u8, content[5..], " \t");
        if (value.len > 0) model.title = value;
        return true;
    }
    for (metadata_prefixes) |prefix| {
        if (!mem.startsWith(u8, content, prefix)) continue;
        const rest = mem.trimStart(u8, content[prefix.len..], " \t");
        if (rest.len == 0 or rest[0] != ':') continue;
        const value = mem.trim(u8, rest[1..], " \t");
        if (value.len > 0) {
            if (mem.eql(u8, prefix, "accTitle")) {
                model.acc_title = value;
            } else {
                model.acc_descr = value;
            }
        }
        return true;
    }
    return false;
}

fn countIndent(line: []const u8) u32 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return @intCast(i);
}

/// Drops a trailing `%%` comment. A leading quoted name is skipped so a `%%`
/// inside it survives.
fn stripComment(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i < line.len and (line[i] == '"' or line[i] == '\'')) {
        const quote = line[i];
        i += 1;
        while (i < line.len and line[i] != quote) i += 1;
        if (i < line.len) i += 1;
    }
    while (i + 1 < line.len) : (i += 1) {
        if (line[i] == '%' and line[i + 1] == '%') return line[0..i];
    }
    return line;
}

fn annotationAt(content: []const u8, pos: usize) bool {
    if (pos >= content.len) return false;
    const rest = content[pos..];
    return mem.startsWith(u8, rest, ":::") or
        mem.startsWith(u8, rest, "icon(") or
        mem.startsWith(u8, rest, "##");
}

fn isClassChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
}

fn parseNodeContent(content: []const u8) !ParsedRow {
    var parsed: ParsedRow = .{ .name = "" };
    var pos: usize = 0;
    if (content[0] == '"' or content[0] == '\'') {
        const quote = content[0];
        const close = mem.findScalar(u8, content[1..], quote) orelse return error.InvalidSyntax;
        parsed.name = content[1 .. 1 + close];
        pos = 1 + close + 1;
    } else {
        var end = content.len;
        var i: usize = 0;
        while (i < content.len) {
            if (content[i] == ' ' or content[i] == '\t') {
                var j = i + 1;
                while (j < content.len and (content[j] == ' ' or content[j] == '\t')) j += 1;
                if (annotationAt(content, j)) {
                    end = i;
                    break;
                }
                i = j;
            } else {
                i += 1;
            }
        }
        parsed.name = mem.trimEnd(u8, content[0..end], " \t");
        pos = end;
    }
    while (pos < content.len) {
        while (pos < content.len and (content[pos] == ' ' or content[pos] == '\t')) pos += 1;
        if (pos >= content.len) break;
        if (mem.startsWith(u8, content[pos..], ":::")) {
            pos += 3;
            while (pos < content.len and (content[pos] == ' ' or content[pos] == '\t')) pos += 1;
            const start = pos;
            while (pos < content.len and isClassChar(content[pos])) pos += 1;
            if (pos == start) return error.InvalidSyntax;
            parsed.css_class = content[start..pos];
            continue;
        }
        if (mem.startsWith(u8, content[pos..], "icon(")) {
            const after = content[pos + "icon(".len ..];
            const close = mem.findScalar(u8, after, ')') orelse return error.InvalidSyntax;
            const raw = mem.trim(u8, after[0..close], " \t");
            parsed.icon = if (raw.len == 0) "none" else raw;
            pos = pos + "icon(".len + close + 1;
            continue;
        }
        if (mem.startsWith(u8, content[pos..], "##")) {
            const value = mem.trim(u8, content[pos + 2 ..], " \t");
            parsed.description = if (value.len == 0) null else value;
            pos = content.len;
            continue;
        }
        return error.InvalidSyntax;
    }
    return parsed;
}

const TreeLinks = struct {
    first_child: []i32,
    next_sibling: []i32,
};

const WidthInfo = struct {
    desc_x: f32,
    content_width: f32,
};

const Counts = struct {
    items: usize,
    guide_ops: usize,
};

const Frame = struct {
    nodes: []const Node,
    links: TreeLinks,
    width: WidthInfo,
    origin_x: f32,
    origin_y: f32,
    row_height: f32,
    view_w: f32,
};

/// Builds the scene for a parsed treeView: a pre-order row list with
/// indentation guides, simple file/folder markers, and optional highlights.
pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    const nodes = model.nodes;
    const links = try buildLinks(arena, nodes);
    const pad = th.diagram_padding;
    const row_height = th.font_size * th.label_line_height + 2.0 * row_padding_y;
    const title_size = th.font_size + title_size_delta;
    const title_line_height = title_size * line_height_factor;
    const title_band: f32 = if (model.title != null) title_line_height + title_gap else 0.0;
    const width = measureWidths(nodes, model, opts, title_size);
    const origin_x = pad + highlight_overhang;
    const origin_y = pad + title_band;
    const view_w = origin_x + width.content_width + highlight_overhang + pad;
    const view_h = origin_y + @as(f32, @floatFromInt(nodes.len)) * row_height + pad;
    const frame: Frame = .{
        .nodes = nodes,
        .links = links,
        .width = width,
        .origin_x = origin_x,
        .origin_y = origin_y,
        .row_height = row_height,
        .view_w = view_w,
    };

    const counts = countItems(nodes, links);
    const title_count: usize = if (model.title != null) 1 else 0;
    const items = try arena.alloc(scene.Item, counts.items + title_count);
    const ops_pool = try arena.alloc(scene.PathOp, counts.guide_ops);
    var item_index: usize = 0;
    var op_index: usize = 0;
    if (model.title) |title| {
        items[item_index] = .{ .text = .{
            .pos = .{ .x = view_w / 2.0, .y = pad + title_line_height / 2.0 },
            .text = title,
            .size = title_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        item_index += 1;
    }
    emitHighlights(items, &item_index, frame, th);
    emitGuides(items, &item_index, ops_pool, &op_index, frame, th);
    emitRows(items, &item_index, frame, th);
    std.debug.assert(item_index == items.len);
    std.debug.assert(op_index == ops_pool.len);

    return .{
        .view_box = .{ .x = 0, .y = 0, .w = view_w, .h = view_h },
        .items = items,
        .background = th.background,
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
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
    for (nodes, 0..) |node, i| {
        if (node.parent == no_parent) {
            if (node.depth != 0) return error.InvalidModel;
            continue;
        }
        if (node.parent >= i) return error.InvalidModel;
        const p: usize = @intCast(node.parent);
        if (node.depth != nodes[p].depth + 1) return error.InvalidModel;
        if (first_child[p] < 0) {
            first_child[p] = @intCast(i);
        } else {
            next_sibling[@intCast(last_child[p])] = @intCast(i);
        }
        last_child[p] = @intCast(i);
    }
    return .{ .first_child = first_child, .next_sibling = next_sibling };
}

fn measureWidths(
    nodes: []const Node,
    model: Model,
    opts: Options,
    title_size: f32,
) WidthInfo {
    const font_size = opts.theme.font_size;
    var max_label_right: f32 = 0;
    var max_desc_width: f32 = 0;
    var has_desc = false;
    for (nodes) |node| {
        const bold = node.node_type == .directory;
        const label_width = opts.measurer.width(node.name, font_size, .{ .bold = bold });
        const label_x = @as(f32, @floatFromInt(node.depth)) * row_step + icon_size + icon_gap;
        max_label_right = @max(max_label_right, label_x + label_width);
        if (node.description) |desc| {
            if (desc.len > 0) {
                has_desc = true;
                const measured = opts.measurer.width(desc, font_size, .{});
                max_desc_width = @max(max_desc_width, measured);
            }
        }
    }
    const desc_x: f32 = if (has_desc) max_label_right + desc_gap else 0;
    var content_width = if (has_desc)
        @max(max_label_right, desc_x + max_desc_width)
    else
        max_label_right;
    if (model.title) |title| {
        const measured = opts.measurer.width(title, title_size, .{ .bold = true });
        content_width = @max(content_width, measured);
    }
    return .{ .desc_x = desc_x, .content_width = content_width };
}

fn countItems(nodes: []const Node, links: TreeLinks) Counts {
    var items: usize = 0;
    var guide_ops: usize = 0;
    for (nodes, 0..) |node, i| {
        if (isHighlight(node.css_class)) items += 1;
        if (!iconSuppressed(node.icon)) items += 1;
        if (node.name.len > 0) items += 1;
        if (node.description) |desc| {
            if (desc.len > 0) items += 1;
        }
        const first = links.first_child[i];
        if (first < 0) continue;
        var count: usize = 0;
        var child = first;
        while (child >= 0) {
            count += 1;
            child = links.next_sibling[@intCast(child)];
        }
        items += 1;
        guide_ops += 2 * count + 2;
    }
    return .{ .items = items, .guide_ops = guide_ops };
}

fn isHighlight(css_class: ?[]const u8) bool {
    const value = css_class orelse return false;
    return mem.eql(u8, value, "highlight");
}

fn iconSuppressed(icon: ?[]const u8) bool {
    const value = icon orelse return false;
    return mem.eql(u8, value, "none");
}

fn rowCenter(origin_y: f32, row_height: f32, row: usize) f32 {
    return origin_y + (@as(f32, @floatFromInt(row)) + 0.5) * row_height;
}

fn emitHighlights(
    items: []scene.Item,
    item_index: *usize,
    frame: Frame,
    th: Theme,
) void {
    const pad = th.diagram_padding;
    for (frame.nodes, 0..) |node, i| {
        if (!isHighlight(node.css_class)) continue;
        const top = frame.origin_y + @as(f32, @floatFromInt(i)) * frame.row_height;
        const x = frame.origin_x + @as(f32, @floatFromInt(node.depth)) * row_step -
            highlight_overhang;
        const right = frame.view_w - pad;
        items[item_index.*] = .{ .rect = .{
            .rect = .{
                .x = x,
                .y = top + 1.0,
                .w = right - x,
                .h = frame.row_height - 2.0,
            },
            .radius = highlight_radius,
            .paint = .{ .fill = th.secondary_color },
        } };
        item_index.* += 1;
    }
}

fn emitGuides(
    items: []scene.Item,
    item_index: *usize,
    ops_pool: []scene.PathOp,
    op_index: *usize,
    frame: Frame,
    th: Theme,
) void {
    for (frame.nodes, 0..) |node, i| {
        const first = frame.links.first_child[i];
        if (first < 0) continue;
        var count: usize = 0;
        var child = first;
        var last: usize = 0;
        while (child >= 0) {
            last = @intCast(child);
            count += 1;
            child = frame.links.next_sibling[last];
        }
        const op_count = 2 * count + 2;
        const ops = ops_pool[op_index.*..][0..op_count];
        op_index.* += op_count;
        writeGuide(ops, frame, node.depth, i, first, last);
        items[item_index.*] = .{ .path = .{
            .ops = ops,
            .paint = .{
                .stroke = .{
                    .r = th.line_color.r,
                    .g = th.line_color.g,
                    .b = th.line_color.b,
                    .a = guide_alpha,
                },
                .stroke_width = th.stroke_width,
                .line_join = .round,
            },
        } };
        item_index.* += 1;
    }
}

fn writeGuide(
    ops: []scene.PathOp,
    frame: Frame,
    depth: u32,
    row: usize,
    first: i32,
    last: usize,
) void {
    const depth_f: f32 = @floatFromInt(depth);
    const gx = frame.origin_x + depth_f * row_step + guide_inset;
    const tick = frame.origin_x + depth_f * row_step + tick_offset;
    const y_start = frame.origin_y +
        (@as(f32, @floatFromInt(row)) + 1.0) * frame.row_height - 2.0;
    const last_y = rowCenter(frame.origin_y, frame.row_height, last);
    const r = @min(elbow, tick - gx);
    ops[0] = .{ .move_to = .{ .x = gx, .y = y_start } };
    ops[1] = .{ .line_to = .{ .x = gx, .y = last_y - r } };
    ops[2] = .{ .quad_to = .{
        .ctrl = .{ .x = gx, .y = last_y },
        .to = .{ .x = gx + r, .y = last_y },
    } };
    ops[3] = .{ .line_to = .{ .x = tick, .y = last_y } };
    var write_pos: usize = 4;
    var child = first;
    while (child >= 0) : (child = frame.links.next_sibling[@intCast(child)]) {
        const ci: usize = @intCast(child);
        if (ci == last) break;
        const cy = rowCenter(frame.origin_y, frame.row_height, ci);
        ops[write_pos] = .{ .move_to = .{ .x = gx, .y = cy } };
        ops[write_pos + 1] = .{ .line_to = .{ .x = tick, .y = cy } };
        write_pos += 2;
    }
    std.debug.assert(write_pos == ops.len);
}

fn emitRows(items: []scene.Item, item_index: *usize, frame: Frame, th: Theme) void {
    const font_size = th.font_size;
    const muted: scene.Color = .{
        .r = th.text_color.r,
        .g = th.text_color.g,
        .b = th.text_color.b,
        .a = muted_alpha,
    };
    for (frame.nodes, 0..) |node, i| {
        const cy = rowCenter(frame.origin_y, frame.row_height, i);
        const icon_x = frame.origin_x + @as(f32, @floatFromInt(node.depth)) * row_step;
        if (!iconSuppressed(node.icon)) {
            items[item_index.*] = iconItem(node, icon_x, cy, th);
            item_index.* += 1;
        }
        if (node.name.len > 0) {
            const bold = node.node_type == .directory;
            items[item_index.*] = .{ .text = .{
                .pos = .{ .x = icon_x + icon_size + icon_gap, .y = cy },
                .text = node.name,
                .size = font_size,
                .anchor = .start,
                .baseline = .middle,
                .weight = if (bold) .bold else .normal,
                .color = th.text_color,
            } };
            item_index.* += 1;
        }
        if (node.description) |desc| {
            if (desc.len > 0) {
                items[item_index.*] = .{ .text = .{
                    .pos = .{ .x = frame.origin_x + frame.width.desc_x, .y = cy },
                    .text = desc,
                    .size = font_size,
                    .anchor = .start,
                    .baseline = .middle,
                    .color = muted,
                } };
                item_index.* += 1;
            }
        }
    }
}

fn iconItem(node: Node, icon_x: f32, center_y: f32, th: Theme) scene.Item {
    if (node.icon != null) {
        return .{ .ellipse = .{
            .rect = .{
                .x = icon_x,
                .y = center_y - icon_size / 2.0,
                .w = icon_size,
                .h = icon_size,
            },
            .paint = .{
                .fill = th.secondary_color,
                .stroke = th.secondary_border,
                .stroke_width = th.stroke_width,
            },
        } };
    }
    if (node.node_type == .directory) {
        return .{ .rect = .{
            .rect = .{
                .x = icon_x,
                .y = center_y - icon_size / 2.0 + 2.0,
                .w = icon_size,
                .h = icon_size - 4.0,
            },
            .radius = 2.0,
            .paint = .{
                .fill = th.primary_color,
                .stroke = th.primary_border,
                .stroke_width = th.stroke_width,
            },
        } };
    }
    return .{ .rect = .{
        .rect = .{
            .x = icon_x + 2.0,
            .y = center_y - icon_size / 2.0 + 0.5,
            .w = icon_size - 4.0,
            .h = icon_size - 1.0,
        },
        .radius = 1.5,
        .paint = .{
            .fill = th.background,
            .stroke = th.line_color,
            .stroke_width = th.stroke_width,
        },
    } };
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

fn expectInvalid(arena: Allocator, source: []const u8) !void {
    try std.testing.expectError(error.InvalidSyntax, parse(arena, source));
}

fn expectInsidePoint(point: scene.Point, box: scene.Rect) !void {
    const epsilon: f32 = 0.01;
    try std.testing.expect(point.isFinite());
    try std.testing.expect(point.x >= box.x - epsilon);
    try std.testing.expect(point.x <= box.x + box.w + epsilon);
    try std.testing.expect(point.y >= box.y - epsilon);
    try std.testing.expect(point.y <= box.y + box.h + epsilon);
}

fn expectInsideRect(rect: scene.Rect, box: scene.Rect) !void {
    const epsilon: f32 = 0.01;
    try std.testing.expect(rect.isFinite());
    try std.testing.expect(rect.x >= box.x - epsilon);
    try std.testing.expect(rect.y >= box.y - epsilon);
    try std.testing.expect(rect.x + rect.w <= box.x + box.w + epsilon);
    try std.testing.expect(rect.y + rect.h <= box.y + box.h + epsilon);
}

fn checkScene(sc: scene.Scene, opts: Options) !void {
    const box = sc.view_box;
    try std.testing.expect(box.isFinite());
    try std.testing.expect(box.w > 0);
    try std.testing.expect(box.h > 0);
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
    try std.testing.expect(left >= box.x - epsilon);
    try std.testing.expect(left + width <= box.x + box.w + epsilon);
    const half_height = t.size * 0.6;
    try std.testing.expect(t.pos.y - half_height >= box.y - epsilon);
    try std.testing.expect(t.pos.y + half_height <= box.y + box.h + epsilon);
}

fn checkRenderedSvg(arena: Allocator, source: []const u8, opts: Options) !void {
    const model = try parse(arena, source);
    const sc = try layout(arena, model, opts);
    try checkScene(sc, opts);
    const buffer = try arena.alloc(u8, 1 << 20);
    var writer: std.Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    const rendered = writer.buffered();
    try std.testing.expectStringStartsWith(rendered, "<svg xmlns=");
    try std.testing.expectStringEndsWith(rendered, "</svg>");
    for (model.nodes) |node| {
        if (node.name.len > 0) {
            try std.testing.expect(mem.find(u8, rendered, node.name) != null);
        }
        if (node.description) |desc| {
            if (desc.len > 0) try std.testing.expect(mem.find(u8, rendered, desc) != null);
        }
    }
    const again = try renderScene(arena, source, opts);
    const buffer2 = try arena.alloc(u8, 1 << 20);
    var writer2: std.Io.Writer = .fixed(buffer2);
    try svg_mod.write(&again, &writer2);
    try std.testing.expectEqualStrings(rendered, writer2.buffered());
}

test "every treeview docs example parses, renders, and is deterministic" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs_json = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "corpus/mermaid-12.1.0/docs/treeview-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const examples = parsed.array.items;
    try std.testing.expectEqual(@as(usize, 13), examples.len);
    for (examples) |example| {
        try checkRenderedSvg(arena, testStripFrontmatter(example.string), .{});
    }
}

test "docs examples expose box conversion, annotations, and metadata" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs_json = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "corpus/mermaid-12.1.0/docs/treeview-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const examples = parsed.array.items;
    var models: std.ArrayList(Model) = .empty;
    for (examples) |example| {
        try models.append(arena, try parse(arena, testStripFrontmatter(example.string)));
    }

    // Example 0: box-drawing rows convert to a tree.
    const basic = models.items[0];
    try std.testing.expectEqual(@as(usize, 5), basic.nodes.len);
    try std.testing.expectEqualStrings("src", basic.nodes[0].name);
    try std.testing.expectEqual(NodeType.directory, basic.nodes[0].node_type);
    try std.testing.expectEqual(@as(u32, 0), basic.nodes[0].depth);
    try std.testing.expectEqualStrings("index.ts", basic.nodes[1].name);
    try std.testing.expectEqual(@as(u32, 1), basic.nodes[1].depth);
    try std.testing.expectEqualStrings("utils.ts", basic.nodes[2].name);
    try std.testing.expectEqual(@as(u32, 1), basic.nodes[2].depth);
    try std.testing.expectEqualStrings("package.json", basic.nodes[3].name);
    try std.testing.expectEqual(@as(u32, 0), basic.nodes[3].depth);
    try std.testing.expectEqualStrings("README.md", basic.nodes[4].name);

    // Example 1: annotations and highlights.
    const annotated = models.items[1];
    try std.testing.expectEqual(@as(usize, 6), annotated.nodes.len);
    try std.testing.expectEqualStrings("App.tsx", annotated.nodes[1].name);
    try std.testing.expectEqualStrings("highlight", annotated.nodes[1].css_class.?);
    try std.testing.expectEqualStrings("logos:react", annotated.nodes[1].icon.?);
    try std.testing.expectEqualStrings("main component", annotated.nodes[1].description.?);
    try std.testing.expectEqualStrings("entry point", annotated.nodes[2].description.?);
    try std.testing.expectEqualStrings(".env", annotated.nodes[3].name);
    try std.testing.expectEqualStrings("environment variables", annotated.nodes[3].description.?);
    try std.testing.expectEqual(@as(usize, 6), annotated.nodes.len);

    // Example 2: deep box-drawing tree.
    const deep = models.items[2];
    try std.testing.expectEqual(@as(usize, 9), deep.nodes.len);
    try std.testing.expectEqual(@as(u32, 3), deep.nodes[3].depth);
    try std.testing.expectEqual(@as(u32, 2), deep.nodes[3].parent);
    try std.testing.expectEqual(@as(u32, 1), deep.nodes[5].parent);
    try std.testing.expectEqualStrings("parser", deep.nodes[6].name);
    try std.testing.expectEqual(@as(u32, 1), deep.nodes[6].depth);
    try std.testing.expectEqual(@as(u32, 6), deep.nodes[7].parent);

    // Examples 3-4: indent format.
    const indented = models.items[3];
    try std.testing.expectEqual(@as(usize, 4), indented.nodes.len);
    try std.testing.expectEqual(@as(u32, 1), indented.nodes[1].depth);
    try std.testing.expectEqualStrings("highlight", indented.nodes[1].css_class.?);
    const described = models.items[4];
    try std.testing.expectEqualStrings("app entry point", described.nodes[1].description.?);
    try std.testing.expectEqualStrings("runtime configuration", described.nodes[2].description.?);
    try std.testing.expectEqualStrings("project manifest", described.nodes[3].description.?);

    // Example 7: explicit icon annotation.
    try std.testing.expectEqualStrings("logos:react", models.items[7].nodes[1].icon.?);
    // Example 8: icon(none) is preserved.
    try std.testing.expectEqualStrings("none", models.items[8].nodes[1].icon.?);

    // Example 9: nested rows with a directory root line.
    const project = models.items[9];
    try std.testing.expectEqual(@as(usize, 7), project.nodes.len);
    try std.testing.expectEqualStrings("my-project", project.nodes[0].name);
    try std.testing.expectEqualStrings("src", project.nodes[1].name);
    try std.testing.expectEqual(@as(u32, 2), project.nodes[2].depth);
    try std.testing.expectEqualStrings("highlight", project.nodes[2].css_class.?);
    try std.testing.expectEqualStrings("Dockerfile", project.nodes[5].name);

    // Examples 10-11: quoted names and emoji names.
    const quoted = models.items[10];
    try std.testing.expectEqual(@as(usize, 4), quoted.nodes.len);
    try std.testing.expectEqualStrings("packages", quoted.nodes[0].name);
    try std.testing.expectEqualStrings("mermaid", quoted.nodes[1].name);
    try std.testing.expectEqualStrings("src", quoted.nodes[2].name);
    try std.testing.expectEqual(@as(u32, 1), quoted.nodes[3].depth);
    const emoji = models.items[11];
    try std.testing.expectEqual(@as(usize, 7), emoji.nodes.len);
    try std.testing.expectEqualStrings("🚀 rocket-app", emoji.nodes[0].name);
    try std.testing.expectEqualStrings("📦 packages", emoji.nodes[1].name);
    try std.testing.expectEqualStrings("📝 README.md", emoji.nodes[5].name);
}

test "box-drawing variants: heavy glyphs, dashes, tabs, and decoration rows" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const heavy = "treeView-beta\nroot/\n┣━━ src/\n┃   ┗━━ index.js\n" ++
        "┗━━ README.md\n";
    const heavy_model = try parse(arena, heavy);
    try std.testing.expectEqual(@as(usize, 4), heavy_model.nodes.len);
    try std.testing.expectEqual(@as(u32, 2), heavy_model.nodes[2].depth);
    try std.testing.expectEqual(@as(u32, 1), heavy_model.nodes[3].depth);

    const dashes = "treeView-beta\nroot/\n├─── a.txt\n├──b.txt\n└─ c.txt\n";
    const dash_model = try parse(arena, dashes);
    try std.testing.expectEqual(@as(usize, 4), dash_model.nodes.len);
    for (dash_model.nodes[1..]) |node| try std.testing.expectEqual(@as(u32, 1), node.depth);

    const tabbed = "treeView-beta\n├── src/\n\t├── index.ts\n\t└── utils.ts\n";
    const tab_model = try parse(arena, tabbed);
    try std.testing.expectEqual(@as(usize, 3), tab_model.nodes.len);
    try std.testing.expectEqual(@as(u32, 0), tab_model.nodes[0].depth);
    try std.testing.expectEqual(@as(u32, 1), tab_model.nodes[1].depth);
    try std.testing.expectEqual(@as(u32, 1), tab_model.nodes[2].depth);

    const decoration = "treeView-beta\n├── a.txt\n│\n└── b.txt\n";
    const deco_model = try parse(arena, decoration);
    try std.testing.expectEqual(@as(usize, 2), deco_model.nodes.len);

    const comments = "treeView-beta\n%% leading\n├── a.txt %% node comment\n\n" ++
        "└── b.txt\n";
    const comment_model = try parse(arena, comments);
    try std.testing.expectEqual(@as(usize, 2), comment_model.nodes.len);
    try std.testing.expectEqualStrings("a.txt", comment_model.nodes[0].name);
}

test "annotation grammar matches the treeview parser specs" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "treeView-beta\n" ++
        "├── \"my file.js\"\n" ++
        "├── 'my folder/'\n" ++
        "├── \"\"\n" ++
        "├── file.ts :::my-class\n" ++
        "├── data.bin icon(folder)\n" ++
        "├── App.tsx icon(logos:react)\n" ++
        "├── index.js ## entry point\n" ++
        "├── file.txt ##\n" ++
        "├── index.js icon()\n" ++
        "├── src/ icon(none)\n" ++
        "├── app.ts icon(none) :::highlight ## entry point\n" ++
        "├── My Documents/ :::highlight\n" ++
        "├── my file.ts ## some description\n" ++
        "├── But  _  _ton💓.tsx\n" ++
        "└── index.js  \n";
    const model = try parse(arena, source);
    try std.testing.expectEqual(@as(usize, 15), model.nodes.len);
    try std.testing.expectEqualStrings("my file.js", model.nodes[0].name);
    try std.testing.expectEqualStrings("my folder", model.nodes[1].name);
    try std.testing.expectEqual(NodeType.directory, model.nodes[1].node_type);
    try std.testing.expectEqualStrings("", model.nodes[2].name);
    try std.testing.expectEqualStrings("my-class", model.nodes[3].css_class.?);
    try std.testing.expectEqualStrings("folder", model.nodes[4].icon.?);
    try std.testing.expectEqualStrings("logos:react", model.nodes[5].icon.?);
    try std.testing.expectEqualStrings("entry point", model.nodes[6].description.?);
    try std.testing.expect(model.nodes[7].description == null);
    try std.testing.expectEqualStrings("none", model.nodes[8].icon.?);
    try std.testing.expectEqualStrings("src", model.nodes[9].name);
    try std.testing.expectEqualStrings("none", model.nodes[9].icon.?);
    try std.testing.expectEqualStrings("app.ts", model.nodes[10].name);
    try std.testing.expectEqualStrings("none", model.nodes[10].icon.?);
    try std.testing.expectEqualStrings("highlight", model.nodes[10].css_class.?);
    try std.testing.expectEqualStrings("entry point", model.nodes[10].description.?);
    try std.testing.expectEqualStrings("My Documents", model.nodes[11].name);
    try std.testing.expectEqualStrings("some description", model.nodes[12].description.?);
    try std.testing.expectEqualStrings("But  _  _ton💓.tsx", model.nodes[13].name);
    try std.testing.expectEqualStrings("index.js", model.nodes[14].name);
}

test "metadata lines populate title and accessibility fields" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "treeView-beta\n" ++
        "title My Tree\n" ++
        "accTitle: Accessible Title\n" ++
        "accDescr: A description\n" ++
        "├── file.txt\n";
    const model = try parse(arena, source);
    try std.testing.expectEqualStrings("My Tree", model.title.?);
    try std.testing.expectEqualStrings("Accessible Title", model.acc_title.?);
    try std.testing.expectEqualStrings("A description", model.acc_descr.?);
    try std.testing.expectEqual(@as(usize, 1), model.nodes.len);
    const sc = try layout(arena, model, .{});
    try checkScene(sc, .{});
    try std.testing.expectEqualStrings("Accessible Title", sc.title.?);
    try std.testing.expectEqualStrings("A description", sc.desc.?);
    const buffer = try arena.alloc(u8, 1 << 16);
    var writer: std.Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    try std.testing.expect(mem.find(u8, writer.buffered(), ">My Tree</text>") != null);
    try std.testing.expect(mem.find(u8, writer.buffered(), ">Accessible Title</title>") != null);
    try std.testing.expect(mem.find(u8, writer.buffered(), ">A description</desc>") != null);
}

test "empty, malformed, and invalid input" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectInvalid(arena, "");
    try expectInvalid(arena, "not-a-keyword\nfile\n");
    try expectInvalid(arena, "treeView-beta\n├── \n");
    try expectInvalid(arena, "treeView-beta\nroot/\n├── src/\n│   └── \n");
    try expectInvalid(arena, "treeView-beta\n├── src/\n    index.js\n└── README.md\n");
    try expectInvalid(arena, "treeView-beta\nfile.txt icon(react\n");
    try expectInvalid(arena, "treeView-beta\nfile.txt :::\n");
    try expectInvalid(arena, "treeView-beta\n\"unclosed\n");
    try expectInvalid(arena, "treeView-beta\n\"file.txt\" stray\n");

    // A header with no rows renders a minimal valid scene.
    const empty = try parse(arena, "treeView-beta\n");
    try std.testing.expectEqual(@as(usize, 0), empty.nodes.len);
    const sc = try layout(arena, empty, .{});
    try checkScene(sc, .{});
}

test "generated 100-row tree renders within bounds" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "treeView-beta\n    root/\n");
    for (0..100) |i| {
        const depth = i % 6;
        const indent = 8 + depth * 4;
        for (0..indent) |_| try source.append(arena, ' ');
        const line = try arena.print("node {d} label\n", .{i});
        try source.appendSlice(arena, line);
    }
    const model = try parse(arena, source.items);
    try std.testing.expectEqual(@as(usize, 101), model.nodes.len);
    const sc = try layout(arena, model, .{});
    try checkScene(sc, .{});
    const buffer = try arena.alloc(u8, 1 << 20);
    var writer: std.Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    const rendered = writer.buffered();
    try std.testing.expect(mem.find(u8, rendered, ">node 0 label</text>") != null);
    try std.testing.expect(mem.find(u8, rendered, ">node 99 label</text>") != null);
    const again = try renderScene(arena, source.items, .{});
    try std.testing.expectEqual(sc.items.len, again.items.len);
}
