//! Cynefin map: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0` (`cynefin-beta`, or `cynefin-beta:`): an
//! optional `title`, `accTitle:` and `accDescr:` (single line or `{ ... }`
//! block), domain blocks `complex`, `complicated`, `clear`, `chaotic` and
//! `confusion` with quoted items, and transitions
//! `domain --> domain [: "label"]`. A later block for a domain replaces an
//! earlier one, self-loop transitions are dropped, and `%%` comments are
//! ignored.
//!
//! Layout draws the five fixed zones: a 2x2 quadrant grid (complex top-left,
//! complicated top-right, chaotic bottom-left, clear bottom-right) with a
//! rounded confusion box over the centre, zone titles, item cards, and arrows
//! with labels for transitions. The layout is deterministic; there are no
//! seeded boundary curves like Mermaid's.
//!
//! The model is arena-owned: labels and items borrow `text` or live in
//! `arena`; keep both alive while the model or a scene built from it is used.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");
const text_mod = @import("../text.zig");
const TextMeasurer = text_mod.TextMeasurer;
const theme_mod = @import("../theme.zig");
const Theme = theme_mod.Theme;

pub const Domain = enum(u3) {
    complex,
    complicated,
    clear,
    chaotic,
    confusion,
};

pub const domain_count: usize = 5;

const domain_names = [domain_count][]const u8{
    "complex",
    "complicated",
    "clear",
    "chaotic",
    "confusion",
};

const zone_titles = [domain_count][]const u8{
    "Complex",
    "Complicated",
    "Clear",
    "Chaotic",
    "Confusion",
};

const empty_items: []const []const u8 = &.{};

pub const Transition = struct {
    from: Domain,
    to: Domain,
    label: ?[]const u8 = null,
};

pub const Model = struct {
    title: ?[]const u8 = null,
    acc_title: ?[]const u8 = null,
    acc_descr: ?[]const u8 = null,
    /// Items per domain, indexed by `@intFromEnum(Domain)`.
    items: [domain_count][]const []const u8 = .{
        empty_items,
        empty_items,
        empty_items,
        empty_items,
        empty_items,
    },
    transitions: []const Transition = &.{},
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
    lists: [domain_count]std.ArrayList([]const u8) = .{
        .empty,
        .empty,
        .empty,
        .empty,
        .empty,
    },
    transitions: std.ArrayList(Transition) = .empty,
    active: ?usize = null,

    fn init(arena: Allocator) Parser {
        return .{ .arena = arena };
    }

    fn run(self: *Parser, text: []const u8) !Model {
        var model: Model = .{};
        var lines: LineIterator = .{ .rest = text };
        var header_seen = false;
        while (lines.next()) |raw_line| {
            const trimmed = mem.trim(u8, stripComment(raw_line), " \t");
            if (trimmed.len == 0) continue;
            if (!header_seen) {
                try parseHeader(trimmed);
                header_seen = true;
                continue;
            }
            try self.statement(&model, trimmed, &lines);
        }
        if (!header_seen) return error.InvalidSyntax;
        for (0..domain_count) |index| {
            model.items[index] = try self.lists[index].toOwnedSlice(self.arena);
        }
        model.transitions = try self.transitions.toOwnedSlice(self.arena);
        return model;
    }

    fn statement(self: *Parser, model: *Model, line: []const u8, lines: *LineIterator) !void {
        if (keywordRest(line, "title")) |rest| {
            model.title = try normalize(self.arena, rest);
            return;
        }
        if (try parseAccessibility(self.arena, line, model, lines)) return;
        if (line[0] == '"' or line[0] == '\'') {
            const active = self.active orelse return error.InvalidSyntax;
            const label = try parseQuoted(self.arena, line);
            try self.lists[active].append(self.arena, label);
            return;
        }
        try self.domainLine(line);
    }

    fn domainLine(self: *Parser, line: []const u8) !void {
        var i: usize = 0;
        while (i < line.len and !isBlank(line[i]) and line[i] != '-') i += 1;
        const from = domainIndex(line[0..i]) orelse return error.InvalidSyntax;
        var rest = mem.trimStart(u8, line[i..], " \t");
        if (mem.startsWith(u8, rest, "-->")) {
            rest = mem.trimStart(u8, rest[3..], " \t");
            try self.transition(from, rest);
            return;
        }
        if (rest.len != 0) return error.InvalidSyntax;
        const index = @backingInt(from);
        self.lists[index] = .empty;
        self.active = index;
    }

    fn transition(self: *Parser, from: Domain, rest: []const u8) !void {
        var i: usize = 0;
        while (i < rest.len and !isBlank(rest[i]) and rest[i] != ':' and rest[i] != '-') i += 1;
        const to = domainIndex(rest[0..i]) orelse return error.InvalidDomain;
        var tail = mem.trim(u8, rest[i..], " \t");
        var label: ?[]const u8 = null;
        if (tail.len > 0) {
            if (tail[0] != ':') return error.InvalidSyntax;
            tail = mem.trim(u8, tail[1..], " \t");
            const parsed = try parseQuoted(self.arena, tail);
            label = if (parsed.len == 0) null else parsed;
        }
        if (from == to) return;
        try self.transitions.append(self.arena, .{ .from = from, .to = to, .label = label });
    }
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var parser: Parser = .init(arena);
    return parser.run(text);
}

fn parseHeader(line: []const u8) !void {
    const keyword = "cynefin-beta";
    if (!mem.startsWith(u8, line, keyword)) return error.InvalidSyntax;
    var rest = line[keyword.len..];
    if (rest.len > 0 and rest[0] == ':') rest = rest[1..];
    if (rest.len > 0 and !isBlank(rest[0])) return error.InvalidSyntax;
    if (mem.trim(u8, rest, " \t").len != 0) return error.InvalidSyntax;
}

