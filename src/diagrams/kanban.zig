//! Kanban board: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0` (`kanban.jison`): a `kanban` header, then an
//! indented outline. Nodes at the first indentation level are columns; deeper
//! nodes (at any greater indent) are cards in the most recent column. A node is
//! `id`, `id[label]`, `id(label)`, `id((circle))`, `id{{hex}}`, a bare shape
//! with no id, or a quoted label such as `id["a [label]"]`. Trailing
//! `@{ key: value, ... }` metadata may span lines and sets `ticket`,
//! `assigned`, `priority`, `icon`, `label` and `shape`. `::icon(name)` and
//! `:::` decoration lines attach an icon or CSS classes to the previous node.
//! Full-line and trailing `%%` comments are ignored.
//!
//! Frontmatter config (`ticketBaseUrl`) is not read here. `css_classes` and
//! `shape` are parsed for validation and completeness and not drawn; icons and
//! metadata appear as small text lines on cards or columns.
//!
//! The model is arena-owned: labels and metadata slices borrow `text` or live
//! in `arena`; keep both alive while the model or a scene from it is used.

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

const col_pad: f32 = 10;
const card_pad: f32 = 10;
const header_pad_y: f32 = 6;
const header_min_height: f32 = 36;
const card_gap: f32 = 8;
const col_gap: f32 = 16;
const meta_gap: f32 = 6;

pub const Card = struct {
    id: []const u8,
    label: []const u8,
    icon: ?[]const u8 = null,
    ticket: ?[]const u8 = null,
    assigned: ?[]const u8 = null,
    priority: ?[]const u8 = null,
    css_classes: ?[]const u8 = null,
};

pub const Section = struct {
    node: Card,
    items: []const Card = &.{},
};