fn parseAccessibility(
    arena: Allocator,
    line: []const u8,
    model: *Model,
    lines: *LineIterator,
) !bool {
    if (mem.startsWith(u8, line, "accTitle")) {
        const after = mem.trim(u8, line["accTitle".len..], " \t");
        if (after.len > 0 and after[0] == ':') {
            model.acc_title = try normalize(arena, after[1..]);
            return true;
        }
    }
    if (mem.startsWith(u8, line, "accDescr")) {
        const after = mem.trim(u8, line["accDescr".len..], " \t");
        if (after.len > 0 and after[0] == ':') {
            model.acc_descr = try normalize(arena, after[1..]);
            return true;
        }
        if (after.len > 0 and after[0] == '{') {
            model.acc_descr = try parseAccDescrBlock(arena, after[1..], lines);
            return true;
        }
    }
    return false;
}

fn parseAccDescrBlock(
    arena: Allocator,
    first: []const u8,
    lines: *LineIterator,
) !?[]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    const first_trimmed = mem.trim(u8, first, " \t");
    if (mem.findScalar(u8, first_trimmed, '}')) |close| {
        return normalize(arena, first_trimmed[0..close]);
    }
    if (first_trimmed.len > 0) try appendBlockLine(arena, &buffer, first_trimmed);
    while (lines.next()) |raw_line| {
        const line = mem.trim(u8, stripComment(raw_line), " \t");
        if (mem.findScalar(u8, line, '}')) |close| {
            const tail = mem.trim(u8, line[0..close], " \t");
            if (tail.len > 0) try appendBlockLine(arena, &buffer, tail);
            if (buffer.items.len == 0) return null;
            const descr = try buffer.toOwnedSlice(arena);
            return descr;
        }
        if (line.len > 0) try appendBlockLine(arena, &buffer, line);
    }
    return error.InvalidSyntax;
}

fn appendBlockLine(arena: Allocator, buffer: *std.ArrayList(u8), line: []const u8) !void {
    if (buffer.items.len > 0) try buffer.append(arena, '\n');
    try buffer.appendSlice(arena, line);
}

fn domainIndex(name: []const u8) ?Domain {
    for (domain_names, 0..) |candidate, index| {
        if (mem.eql(u8, name, candidate)) return @fromBackingInt(@intCast(index));
    }
    return null;
}

fn parseQuoted(arena: Allocator, raw: []const u8) ![]const u8 {
    if (raw.len == 0) return error.InvalidSyntax;
    const quote = raw[0];
    if (quote != '"' and quote != '\'') return error.InvalidSyntax;
    var i: usize = 1;
    while (i < raw.len) {
        const byte = raw[i];
        if (byte == '\\') {
            i += 2;
            continue;
        }
        if (byte == quote) break;
        i += 1;
    }
    if (i >= raw.len) return error.InvalidSyntax;
    const tail = mem.trim(u8, raw[i + 1 ..], " \t");
    if (tail.len != 0) return error.InvalidSyntax;
    return unescape(arena, raw[1..i]);
}

fn unescape(arena: Allocator, raw: []const u8) ![]const u8 {
    if (mem.findScalar(u8, raw, '\\') == null) return raw;
    const out = try arena.alloc(u8, raw.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const byte = raw[i];
        if (byte != '\\' or i + 1 >= raw.len) {
            out[n] = byte;
            n += 1;
            i += 1;
            continue;
        }
        i += 1;
        out[n] = switch (raw[i]) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            else => raw[i],
        };
        n += 1;
        i += 1;
    }
    return out[0..n];
}

fn normalize(arena: Allocator, raw: []const u8) !?[]const u8 {
    const trimmed = mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return null;
    const value = try collapse(arena, trimmed);
    return value;
}

fn collapse(arena: Allocator, value: []const u8) ![]const u8 {
    var needs_rewrite = false;
    var i: usize = 0;
    while (i < value.len) {
        if (!isBlank(value[i])) {
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < value.len and isBlank(value[j])) : (j += 1) {}
        if (j - i >= 2) {
            needs_rewrite = true;
            break;
        }
        i = j;
    }
    if (!needs_rewrite) return value;
    const out = try arena.alloc(u8, value.len);
    var n: usize = 0;
    i = 0;
    while (i < value.len) {
        if (!isBlank(value[i])) {
            out[n] = value[i];
            n += 1;
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < value.len and isBlank(value[j])) : (j += 1) {}
        out[n] = ' ';
        n += 1;
        i = j;
    }
    return out[0..n];
}

fn isBlank(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn keywordRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    if (line.len == word.len) return line[word.len..];
    const next = line[word.len];
    if (next != ' ' and next != '\t') return null;
    return line[word.len..];
}

fn stripComment(line: []const u8) []const u8 {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < line.len) {
        const byte = line[i];
        if (quote != 0) {
            if (byte == '\\') {
                i += 2;
                continue;
            }
            if (byte == quote) quote = 0;
            i += 1;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            quote = byte;
            i += 1;
            continue;
        }
        if (byte == '%' and i + 1 < line.len and line[i + 1] == '%') return line[0..i];
        i += 1;
    }
    return line;
}

// --- layout -------------------------------------------------------------

const item_pad_x: f32 = 10;
const item_pad_y: f32 = 4;
const item_gap: f32 = 6;
const head_gap: f32 = 10;
const item_text_max: f32 = 200;
const quad_pad: f32 = 16;
const box_pad_x: f32 = 14;
const box_pad_y: f32 = 10;
const clearance: f32 = 12;
const base_quad_w: f32 = 280;
const base_quad_h: f32 = 200;
const arrow_head_len: f32 = 8;
const arrow_head_half: f32 = 4;
const arrow_gap: f32 = 4;

const Metrics = struct {
    title_size: f32,
    title_height: f32,
    item_size: f32,
    item_line_h: f32,
};

const ItemCard = struct {
    lines: []const []const u8,
    width: f32,
    height: f32,
};

const BlockLayout = struct {
    title: []const u8,
    cards: []const ItemCard,
    width: f32,
    height: f32,
};

const ZoneStyle = struct {
    fill: scene.Color,
    border: scene.Color,
    card_fill: scene.Color,
};

fn hex(rgb: u24) scene.Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
    };
}

fn metricsFor(opts: Options) Metrics {
    const th = opts.theme;
    const title_size = th.font_size;
    const item_size = @max(th.font_size - 3, 10);
    return .{
        .title_size = title_size,
        .title_height = title_size * th.label_line_height,
        .item_size = item_size,
        .item_line_h = item_size * 1.4,
    };
}

fn wrapParagraph(
    arena: Allocator,
    lines: *std.ArrayList([]const u8),
    measurer: TextMeasurer,
    para: []const u8,
    size: f32,
    max_width: f32,
    space_width: f32,
) !void {
    var line_start: usize = 0;
    var line_end: usize = 0;
    var line_width: f32 = 0;
    var has_line = false;
    var i: usize = 0;
    while (i < para.len) {
        while (i < para.len and (para[i] == ' ' or para[i] == '\t')) i += 1;
        if (i >= para.len) break;
        const word_start = i;
        while (i < para.len and para[i] != ' ' and para[i] != '\t') i += 1;
        const word_width = measurer.width(para[word_start..i], size, .{});
        if (has_line and line_width + space_width + word_width <= max_width) {
            line_end = i;
            line_width += space_width + word_width;
            continue;
        }
        if (has_line) {
            try lines.append(arena, para[line_start..line_end]);
            has_line = false;
            line_width = 0;
        }
        if (word_width <= max_width) {
            line_start = word_start;
            line_end = i;
            line_width = word_width;
            has_line = true;
        } else {
            try breakLongWord(arena, lines, measurer, para, word_start, i, size, max_width);
        }
    }
    if (has_line) try lines.append(arena, para[line_start..line_end]);
}

fn breakLongWord(
    arena: Allocator,
    lines: *std.ArrayList([]const u8),
    measurer: TextMeasurer,
    para: []const u8,
    start: usize,
    end: usize,
    size: f32,
    max_width: f32,
) !void {
    var chunk_start = start;
    var width: f32 = 0;
    var i = start;
    while (i < end) {
        const seq_len = std.unicode.utf8ByteSequenceLength(para[i]) catch 1;
        const cp_end = @min(i + seq_len, end);
        const cp_width = measurer.width(para[i..cp_end], size, .{});
        if (width > 0 and width + cp_width > max_width) {
            try lines.append(arena, para[chunk_start..i]);
            chunk_start = i;
            width = 0;
        }
        width += cp_width;
        i = cp_end;
    }
    if (chunk_start < end) try lines.append(arena, para[chunk_start..end]);
}

/// Word-wraps `label` to `max_width`; returns slices borrowing `label`.
fn wrapLines(
    arena: Allocator,
    measurer: TextMeasurer,
    label: []const u8,
    size: f32,
    max_width: f32,
) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    if (label.len == 0 or max_width <= 0) {
        const empty = try lines.toOwnedSlice(arena);
        return empty;
    }
    const space_width = measurer.width(" ", size, .{});
    var para_start: usize = 0;
    while (para_start <= label.len) {
        const para_end = mem.findScalarPos(u8, label, para_start, '\n') orelse label.len;
        try wrapParagraph(
            arena,
            &lines,
            measurer,
            label[para_start..para_end],
            size,
            max_width,
            space_width,
        );
        if (para_end >= label.len) break;
        para_start = para_end + 1;
    }
    const out = try lines.toOwnedSlice(arena);
    return out;
}

fn buildItemCard(
    arena: Allocator,
    measurer: TextMeasurer,
    label: []const u8,
    m: Metrics,
) !ItemCard {
    const natural = measurer.width(label, m.item_size, .{});
    if (natural <= item_text_max) {
        const lines = try arena.alloc([]const u8, 1);
        lines[0] = label;
        return .{
            .lines = lines,
            .width = natural + 2 * item_pad_x,
            .height = m.item_line_h + 2 * item_pad_y,
        };
    }
    const wrapped = try wrapLines(arena, measurer, label, m.item_size, item_text_max);
    var widest: f32 = 0;
    for (wrapped) |line| widest = @max(widest, measurer.width(line, m.item_size, .{}));
    const count: f32 = @floatFromInt(@max(wrapped.len, 1));
    return .{
        .lines = wrapped,
        .width = widest + 2 * item_pad_x,
        .height = count * m.item_line_h + 2 * item_pad_y,
    };
}

fn buildBlock(
    arena: Allocator,
    measurer: TextMeasurer,
    title: []const u8,
    items: []const []const u8,
    m: Metrics,
) !BlockLayout {
    const title_width = measurer.width(title, m.title_size, .{ .bold = true });
    const cards = try arena.alloc(ItemCard, items.len);
    var max_card_w: f32 = 0;
    var cards_height: f32 = 0;
    for (items, 0..) |item, index| {
        const card = try buildItemCard(arena, measurer, item, m);
        cards[index] = card;
        max_card_w = @max(max_card_w, card.width);
        cards_height += card.height;
        if (index + 1 < items.len) cards_height += item_gap;
    }
    const width = @max(title_width, max_card_w);
    const height = m.title_height + if (items.len > 0) head_gap + cards_height else 0;
    return .{ .title = title, .cards = cards, .width = width, .height = height };
}