pub const Model = struct {
    sections: []const Section = &.{},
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

const SectionBuilder = struct {
    node: Card,
    items: std.ArrayList(Card) = .empty,
};

const Parser = struct {
    arena: Allocator,
    sections: std.ArrayList(SectionBuilder) = .empty,
    section_level: usize = 0,
    has_section: bool = false,
    has_last: bool = false,
    last_is_section: bool = false,

    fn init(arena: Allocator) Parser {
        return .{ .arena = arena };
    }

    fn run(self: *Parser, text: []const u8) !Model {
        var lines: LineIterator = .{ .rest = text };
        var header_seen = false;
        while (lines.next()) |raw_line| {
            const line = stripComment(raw_line);
            const trimmed = mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            if (!header_seen) {
                const rest = try parseHeader(trimmed);
                header_seen = true;
                if (rest.len > 0) try self.statement(rest, 0, &lines);
                continue;
            }
            try self.statement(trimmed, indentOf(line), &lines);
        }
        if (!header_seen) return error.InvalidSyntax;
        return self.finish();
    }

    fn finish(self: *Parser) !Model {
        const out = try self.arena.alloc(Section, self.sections.items.len);
        for (self.sections.items, 0..) |*builder, index| {
            const items = try builder.items.toOwnedSlice(self.arena);
            out[index] = .{ .node = builder.node, .items = items };
        }
        return .{ .sections = out };
    }

    fn statement(self: *Parser, trimmed: []const u8, indent: usize, lines: *LineIterator) !void {
        if (try self.decoration(trimmed)) return;
        const node = try parseNodeLine(self.arena, trimmed, lines);
        try self.addNode(indent, node);
    }

    fn addNode(self: *Parser, indent: usize, node: Card) !void {
        if (!self.has_section) {
            self.section_level = indent;
            self.has_section = true;
            try self.sections.append(self.arena, .{ .node = node });
            self.has_last = true;
            self.last_is_section = true;
            return;
        }
        if (indent == self.section_level) {
            try self.sections.append(self.arena, .{ .node = node });
            self.has_last = true;
            self.last_is_section = true;
            return;
        }
        if (indent > self.section_level) {
            const builder = &self.sections.items[self.sections.items.len - 1];
            try builder.items.append(self.arena, node);
            self.has_last = true;
            self.last_is_section = false;
            return;
        }
        return error.MisplacedSection;
    }

    fn decoration(self: *Parser, line: []const u8) !bool {
        if (mem.startsWith(u8, line, "::icon(")) {
            const close = mem.findScalarPos(u8, line, "::icon(".len, ')') orelse
                return error.InvalidSyntax;
            const tail = mem.trim(u8, line[close + 1 ..], " \t");
            if (tail.len != 0) return error.InvalidSyntax;
            const name = mem.trim(u8, line["::icon(".len..close], " \t");
            self.decorate(if (name.len == 0) null else name, .icon);
            return true;
        }
        if (mem.startsWith(u8, line, ":::")) {
            const classes = mem.trim(u8, line[3..], " \t");
            self.decorate(if (classes.len == 0) null else classes, .class);
            return true;
        }
        return false;
    }

    const Decor = enum { icon, class };

    fn decorate(self: *Parser, value: ?[]const u8, kind: Decor) void {
        if (!self.has_last or self.sections.items.len == 0) return;
        const builder = &self.sections.items[self.sections.items.len - 1];
        var target: ?*Card = null;
        if (self.last_is_section) {
            target = &builder.node;
        } else if (builder.items.items.len > 0) {
            target = &builder.items.items[builder.items.items.len - 1];
        }
        const node = target orelse return;
        switch (kind) {
            .icon => node.icon = value,
            .class => node.css_classes = value,
        }
    }
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var parser: Parser = .init(arena);
    return parser.run(text);
}

fn parseHeader(trimmed: []const u8) ![]const u8 {
    const keyword = "kanban";
    if (trimmed.len < keyword.len) return error.InvalidSyntax;
    if (!std.ascii.eqlIgnoreCase(trimmed[0..keyword.len], keyword)) return error.InvalidSyntax;
    const rest = trimmed[keyword.len..];
    if (rest.len > 0 and rest[0] != ' ' and rest[0] != '\t') return error.InvalidSyntax;
    return mem.trim(u8, rest, " \t");
}

fn indentOf(line: []const u8) usize {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return i;
}

fn parseNodeLine(arena: Allocator, line: []const u8, lines: *LineIterator) !Card {
    var pos: usize = 0;
    while (pos < line.len and line[pos] != '[' and line[pos] != '(' and
        line[pos] != '{' and line[pos] != '@') : (pos += 1)
    {}
    const id_raw = mem.trim(u8, line[0..pos], " \t");
    var label: []const u8 = id_raw;
    if (pos < line.len and (line[pos] == '[' or line[pos] == '(' or line[pos] == '{')) {
        label = try parseShape(line, &pos);
    }
    const rest = mem.trim(u8, line[pos..], " \t");
    var node: Card = .{ .id = id_raw, .label = label };
    if (rest.len > 0) {
        if (!mem.startsWith(u8, rest, "@{")) return error.InvalidSyntax;
        try parseMetaBlock(arena, rest[2..], lines, &node);
    }
    if (node.id.len == 0) node.id = node.label;
    if (node.label.len == 0) node.label = node.id;
    if (node.id.len == 0) return error.InvalidSyntax;
    return node;
}

fn parseShape(line: []const u8, pos: *usize) ![]const u8 {
    const start = pos.*;
    if (line[start] == '[') return parseDelimited(line, pos, "[", "]");
    if (line[start] == '(') {
        if (start + 1 < line.len and line[start + 1] == '(') {
            return parseDelimited(line, pos, "((", "))");
        }
        return parseDelimited(line, pos, "(", ")");
    }
    if (line[start] == '{') {
        if (start + 1 < line.len and line[start + 1] == '{') {
            return parseDelimited(line, pos, "{{", "}}");
        }
        return error.InvalidSyntax;
    }
    return error.InvalidSyntax;
}

fn parseDelimited(
    line: []const u8,
    pos: *usize,
    open: []const u8,
    close: []const u8,
) ![]const u8 {
    const start = pos.* + open.len;
    var i = start;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i < line.len and line[i] == '"') {
        const q_start = i + 1;
        const q_end = mem.findScalarPos(u8, line, q_start, '"') orelse return error.InvalidSyntax;
        var after = q_end + 1;
        while (after < line.len and (line[after] == ' ' or line[after] == '\t')) after += 1;
        if (after >= line.len or !mem.startsWith(u8, line[after..], close)) {
            return error.InvalidSyntax;
        }
        pos.* = after + close.len;
        return line[q_start..q_end];
    }
    const close_at = mem.findPos(u8, line, start, close) orelse return error.InvalidSyntax;
    pos.* = close_at + close.len;
    return mem.trim(u8, line[start..close_at], " \t");
}

fn parseMetaBlock(
    arena: Allocator,
    after_open: []const u8,
    lines: *LineIterator,
    node: *Card,
) !void {
    if (mem.findScalar(u8, after_open, '}')) |close| {
        const tail = mem.trim(u8, after_open[close + 1 ..], " \t\r");
        if (tail.len != 0) return error.InvalidSyntax;
        return applyMeta(arena, after_open[0..close], node);
    }
    var buffer: std.ArrayList(u8) = .empty;
    const first = mem.trim(u8, after_open, " \t\r");
    if (first.len > 0) {
        try buffer.appendSlice(arena, first);
        try buffer.append(arena, '\n');
    }
    while (lines.next()) |raw_line| {
        const line = stripComment(raw_line);
        if (mem.findScalar(u8, line, '}')) |close| {
            const prefix = mem.trim(u8, line[0..close], " \t\r");
            if (prefix.len > 0) {
                try buffer.appendSlice(arena, prefix);
                try buffer.append(arena, '\n');
            }
            const tail = mem.trim(u8, line[close + 1 ..], " \t\r");
            if (tail.len != 0) return error.InvalidSyntax;
            return applyMeta(arena, buffer.items, node);
        }
        const trimmed = mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) {
            try buffer.appendSlice(arena, trimmed);
            try buffer.append(arena, '\n');
        }
    }
    return error.InvalidSyntax;
}