fn drawBlock(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    block: BlockLayout,
    block_x: f32,
    block_y: f32,
    style: ZoneStyle,
    m: Metrics,
    text_color: scene.Color,
) !void {
    const center_x = block_x + block.width / 2;
    try items.append(arena, .{ .text = .{
        .pos = .{ .x = center_x, .y = block_y + m.title_height / 2 },
        .text = block.title,
        .size = m.title_size,
        .anchor = .middle,
        .baseline = .middle,
        .weight = .bold,
        .color = text_color,
    } });
    var y = block_y + m.title_height + head_gap;
    for (block.cards) |card| {
        const card_x = block_x + (block.width - card.width) / 2;
        try items.append(arena, .{ .rect = .{
            .rect = .{ .x = card_x, .y = y, .w = card.width, .h = card.height },
            .radius = 4,
            .paint = .{
                .fill = style.card_fill,
                .stroke = style.border,
                .stroke_width = 1,
            },
        } });
        for (card.lines, 0..) |line, li| {
            const line_y = y + item_pad_y +
                @as(f32, @floatFromInt(li)) * m.item_line_h + m.item_line_h / 2;
            try items.append(arena, .{ .text = .{
                .pos = .{ .x = center_x, .y = line_y },
                .text = line,
                .size = m.item_size,
                .anchor = .middle,
                .baseline = .middle,
                .color = text_color,
            } });
        }
        y += card.height + item_gap;
    }
}

const Arrow = struct {
    start: scene.Point,
    tip: scene.Point,
    base: scene.Point,
    dir: scene.Point,
};

fn rayExit(center: scene.Point, half_w: f32, half_h: f32, ux: f32, uy: f32) scene.Point {
    var t: f32 = math.inf(f32);
    const ax = @abs(ux);
    const ay = @abs(uy);
    if (ax > 1e-6) t = @min(t, half_w / ax);
    if (ay > 1e-6) t = @min(t, half_h / ay);
    if (!math.isFinite(t)) t = 0;
    return .{ .x = center.x + ux * t, .y = center.y + uy * t };
}

fn arrowBetween(a: scene.Rect, b: scene.Rect) ?Arrow {
    const ca = a.center();
    const cb = b.center();
    const dx = cb.x - ca.x;
    const dy = cb.y - ca.y;
    const len = @sqrt(dx * dx + dy * dy);
    if (len <= 1e-6) return null;
    const ux = dx / len;
    const uy = dy / len;
    const exit_a = rayExit(ca, a.w / 2, a.h / 2, ux, uy);
    const exit_b = rayExit(cb, b.w / 2, b.h / 2, -ux, -uy);
    const start: scene.Point = .{ .x = exit_a.x + ux * arrow_gap, .y = exit_a.y + uy * arrow_gap };
    const tip: scene.Point = .{ .x = exit_b.x - ux * arrow_gap, .y = exit_b.y - uy * arrow_gap };
    const base: scene.Point = .{
        .x = tip.x - ux * arrow_head_len,
        .y = tip.y - uy * arrow_head_len,
    };
    const reach = (tip.x - start.x) * ux + (tip.y - start.y) * uy;
    if (reach <= arrow_head_len) return null;
    return .{ .start = start, .tip = tip, .base = base, .dir = .{ .x = ux, .y = uy } };
}

fn appendArrow(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    arrow: Arrow,
    color: scene.Color,
) !void {
    const line_ops = try arena.alloc(scene.PathOp, 2);
    line_ops[0] = .{ .move_to = arrow.start };
    line_ops[1] = .{ .line_to = arrow.base };
    try items.append(arena, .{ .path = .{
        .ops = line_ops,
        .paint = .{ .stroke = color, .stroke_width = 1.5, .line_cap = .round },
    } });
    const perp: scene.Point = .{ .x = -arrow.dir.y, .y = arrow.dir.x };
    const head_ops = try arena.alloc(scene.PathOp, 4);
    head_ops[0] = .{ .move_to = arrow.tip };
    head_ops[1] = .{ .line_to = .{
        .x = arrow.base.x + perp.x * arrow_head_half,
        .y = arrow.base.y + perp.y * arrow_head_half,
    } };
    head_ops[2] = .{ .line_to = .{
        .x = arrow.base.x - perp.x * arrow_head_half,
        .y = arrow.base.y - perp.y * arrow_head_half,
    } };
    head_ops[3] = .close;
    try items.append(arena, .{ .path = .{ .ops = head_ops, .paint = .{ .fill = color } } });
}

fn appendTransitionLabel(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    opts: Options,
    label: []const u8,
    mid: scene.Point,
    view: scene.Rect,
) !void {
    const th = opts.theme;
    const size = @max(th.font_size - 4, 9);
    const line_h = size * 1.4;
    const lines = try wrapLines(arena, opts.measurer, label, size, item_text_max);
    var widest: f32 = 0;
    for (lines) |line| widest = @max(widest, opts.measurer.width(line, size, .{}));
    const width = widest + 12;
    const height = @as(f32, @floatFromInt(@max(lines.len, 1))) * line_h + 8;
    const max_x = @max(view.x + view.w - width - 2, view.x + 2);
    const max_y = @max(view.y + view.h - height - 2, view.y + 2);
    const x = math.clamp(mid.x - width / 2, view.x + 2, max_x);
    const y = math.clamp(mid.y - height / 2, view.y + 2, max_y);
    try items.append(arena, .{ .rect = .{
        .rect = .{ .x = x, .y = y, .w = width, .h = height },
        .radius = 3,
        .paint = .{
            .fill = th.background,
            .stroke = th.line_color,
            .stroke_width = 1,
        },
    } });
    for (lines, 0..) |line, index| {
        const line_y = y + 4 + @as(f32, @floatFromInt(index)) * line_h + line_h / 2;
        try items.append(arena, .{ .text = .{
            .pos = .{ .x = x + width / 2, .y = line_y },
            .text = line,
            .size = size,
            .anchor = .middle,
            .baseline = .middle,
            .color = th.text_color,
        } });
    }
}

fn zoneStyles(th: Theme) [domain_count]ZoneStyle {
    return .{
        .{
            .fill = th.primary_color,
            .border = th.primary_border,
            .card_fill = th.background,
        },
        .{
            .fill = th.secondary_color,
            .border = th.secondary_border,
            .card_fill = th.background,
        },
        .{
            .fill = th.tertiary,
            .border = th.secondary_border,
            .card_fill = th.background,
        },
        .{
            .fill = hex(0xFFE8E8),
            .border = th.@"error",
            .card_fill = th.background,
        },
        .{
            .fill = th.background,
            .border = th.line_color,
            .card_fill = th.activation_bkg,
        },
    };
}

const Geometry = struct {
    margin: f32,
    title_size: f32,
    title_height: f32,
    quad_w: f32,
    quad_h: f32,
    box_w: f32,
    box_h: f32,
    width: f32,
    height: f32,
    grid_x: f32,
    grid_y: f32,
};

fn buildBlocks(arena: Allocator, model: Model, opts: Options, m: Metrics) ![]BlockLayout {
    const blocks = try arena.alloc(BlockLayout, domain_count);
    for (0..domain_count) |zone| {
        blocks[zone] = try buildBlock(
            arena,
            opts.measurer,
            zone_titles[zone],
            model.items[zone],
            m,
        );
    }
    return blocks;
}

fn computeGeometry(blocks: []const BlockLayout, model: Model, opts: Options) Geometry {
    const th = opts.theme;
    const margin = @max(th.diagram_padding * 2, 16);
    const title_size = th.font_size + 2;
    const title_height: f32 = if (model.title != null) title_size * th.label_line_height else 0;
    const title_block: f32 = if (model.title != null) title_height + 10 else 0;
    const box_w = blocks[4].width + 2 * box_pad_x;
    const box_h = blocks[4].height + 2 * box_pad_y;
    const quad_w = quadWidth(blocks, box_w);
    const quad_h = quadHeight(blocks, box_h);
    const grid_w = quad_w * 2;
    const grid_h = quad_h * 2;
    const title_width: f32 = if (model.title) |title|
        opts.measurer.width(title, title_size, .{ .bold = true })
    else
        0;
    const width = @max(grid_w, title_width) + margin * 2;
    return .{
        .margin = margin,
        .title_size = title_size,
        .title_height = title_height,
        .quad_w = quad_w,
        .quad_h = quad_h,
        .box_w = box_w,
        .box_h = box_h,
        .width = width,
        .height = margin * 2 + title_block + grid_h,
        .grid_x = (width - grid_w) / 2,
        .grid_y = margin + title_block,
    };
}

fn appendTitle(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    model: Model,
    opts: Options,
    geo: Geometry,
) !void {
    const title = model.title orelse return;
    try items.append(arena, .{ .text = .{
        .pos = .{ .x = geo.width / 2, .y = geo.margin + geo.title_height / 2 },
        .text = title,
        .size = geo.title_size,
        .anchor = .middle,
        .baseline = .middle,
        .weight = .bold,
        .color = opts.theme.text_color,
    } });
}

fn appendQuadrants(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    geo: Geometry,
    styles: [domain_count]ZoneStyle,
) !void {
    const rects = quadrantRects(geo.grid_x, geo.grid_y, geo.quad_w, geo.quad_h);
    for (rects, 0..) |rect, zone| {
        try items.append(arena, .{ .rect = .{
            .rect = rect,
            .paint = .{
                .fill = styles[zone].fill,
                .stroke = styles[zone].border,
                .stroke_width = 1,
            },
        } });
    }
}

fn arrowRects(
    origins: [domain_count]scene.Point,
    blocks: []const BlockLayout,
    confusion_box: scene.Rect,
) [domain_count]scene.Rect {
    var rects: [domain_count]scene.Rect = undefined;
    for (0..4) |zone| {
        rects[zone] = .{
            .x = origins[zone].x,
            .y = origins[zone].y,
            .w = blocks[zone].width,
            .h = blocks[zone].height,
        };
    }
    rects[4] = confusion_box;
    return rects;
}

fn appendArrows(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    transitions: []const Transition,
    rects: [domain_count]scene.Rect,
    color: scene.Color,
) !void {
    for (transitions) |t| {
        const arrow = arrowBetween(
            rects[@backingInt(t.from)],
            rects[@backingInt(t.to)],
        ) orelse continue;
        try appendArrow(arena, items, arrow, color);
    }
}

fn appendConfusionBox(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    confusion_box: scene.Rect,
    th: Theme,
) !void {
    try items.append(arena, .{ .rect = .{
        .rect = confusion_box,
        .radius = 8,
        .paint = .{
            .fill = th.background,
            .stroke = th.line_color,
            .stroke_width = 1.5,
            .dash = &.{ 6, 4 },
        },
    } });
}

fn appendBlocks(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    blocks: []const BlockLayout,
    origins: [domain_count]scene.Point,
    styles: [domain_count]ZoneStyle,
    m: Metrics,
    text_color: scene.Color,
) !void {
    for (0..domain_count) |zone| {
        try drawBlock(
            arena,
            items,
            blocks[zone],
            origins[zone].x,
            origins[zone].y,
            styles[zone],
            m,
            text_color,
        );
    }
}