fn applyMeta(arena: Allocator, content: []const u8, node: *Card) !void {
    var pos: usize = 0;
    while (nextMetaEntry(content, &pos)) |entry| {
        const trimmed = mem.trim(u8, entry, " \t\r");
        if (trimmed.len == 0) continue;
        const colon = mem.findScalar(u8, trimmed, ':') orelse return error.InvalidSyntax;
        const key = mem.trim(u8, trimmed[0..colon], " \t");
        const raw_value = mem.trim(u8, trimmed[colon + 1 ..], " \t");
        const maybe_value = try metaValue(arena, raw_value);
        const value = maybe_value orelse continue;
        if (mem.eql(u8, key, "ticket")) {
            node.ticket = value;
        } else if (mem.eql(u8, key, "assigned")) {
            node.assigned = value;
        } else if (mem.eql(u8, key, "priority")) {
            node.priority = value;
        } else if (mem.eql(u8, key, "icon")) {
            node.icon = value;
        } else if (mem.eql(u8, key, "label")) {
            node.label = value;
        } else if (mem.eql(u8, key, "shape")) {
            if (!isLowerShape(value)) return error.InvalidShape;
        }
    }
}

fn nextMetaEntry(content: []const u8, pos: *usize) ?[]const u8 {
    while (pos.* < content.len) {
        const c = content[pos.*];
        if (c == ',' or c == '\n' or c == '\r' or c == ' ' or c == '\t') {
            pos.* += 1;
        } else break;
    }
    if (pos.* >= content.len) return null;
    const start = pos.*;
    var quote: u8 = 0;
    while (pos.* < content.len) {
        const c = content[pos.*];
        if (quote != 0) {
            if (c == '\\' and quote == '"') {
                pos.* += 2;
                continue;
            }
            if (c == quote) quote = 0;
            pos.* += 1;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            pos.* += 1;
            continue;
        }
        if (c == ',' or c == '\n' or c == '\r') break;
        pos.* += 1;
    }
    const entry = content[start..pos.*];
    if (pos.* < content.len) pos.* += 1;
    return entry;
}

fn metaValue(arena: Allocator, raw: []const u8) !?[]const u8 {
    if (raw.len == 0) return null;
    const quote = raw[0];
    if (quote != '\'' and quote != '"') return raw;
    var i: usize = 1;
    while (i < raw.len) {
        const c = raw[i];
        if (quote == '"' and c == '\\') {
            i += 2;
            continue;
        }
        if (c == quote) {
            const tail = mem.trim(u8, raw[i + 1 ..], " \t");
            if (tail.len != 0) return error.InvalidSyntax;
            const inner = raw[1..i];
            if (inner.len == 0) return null;
            if (mem.findScalar(u8, inner, '\\') == null) return inner;
            const value = try unescapeMeta(arena, inner);
            return value;
        }
        i += 1;
    }
    return error.InvalidSyntax;
}

fn unescapeMeta(arena: Allocator, raw: []const u8) ![]const u8 {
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

fn isLowerShape(value: []const u8) bool {
    for (value) |byte| {
        if (byte == '_' or (byte >= 'A' and byte <= 'Z')) return false;
    }
    return true;
}

/// Drops `%%` comments outside double-quoted strings and metadata quotes.
fn stripComment(line: []const u8) []const u8 {
    var in_meta = false;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (quote != 0) {
            if (c == '\\') {
                i += 2;
                continue;
            }
            if (c == quote) quote = 0;
            i += 1;
            continue;
        }
        if (c == '"') {
            quote = c;
            i += 1;
            continue;
        }
        if (in_meta and c == '\'') {
            quote = c;
            i += 1;
            continue;
        }
        if (c == '@' and i + 1 < line.len and line[i + 1] == '{') {
            in_meta = true;
            i += 2;
            continue;
        }
        if (in_meta and c == '}') {
            in_meta = false;
            i += 1;
            continue;
        }
        if (c == '%' and i + 1 < line.len and line[i + 1] == '%') return line[0..i];
        i += 1;
    }
    return line;
}

// --- layout -------------------------------------------------------------

const CardLayout = struct {
    lines: []const []const u8,
    meta: []const []const u8,
    accent: ?scene.Color,
    height: f32,
};

const SectionLayout = struct {
    header_lines: []const []const u8,
    header_height: f32,
    cards: []const CardLayout,
    height: f32,
};

const Metrics = struct {
    label_size: f32,
    meta_size: f32,
    header_size: f32,
    label_line_h: f32,
    meta_line_h: f32,
    header_line_h: f32,
};

fn metricsFor(opts: Options) Metrics {
    const th = opts.theme;
    const label_size = @max(th.font_size - 2, 10);
    const meta_size = @max(th.font_size - 4, 9);
    const header_size = th.font_size;
    return .{
        .label_size = label_size,
        .meta_size = meta_size,
        .header_size = header_size,
        .label_line_h = label_size * th.label_line_height,
        .meta_line_h = meta_size * 1.35,
        .header_line_h = header_size * th.label_line_height,
    };
}

fn hex(rgb: u24) scene.Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
    };
}

fn priorityColor(priority: ?[]const u8) ?scene.Color {
    const raw = priority orelse return null;
    const value = mem.trim(u8, raw, " \t");
    if (std.ascii.eqlIgnoreCase(value, "very high")) return hex(0xB22222);
    if (std.ascii.eqlIgnoreCase(value, "high")) return hex(0xD9534F);
    if (std.ascii.eqlIgnoreCase(value, "medium")) return hex(0xE0A800);
    if (std.ascii.eqlIgnoreCase(value, "low")) return hex(0x7F8C8D);
    if (std.ascii.eqlIgnoreCase(value, "very low")) return hex(0x566573);
    return null;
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

fn cardMeta(arena: Allocator, card: Card) ![]const []const u8 {
    var meta: std.ArrayList([]const u8) = .empty;
    if (card.ticket) |v| try meta.append(arena, try arena.print("Ticket: {s}", .{v}));
    if (card.assigned) |v| try meta.append(arena, try arena.print("Assigned: {s}", .{v}));
    if (card.priority) |v| try meta.append(arena, try arena.print("Priority: {s}", .{v}));
    if (card.icon) |v| try meta.append(arena, try arena.print("Icon: {s}", .{v}));
    const slice = try meta.toOwnedSlice(arena);
    return slice;
}

fn columnWidth(model: Model, opts: Options) f32 {
    var natural: f32 = 0;
    for (model.sections) |section| {
        const width = opts.measurer.width(
            section.node.label,
            opts.theme.font_size,
            .{ .bold = true },
        );
        natural = @max(natural, width + 28);
    }
    return math.clamp(natural + 2 * col_pad, 240, 480);
}

fn buildLayouts(
    arena: Allocator,
    model: Model,
    opts: Options,
    col_w: f32,
) ![]SectionLayout {
    const m = metricsFor(opts);
    const measurer = opts.measurer;
    const card_text_w = col_w - 2 * col_pad - 2 * card_pad;
    const header_text_w = @max(col_w - 2 * col_pad - 28, 40);
    const layouts = try arena.alloc(SectionLayout, model.sections.len);
    for (model.sections, 0..) |section, si| {
        const header_lines = try wrapLines(
            arena,
            measurer,
            section.node.label,
            m.header_size,
            header_text_w,
        );
        const header_count: f32 = @floatFromInt(@max(header_lines.len, 1));
        const header_height = @max(
            header_min_height,
            header_count * m.header_line_h + 2 * header_pad_y,
        );
        const cards = try arena.alloc(CardLayout, section.items.len);
        var body_height: f32 = col_pad;
        for (section.items, 0..) |card, ci| {
            const lines = try wrapLines(arena, measurer, card.label, m.label_size, card_text_w);
            const meta = try cardMeta(arena, card);
            const line_count: f32 = @floatFromInt(@max(lines.len, 1));
            const meta_height: f32 = if (meta.len > 0)
                meta_gap + @as(f32, @floatFromInt(meta.len)) * m.meta_line_h
            else
                0;
            const height = 2 * card_pad + line_count * m.label_line_h + meta_height;
            cards[ci] = .{
                .lines = lines,
                .meta = meta,
                .accent = priorityColor(card.priority),
                .height = height,
            };
            body_height += height;
            if (ci + 1 < section.items.len) body_height += card_gap;
        }
        layouts[si] = .{
            .header_lines = header_lines,
            .header_height = header_height,
            .cards = cards,
            .height = header_height + body_height,
        };
    }
    return layouts;
}

fn countItems(model: Model, layouts: []const SectionLayout) usize {
    var count: usize = 0;
    for (model.sections, layouts) |section, sl| {
        count += 2 + sl.header_lines.len;
        count += section.items.len;
        for (sl.cards) |cl| {
            if (cl.accent != null) count += 1;
            count += cl.lines.len + cl.meta.len;
        }
    }
    return count;
}

fn drawCard(
    opts: Options,
    cl: CardLayout,
    card_x: f32,
    card_y: f32,
    card_w: f32,
    items: []scene.Item,
    index: *usize,
) void {
    const th = opts.theme;
    const m = metricsFor(opts);
    items[index.*] = .{ .rect = .{
        .rect = .{ .x = card_x, .y = card_y, .w = card_w, .h = cl.height },
        .radius = 4,
        .paint = .{
            .fill = th.background,
            .stroke = th.primary_border,
            .stroke_width = 1,
        },
    } };
    index.* += 1;
    if (cl.accent) |accent| {
        items[index.*] = .{ .rect = .{
            .rect = .{ .x = card_x + 3, .y = card_y + 6, .w = 4, .h = cl.height - 12 },
            .radius = 2,
            .paint = .{ .fill = accent },
        } };
        index.* += 1;
    }
    var y = card_y + card_pad;
    for (cl.lines) |line| {
        items[index.*] = .{ .text = .{
            .pos = .{ .x = card_x + card_pad, .y = y + m.label_line_h / 2 },
            .text = line,
            .size = m.label_size,
            .anchor = .start,
            .baseline = .middle,
            .color = th.text_color,
        } };
        index.* += 1;
        y += m.label_line_h;
    }
    y += meta_gap;
    for (cl.meta) |line| {
        items[index.*] = .{ .text = .{
            .pos = .{ .x = card_x + card_pad, .y = y + m.meta_line_h / 2 },
            .text = line,
            .size = m.meta_size,
            .anchor = .start,
            .baseline = .middle,
            .color = th.text_color,
        } };
        index.* += 1;
        y += m.meta_line_h;
    }
}

fn drawSection(
    arena: Allocator,
    opts: Options,
    section: Section,
    sl: SectionLayout,
    panel_x: f32,
    panel_y: f32,
    col_w: f32,
    items: []scene.Item,
    index: *usize,
) !void {
    const th = opts.theme;
    const m = metricsFor(opts);
    items[index.*] = .{ .rect = .{
        .rect = .{ .x = panel_x, .y = panel_y, .w = col_w, .h = sl.height },
        .radius = 8,
        .paint = .{
            .fill = th.secondary_color,
            .stroke = th.secondary_border,
            .stroke_width = 1,
        },
    } };
    index.* += 1;
    for (sl.header_lines, 0..) |line, li| {
        const y = panel_y + header_pad_y +
            @as(f32, @floatFromInt(li)) * m.header_line_h + m.header_line_h / 2;
        items[index.*] = .{ .text = .{
            .pos = .{ .x = panel_x + col_pad, .y = y },
            .text = line,
            .size = m.header_size,
            .anchor = .start,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        index.* += 1;
    }
    items[index.*] = .{ .text = .{
        .pos = .{
            .x = panel_x + col_w - col_pad,
            .y = panel_y + header_pad_y + m.header_line_h / 2,
        },
        .text = try arena.print("{d}", .{section.items.len}),
        .size = m.meta_size,
        .anchor = .end,
        .baseline = .middle,
        .color = th.text_color,
    } };
    index.* += 1;
    const card_w = col_w - 2 * col_pad;
    var cursor = panel_y + sl.header_height;
    for (section.items, sl.cards) |_, cl| {
        drawCard(opts, cl, panel_x + col_pad, cursor, card_w, items, index);
        cursor += cl.height + card_gap;
    }
}

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    const margin = @max(th.diagram_padding * 2, 16);
    if (model.sections.len == 0) {
        return .{
            .view_box = .{ .x = 0, .y = 0, .w = margin * 2 + 160, .h = margin * 2 + 40 },
            .items = &.{},
            .background = th.background,
            .font_family = th.font_family,
        };
    }
    const col_w = columnWidth(model, opts);
    const layouts = try buildLayouts(arena, model, opts, col_w);
    var max_height: f32 = 0;
    for (layouts) |sl| max_height = @max(max_height, sl.height);
    const count: f32 = @floatFromInt(model.sections.len);
    const board_w = count * col_w + @as(f32, @floatFromInt(model.sections.len - 1)) * col_gap;
    const width = board_w + margin * 2;
    const height = max_height + margin * 2;
    const items = try arena.alloc(scene.Item, countItems(model, layouts));
    var index: usize = 0;
    for (model.sections, layouts, 0..) |section, sl, si| {
        const panel_x = margin + @as(f32, @floatFromInt(si)) * (col_w + col_gap);
        try drawSection(arena, opts, section, sl, panel_x, margin, col_w, items, &index);
    }
    std.debug.assert(index == items.len);
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = width, .h = height },
        .items = items,
        .background = th.background,
        .font_family = th.font_family,
    };
}

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