fn appendTransitionLabels(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    opts: Options,
    transitions: []const Transition,
    rects: [domain_count]scene.Rect,
    view: scene.Rect,
) !void {
    for (transitions) |t| {
        const label = t.label orelse continue;
        if (label.len == 0) continue;
        const arrow = arrowBetween(
            rects[@backingInt(t.from)],
            rects[@backingInt(t.to)],
        ) orelse continue;
        const mid: scene.Point = .{
            .x = (arrow.start.x + arrow.tip.x) / 2,
            .y = (arrow.start.y + arrow.tip.y) / 2,
        };
        try appendTransitionLabel(arena, items, opts, label, mid, view);
    }
}

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    const m = metricsFor(opts);
    const blocks = try buildBlocks(arena, model, opts, m);
    const styles = zoneStyles(th);
    const geo = computeGeometry(blocks, model, opts);
    var items: std.ArrayList(scene.Item) = .empty;
    try appendTitle(arena, &items, model, opts, geo);
    try appendQuadrants(arena, &items, geo, styles);
    const origins = blockOrigins(blocks, geo.grid_x, geo.grid_y, geo.quad_w, geo.quad_h);
    const confusion_box: scene.Rect = .{
        .x = geo.grid_x + geo.quad_w - geo.box_w / 2,
        .y = geo.grid_y + geo.quad_h - geo.box_h / 2,
        .w = geo.box_w,
        .h = geo.box_h,
    };
    const rects = arrowRects(origins, blocks, confusion_box);
    try appendArrows(arena, &items, model.transitions, rects, th.line_color);
    try appendConfusionBox(arena, &items, confusion_box, th);
    try appendBlocks(arena, &items, blocks, origins, styles, m, th.text_color);
    const view: scene.Rect = .{ .x = 0, .y = 0, .w = geo.width, .h = geo.height };
    try appendTransitionLabels(arena, &items, opts, model.transitions, rects, view);
    const slice = try items.toOwnedSlice(arena);
    return .{
        .view_box = view,
        .items = slice,
        .background = th.background,
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

fn quadWidth(blocks: []const BlockLayout, box_w: f32) f32 {
    var widest: f32 = 0;
    for (blocks[0..4]) |block| widest = @max(widest, block.width);
    return @max(base_quad_w, widest + quad_pad + box_w / 2 + clearance);
}

fn quadHeight(blocks: []const BlockLayout, box_h: f32) f32 {
    var tallest: f32 = 0;
    for (blocks[0..4]) |block| tallest = @max(tallest, block.height);
    return @max(base_quad_h, tallest + quad_pad + box_h / 2 + clearance);
}

fn quadrantRects(grid_x: f32, grid_y: f32, quad_w: f32, quad_h: f32) [4]scene.Rect {
    return .{
        .{ .x = grid_x, .y = grid_y, .w = quad_w, .h = quad_h },
        .{ .x = grid_x + quad_w, .y = grid_y, .w = quad_w, .h = quad_h },
        .{ .x = grid_x + quad_w, .y = grid_y + quad_h, .w = quad_w, .h = quad_h },
        .{ .x = grid_x, .y = grid_y + quad_h, .w = quad_w, .h = quad_h },
    };
}

fn blockOrigins(
    blocks: []const BlockLayout,
    grid_x: f32,
    grid_y: f32,
    quad_w: f32,
    quad_h: f32,
) [domain_count]scene.Point {
    var origins: [domain_count]scene.Point = undefined;
    origins[0] = .{ .x = grid_x + quad_pad, .y = grid_y + quad_pad };
    origins[1] = .{
        .x = grid_x + 2 * quad_w - quad_pad - blocks[1].width,
        .y = grid_y + quad_pad,
    };
    origins[2] = .{
        .x = grid_x + 2 * quad_w - quad_pad - blocks[2].width,
        .y = grid_y + 2 * quad_h - quad_pad - blocks[2].height,
    };
    origins[3] = .{
        .x = grid_x + quad_pad,
        .y = grid_y + 2 * quad_h - quad_pad - blocks[3].height,
    };
    origins[4] = .{
        .x = grid_x + quad_w - blocks[4].width / 2,
        .y = grid_y + quad_h - blocks[4].height / 2,
    };
    return origins;
}

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

fn renderSvg(arena: Allocator, source: []const u8, opts: Options, buffer: []u8) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var writer: std.Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    return writer.buffered();
}

fn loadDocs(arena: Allocator) ![]std.json.Value {
    const docs_json = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "corpus/mermaid-12.1.0/docs/cynefin-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    return parsed.array.items;
}

test "parse docs examples" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    try std.testing.expectEqual(@as(usize, 3), docs.len);

    const incident = try parse(arena, docs[0].string);
    try std.testing.expectEqualStrings("Incident Response", incident.title.?);
    try std.testing.expectEqual(@as(usize, 2), incident.items[0].len);
    try std.testing.expectEqualStrings("Investigate root cause", incident.items[0][0]);
    try std.testing.expectEqualStrings("Run chaos experiment", incident.items[0][1]);
    try std.testing.expectEqual(@as(usize, 2), incident.items[1].len);
    try std.testing.expectEqual(@as(usize, 2), incident.items[2].len);
    try std.testing.expectEqual(@as(usize, 1), incident.items[3].len);
    try std.testing.expectEqualStrings("Page on-call immediately", incident.items[3][0]);
    try std.testing.expectEqual(@as(usize, 1), incident.items[4].len);
    try std.testing.expectEqualStrings("Unknown failure mode", incident.items[4][0]);
    try std.testing.expectEqual(@as(usize, 0), incident.transitions.len);

    const strategy = try parse(arena, docs[1].string);
    try std.testing.expectEqualStrings("Strategy Categorization", strategy.title.?);
    try std.testing.expectEqual(@as(usize, 4), strategy.transitions.len);
    try std.testing.expectEqual(Domain.complex, strategy.transitions[0].from);
    try std.testing.expectEqual(Domain.complicated, strategy.transitions[0].to);
    try std.testing.expectEqualStrings("Pattern identified", strategy.transitions[0].label.?);
    try std.testing.expectEqualStrings("Best practice codified", strategy.transitions[1].label.?);
    try std.testing.expectEqual(Domain.clear, strategy.transitions[2].from);
    try std.testing.expectEqualStrings("Complacency", strategy.transitions[2].label.?);
    try std.testing.expectEqualStrings("Stabilized", strategy.transitions[3].label.?);

    const framework = try parse(arena, docs[2].string);
    try std.testing.expectEqualStrings("Cynefin Framework", framework.title.?);
    for (framework.items) |items| try std.testing.expectEqual(@as(usize, 0), items.len);
    try std.testing.expectEqual(@as(usize, 0), framework.transitions.len);
}