fn stripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---\n")) return source;
    const rest = source[4..];
    const close = mem.find(u8, rest, "\n---\n") orelse return source;
    return rest[close + "\n---\n".len ..];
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
        "corpus/mermaid-12.1.0/docs/kanban-docs.json",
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

    const first = try parse(arena, docs[0].string);
    try std.testing.expectEqual(@as(usize, 1), first.sections.len);
    try std.testing.expectEqualStrings("column1", first.sections[0].node.id);
    try std.testing.expectEqualStrings("Column Title", first.sections[0].node.label);
    try std.testing.expectEqual(@as(usize, 1), first.sections[0].items.len);
    try std.testing.expectEqualStrings("task1", first.sections[0].items[0].id);
    try std.testing.expectEqualStrings("Task Description", first.sections[0].items[0].label);

    const second = try parse(arena, docs[1].string);
    try std.testing.expectEqual(@as(usize, 1), second.sections.len);
    try std.testing.expectEqualStrings("Todo", second.sections[0].node.label);
    const card = second.sections[0].items[0];
    try std.testing.expectEqualStrings("id3", card.id);
    try std.testing.expectEqualStrings("Update Database Function", card.label);
    try std.testing.expectEqualStrings("MC-2037", card.ticket.?);
    try std.testing.expectEqualStrings("knsv", card.assigned.?);
    try std.testing.expectEqualStrings("High", card.priority.?);
}

test "parse docs example 3 columns, cards and metadata" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    const model = try parse(arena, stripFrontmatter(docs[2].string));
    try std.testing.expectEqual(@as(usize, 6), model.sections.len);
    const labels = [_][]const u8{
        "Todo", "In progress", "Ready for deploy", "Ready for test", "Done", "Can't reproduce",
    };
    const counts = [_]usize{ 2, 1, 1, 2, 3, 1 };
    for (labels, counts, 0..) |label, count, index| {
        try std.testing.expectEqualStrings(label, model.sections[index].node.label);
        try std.testing.expectEqual(count, model.sections[index].items.len);
    }
    const todo = model.sections[0].items;
    try std.testing.expectEqualStrings("Create Documentation", todo[0].label);
    try std.testing.expectEqualStrings("docs", todo[1].id);
    try std.testing.expectEqualStrings("Create Blog about the new diagram", todo[1].label);
    const in_progress_card = model.sections[1].items[0];
    try std.testing.expectEqualStrings("id6", in_progress_card.id);
    try std.testing.expectStringStartsWith(in_progress_card.label, "Create renderer");
    const ready_deploy = model.sections[2].items[0];
    try std.testing.expectEqualStrings("Design grammar", ready_deploy.label);
    try std.testing.expectEqualStrings("knsv", ready_deploy.assigned.?);
    const ready_test = model.sections[3].items;
    try std.testing.expectEqualStrings("MC-2038", ready_test[0].ticket.?);
    try std.testing.expectEqualStrings("K.Sveidqvist", ready_test[0].assigned.?);
    try std.testing.expectEqualStrings("Very Low", ready_test[1].priority.?);
    const done = model.sections[4].items;
    try std.testing.expectEqualStrings("MC-2036", done[1].ticket.?);
    try std.testing.expectEqualStrings("Very High", done[1].priority.?);
    try std.testing.expectEqualStrings("MC-2037", done[2].ticket.?);
    try std.testing.expectEqualStrings("knsv", done[2].assigned.?);
    try std.testing.expectEqualStrings("id3", model.sections[5].items[0].id);
    try std.testing.expectEqualStrings(
        "Weird flickering in Firefox",
        model.sections[5].items[0].label,
    );
}