test "parse spec cases" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const basic = try parse(
        arena,
        "cynefin-beta\n  complex\n    \"Emergent practice\"\n    \"Probe-sense-respond\"\n" ++
            "  clear\n    \"Best practice\"\n",
    );
    try std.testing.expectEqual(@as(usize, 2), basic.items[0].len);
    try std.testing.expectEqualStrings("Emergent practice", basic.items[0][0]);
    try std.testing.expectEqualStrings("Probe-sense-respond", basic.items[0][1]);
    try std.testing.expectEqualStrings("Best practice", basic.items[2][0]);

    const all = try parse(
        arena,
        "cynefin-beta\n  complex\n    \"A\"\n  complicated\n    \"B\"\n" ++
            "  clear\n    \"C\"\n  chaotic\n    \"D\"\n  confusion\n    \"E\"\n",
    );
    for (all.items, [_][]const u8{ "A", "B", "C", "D", "E" }) |items, label| {
        try std.testing.expectEqual(@as(usize, 1), items.len);
        try std.testing.expectEqualStrings(label, items[0]);
    }

    const empty = try parse(arena, "cynefin-beta\n  complex\n");
    try std.testing.expectEqual(@as(usize, 0), empty.items[0].len);

    const comments = try parse(
        arena,
        "cynefin-beta\n  %% This is a comment\n  complex\n    \"Item\"\n  %% Another comment\n",
    );
    try std.testing.expectEqualStrings("Item", comments.items[0][0]);

    const transitions = try parse(
        arena,
        "cynefin-beta\n  complex\n    \"A\"\n  complicated\n    \"B\"\n" ++
            "  complex --> complicated : \"Pattern found\"\n",
    );
    try std.testing.expectEqual(@as(usize, 1), transitions.transitions.len);
    try std.testing.expectEqualStrings("Pattern found", transitions.transitions[0].label.?);

    const unlabeled = try parse(
        arena,
        "cynefin-beta\n  complex\n    \"A\"\n  complicated\n    \"B\"\n" ++
            "  complex --> complicated\n",
    );
    try std.testing.expect(unlabeled.transitions[0].label == null);

    const acc = try parse(
        arena,
        "cynefin-beta\n  title My Cynefin Map\n  accTitle: Cynefin Framework Overview\n" ++
            "  accDescr: A diagram showing the five Cynefin domains\n  complex\n    \"Emergent\"\n",
    );
    try std.testing.expectEqualStrings("My Cynefin Map", acc.title.?);
    try std.testing.expectEqualStrings("Cynefin Framework Overview", acc.acc_title.?);
    try std.testing.expectEqualStrings(
        "A diagram showing the five Cynefin domains",
        acc.acc_descr.?,
    );

    const self_loops = try parse(
        arena,
        "cynefin-beta\n  complex\n    \"A\"\n  complicated\n    \"B\"\n" ++
            "  complex --> complex : \"Self-reflection\"\n" ++
            "  complex --> complicated : \"Pattern found\"\n" ++
            "  complicated --> complicated\n",
    );
    try std.testing.expectEqual(@as(usize, 1), self_loops.transitions.len);
    try std.testing.expectEqualStrings("Pattern found", self_loops.transitions[0].label.?);

    const only_loops = try parse(
        arena,
        "cynefin-beta\n  complex\n    \"A\"\n  complex --> complex\n",
    );
    try std.testing.expectEqual(@as(usize, 0), only_loops.transitions.len);

    const replaced = try parse(
        arena,
        "cynefin-beta\n  complex\n    \"Old\"\n  clear\n    \"C\"\n  complex\n    \"New\"\n",
    );
    try std.testing.expectEqual(@as(usize, 1), replaced.items[0].len);
    try std.testing.expectEqualStrings("New", replaced.items[0][0]);

    const colon_header = try parse(arena, "cynefin-beta:\n  complex\n");
    try std.testing.expectEqual(@as(usize, 0), colon_header.items[0].len);
}

test "parse errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "cynefin-beta\n  unknown\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "cynefin-beta\n  \"orphan\"\n"));
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "cynefin-beta\n  complex\n    bare\n"),
    );
    try std.testing.expectError(
        error.InvalidDomain,
        parse(arena, "cynefin-beta\n  complex --> bogus : \"x\"\n"),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "cynefin-beta\n  complex --> complicated : unquoted\n"),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "cynefin-beta: x\n  complex\n"),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "cynefin-beta\n  complex extra\n"),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "cynefin-beta\n  accDescr {\n  open\n"),
    );
}