test "parse spec cases: hierarchy, shapes, decorations, metadata, comments" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try parse(arena, "kanban\n    root");
    try std.testing.expectEqual(@as(usize, 1), root.sections.len);
    try std.testing.expectEqualStrings("root", root.sections[0].node.label);

    const hierarchy = try parse(arena, "kanban\n    root\n      child1\n      child2\n");
    try std.testing.expectEqual(@as(usize, 2), hierarchy.sections[0].items.len);
    try std.testing.expectEqualStrings("child1", hierarchy.sections[0].items[0].label);

    const shape_no_id = try parse(arena, "kanban\n    (root)\n");
    try std.testing.expectEqualStrings("root", shape_no_id.sections[0].node.id);
    try std.testing.expectEqualStrings("root", shape_no_id.sections[0].node.label);

    const deep = try parse(
        arena,
        "kanban\n    root\n      child1\n        leaf1\n      child2\n",
    );
    try std.testing.expectEqual(@as(usize, 3), deep.sections[0].items.len);
    try std.testing.expectEqualStrings("leaf1", deep.sections[0].items[1].label);

    const multiple = try parse(arena, "kanban\n    section1\n    section2\n");
    try std.testing.expectEqual(@as(usize, 2), multiple.sections.len);
    try std.testing.expectEqualStrings("section2", multiple.sections[1].node.label);

    try std.testing.expectError(
        error.MisplacedSection,
        parse(arena, "kanban\n          root\n        fakeRoot\n    realRootWrongPlace\n"),
    );

    const id_shape = try parse(arena, "kanban\n    root[The root]\n      theId(child1)\n");
    try std.testing.expectEqualStrings("root", id_shape.sections[0].node.id);
    try std.testing.expectEqualStrings("The root", id_shape.sections[0].node.label);
    try std.testing.expectEqualStrings("theId", id_shape.sections[0].items[0].id);
    try std.testing.expectEqualStrings("child1", id_shape.sections[0].items[0].label);

    const decor = try parse(
        arena,
        "kanban\n    root[The root]\n    :::m-4 p-8\n    ::icon(bomb)\n",
    );
    try std.testing.expectEqualStrings("bomb", decor.sections[0].node.icon.?);
    try std.testing.expectEqualStrings("m-4 p-8", decor.sections[0].node.css_classes.?);

    const quoted = try parse(
        arena,
        "kanban\n    root[\"String containing []\"]\n" ++
            "      child1[\"String containing ()\"]\n",
    );
    try std.testing.expectEqualStrings("String containing []", quoted.sections[0].node.label);
    try std.testing.expectEqualStrings(
        "String containing ()",
        quoted.sections[0].items[0].label,
    );

    const after_class = try parse(
        arena,
        "kanban\n  root(Root)\n    Child(Child)\n    :::hot\n      a(a)\n      b[New Stuff]\n",
    );
    try std.testing.expectEqual(@as(usize, 3), after_class.sections[0].items.len);
    try std.testing.expectEqualStrings("hot", after_class.sections[0].items[0].css_classes.?);
    try std.testing.expectEqualStrings("a", after_class.sections[0].items[1].id);
    try std.testing.expectEqualStrings("New Stuff", after_class.sections[0].items[2].label);

    const spaced = try parse(arena, "kanban\nroot\n A\n \n\n B");
    try std.testing.expectEqual(@as(usize, 2), spaced.sections[0].items.len);

    const comments = try parse(
        arena,
        "kanban\n  root(Root)\n    Child(Child)\n      a(a) %% inline\n" ++
            "      %% full line\n      b[New Stuff]\n",
    );
    try std.testing.expectEqual(@as(usize, 3), comments.sections[0].items.len);
    try std.testing.expectEqualStrings("b", comments.sections[0].items[2].id);
}

test "parse spec cases: metadata forms" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const priority = try parse(arena, "kanban\n        root@{ priority: high }\n");
    try std.testing.expectEqualStrings("high", priority.sections[0].node.priority.?);
    const assigned = try parse(arena, "kanban\n        root@{ assigned: knsv }\n");
    try std.testing.expectEqualStrings("knsv", assigned.sections[0].node.assigned.?);
    const icon = try parse(arena, "kanban\n        root@{ icon: star }\n");
    try std.testing.expectEqualStrings("star", icon.sections[0].node.icon.?);
    const multiline = try parse(
        arena,
        "kanban\n        root@{\n          icon: star\n          assigned: knsv\n        }\n",
    );
    try std.testing.expectEqualStrings("star", multiline.sections[0].node.icon.?);
    try std.testing.expectEqualStrings("knsv", multiline.sections[0].node.assigned.?);
    const one_line = try parse(arena, "kanban\n        root@{ icon: star, assigned: knsv }\n");
    try std.testing.expectEqualStrings("star", one_line.sections[0].node.icon.?);
    try std.testing.expectEqualStrings("knsv", one_line.sections[0].node.assigned.?);
    const label = try parse(arena, "kanban\n        root@{ icon: star, label: 'fix things' }\n");
    try std.testing.expectEqualStrings("fix things", label.sections[0].node.label);
    const ticket = try parse(arena, "kanban\n        root@{ ticket: MC-1234 }\n");
    try std.testing.expectEqualStrings("MC-1234", ticket.sections[0].node.ticket.?);
    try std.testing.expectError(
        error.InvalidShape,
        parse(arena, "kanban\n        root@{ shape: Bad_Shape }\n"),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "kanban\n        root@{ ticket: MC-1\n"),
    );
}

test "render docs examples" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    var buffer: [131072]u8 = undefined;
    var again_buffer: [16384]u8 = undefined;
    for (docs, 0..) |doc, index| {
        const source = stripFrontmatter(doc.string);
        const rendered = try renderSvg(arena, source, .{}, &buffer);
        const again = try renderSvg(arena, source, .{}, &again_buffer);
        try std.testing.expectEqualStrings(rendered, again);
        const sc = try renderScene(arena, source, .{});
        try std.testing.expect(sc.view_box.isFinite());
        try std.testing.expect(sc.view_box.w > 0);
        try std.testing.expect(sc.view_box.h > 0);
        try std.testing.expectStringStartsWith(rendered, "<svg ");
        try std.testing.expect(mem.find(u8, rendered, "NaN") == null);
        try std.testing.expect(mem.find(u8, rendered, "-0\"") == null);
        switch (index) {
            0 => {
                try std.testing.expect(mem.find(u8, rendered, ">Column Title</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">Task Description</text>") != null);
            },
            1 => {
                try std.testing.expect(mem.find(u8, rendered, ">Todo</text>") != null);
                try std.testing.expect(
                    mem.find(u8, rendered, ">Update Database Function</text>") != null,
                );
                try std.testing.expect(mem.find(u8, rendered, ">Ticket: MC-2037</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">Assigned: knsv</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">Priority: High</text>") != null);
            },
            else => {
                try std.testing.expect(mem.find(u8, rendered, ">Todo</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">In progress</text>") != null);
                try std.testing.expect(
                    mem.find(u8, rendered, ">Ready for deploy</text>") != null,
                );
                try std.testing.expect(
                    mem.find(u8, rendered, ">Ready for test</text>") != null,
                );
                try std.testing.expect(mem.find(u8, rendered, ">Done</text>") != null);
                try std.testing.expect(
                    mem.find(u8, rendered, ">Can&apos;t reproduce</text>") != null,
                );
                try std.testing.expect(
                    mem.find(u8, rendered, ">Priority: Very Low</text>") != null,
                );
                try std.testing.expect(
                    mem.find(u8, rendered, ">Ticket: MC-2036</text>") != null,
                );
            },
        }
    }
}

test "generated 96-card board renders deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "kanban\n");
    for (0..8) |col| {
        try source.print(arena, "  col{d}[Column {d}]\n", .{ col, col });
        for (0..12) |card| {
            try source.print(
                arena,
                "    c{d}_{d}[Card {d}-{d}]@{{ ticket: MC-{d}, assigned: dev{d}, " ++
                    "priority: 'High' }}\n",
                .{ col, card, col, card, col * 100 + card, card % 4 },
            );
        }
    }
    var first: [131072]u8 = undefined;
    var second: [131072]u8 = undefined;
    const a = try renderSvg(arena, source.items, .{}, &first);
    const b = try renderSvg(arena, source.items, .{}, &second);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(mem.find(u8, a, ">Column 7</text>") != null);
    try std.testing.expect(mem.find(u8, a, ">Card 7-11</text>") != null);
    try std.testing.expect(mem.find(u8, a, ">Ticket: MC-711</text>") != null);
    const sc = try renderScene(arena, source.items, .{});
    try std.testing.expect(sc.view_box.isFinite());
    try std.testing.expect(sc.view_box.w > 1500);
}

test "render deterministic, wraps long labels, stays inside view box" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "kanban\n  Todo\n" ++
        "    a[Create renderer so that it works in all cases. We also add some extra " ++
        "text here for testing purposes.]" ++
        "@{ ticket: MC-1, assigned: knsv, priority: 'Very High' }\n";
    var first: [65536]u8 = undefined;
    var second: [65536]u8 = undefined;
    const a = try renderSvg(arena, source, .{}, &first);
    const b = try renderSvg(arena, source, .{}, &second);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(mem.find(u8, a, ">Ticket: MC-1</text>") != null);
    try std.testing.expect(
        mem.find(u8, a, ">Create renderer so that it works</text>") != null,
    );
    try std.testing.expect(mem.find(u8, a, ">purposes.</text>") != null);

    const sc = try renderScene(arena, source, .{});
    const box = sc.view_box;
    try std.testing.expect(box.isFinite());
    try std.testing.expect(box.w > 0);
    try std.testing.expect(box.h > 0);
    var text_items: usize = 0;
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
                text_items += 1;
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
    try std.testing.expect(text_items >= 9);
}

test "empty board and parse errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [2048]u8 = undefined;
    const empty = try renderSvg(arena, "kanban\n", .{}, &buffer);
    try std.testing.expectStringStartsWith(empty, "<svg ");
    try std.testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "kanban\n  root[open\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "kanban\n  []\n"));
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "kanban\n  root@{ ticket: MC-1\n"),
    );
}