test "render docs examples" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    var buffer: [65536]u8 = undefined;
    var again_buffer: [16384]u8 = undefined;
    for (docs, 0..) |doc, index| {
        const rendered = try renderSvg(arena, doc.string, .{}, &buffer);
        const again = try renderSvg(arena, doc.string, .{}, &again_buffer);
        try std.testing.expectEqualStrings(rendered, again);
        const sc = try renderScene(arena, doc.string, .{});
        try std.testing.expect(sc.view_box.isFinite());
        try std.testing.expect(sc.view_box.w > 0);
        try std.testing.expect(sc.view_box.h > 0);
        try std.testing.expectStringStartsWith(rendered, "<svg ");
        try std.testing.expect(mem.find(u8, rendered, "NaN") == null);
        try std.testing.expect(mem.find(u8, rendered, "-0\"") == null);
        try std.testing.expect(mem.find(u8, rendered, ">Complex</text>") != null);
        try std.testing.expect(mem.find(u8, rendered, ">Complicated</text>") != null);
        try std.testing.expect(mem.find(u8, rendered, ">Clear</text>") != null);
        try std.testing.expect(mem.find(u8, rendered, ">Chaotic</text>") != null);
        try std.testing.expect(mem.find(u8, rendered, ">Confusion</text>") != null);
        switch (index) {
            0 => {
                try std.testing.expect(
                    mem.find(u8, rendered, ">Incident Response</text>") != null,
                );
                try std.testing.expect(
                    mem.find(u8, rendered, ">Investigate root cause</text>") != null,
                );
                try std.testing.expect(
                    mem.find(u8, rendered, ">Page on-call immediately</text>") != null,
                );
                try std.testing.expect(
                    mem.find(u8, rendered, ">Unknown failure mode</text>") != null,
                );
            },
            1 => {
                try std.testing.expect(
                    mem.find(u8, rendered, ">Strategy Categorization</text>") != null,
                );
                try std.testing.expect(
                    mem.find(u8, rendered, ">Pattern identified</text>") != null,
                );
                try std.testing.expect(
                    mem.find(u8, rendered, ">Best practice codified</text>") != null,
                );
                try std.testing.expect(mem.find(u8, rendered, ">Complacency</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">Stabilized</text>") != null);
            },
            else => {
                try std.testing.expect(
                    mem.find(u8, rendered, ">Cynefin Framework</text>") != null,
                );
            },
        }
    }
}

test "generated 50-item cynefin renders deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "cynefin-beta\n  title Generated\n");
    const zones = [_][]const u8{ "complex", "complicated", "clear", "chaotic", "confusion" };
    for (zones) |zone| {
        try source.print(arena, "  {s}\n", .{zone});
        for (0..10) |item| {
            try source.print(arena, "    \"{s} item {d}\"\n", .{ zone, item });
        }
    }
    try source.appendSlice(
        arena,
        "  complex --> complicated : \"Pattern\"\n  chaotic --> clear\n",
    );
    var first: [65536]u8 = undefined;
    var second: [65536]u8 = undefined;
    const a = try renderSvg(arena, source.items, .{}, &first);
    const b = try renderSvg(arena, source.items, .{}, &second);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(mem.find(u8, a, ">complex item 9</text>") != null);
    try std.testing.expect(mem.find(u8, a, ">confusion item 9</text>") != null);
    try std.testing.expect(mem.find(u8, a, ">Pattern</text>") != null);
    const sc = try renderScene(arena, source.items, .{});
    try std.testing.expect(sc.view_box.isFinite());
    try std.testing.expect(sc.view_box.w > 500);
}

test "render deterministic and inside view box" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "cynefin-beta\n  title Full\n  accTitle: Full cynefin\n  complex\n    \"A\"\n" ++
        "    \"A very long item label that should wrap because it exceeds the " ++
        "item width limit\"\n" ++
        "  complicated\n    \"B\"\n  clear\n    \"C\"\n  chaotic\n  confusion\n" ++
        "    \"D\"\n" ++
        "  complex --> complicated : \"Pattern emerges\"\n" ++
        "  complicated --> clear : \"Best practice found\"\n" ++
        "  chaotic --> complex : \"Stabilized\"\n" ++
        "  confusion --> chaotic : \"Crisis detected\"\n";
    var first: [131072]u8 = undefined;
    var second: [131072]u8 = undefined;
    const a = try renderSvg(arena, source, .{}, &first);
    const b = try renderSvg(arena, source, .{}, &second);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(mem.find(u8, a, ">Pattern emerges</text>") != null);
    try std.testing.expect(mem.find(u8, a, ">Crisis detected</text>") != null);

    const sc = try renderScene(arena, source, .{});
    const box = sc.view_box;
    try std.testing.expect(box.isFinite());
    try std.testing.expect(box.w > 0);
    try std.testing.expect(box.h > 0);
    try std.testing.expectEqualStrings("Full cynefin", sc.title.?);
    for (sc.items) |item| {
        switch (item) {
            .rect => |rect| {
                try std.testing.expect(rect.rect.isFinite());
                try std.testing.expect(rect.rect.x >= box.x);
                try std.testing.expect(rect.rect.y >= box.y);
                try std.testing.expect(rect.rect.x + rect.rect.w <= box.x + box.w);
                try std.testing.expect(rect.rect.y + rect.rect.h <= box.y + box.h);
            },
            .text => |t| {
                try std.testing.expect(t.pos.isFinite());
                try std.testing.expect(t.pos.x >= box.x);
                try std.testing.expect(t.pos.x <= box.x + box.w);
                try std.testing.expect(t.pos.y >= box.y);
                try std.testing.expect(t.pos.y <= box.y + box.h);
            },
            .path => |path| {
                for (path.ops) |op| {
                    switch (op) {
                        .move_to => |p| try std.testing.expect(p.isFinite()),
                        .line_to => |p| try std.testing.expect(p.isFinite()),
                        else => {},
                    }
                }
            },
            .ellipse => |ellipse| try std.testing.expect(ellipse.rect.isFinite()),
        }
    }
}
