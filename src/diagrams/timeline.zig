//! Timeline diagram: parser, model, and layout.
//!
//! Syntax follows the Mermaid 12.1.0 timeline Jison grammar: a `timeline`
//! header with an optional `LR` or `TD` direction, an optional `title`,
//! `section <name>` headers, `<period> : <event> [: <event>]...` lines, and
//! continuation lines that begin with `:` and attach events to the previous
//! period. `accTitle:` and `accDescr:` are accepted like the grammar's
//! accessibility statements. A colon separates events only when whitespace or
//! the end of the line follows it, so URLs and markdown links stay intact.
//! `<br>` tags in labels are line breaks; other markup is kept literally.
//!
//! The model is arena-owned: `parse` allocates the section, period, and event
//! arrays in `arena`, while every label slice borrows `text`. Keep `text` and
//! `arena` alive while the model or a scene built from it is used. `layout`
//! allocates its item arrays, path ops, and wrapped line lists in `arena`.
//!
//! Differences from Mermaid: config and theme frontmatter are ignored
//! (callers pass the theme through `Options`), so config-only docs examples
//! produce the same diagram; `<br>` becomes a line break instead of HTML;
//! other HTML and markdown is kept literally and XML-escaped at write time.

const std = @import("std");
const ascii = std.ascii;
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const Options = @import("../options.zig").Options;
const scene = @import("../scene.zig");
const svg = @import("../svg.zig");
const text_mod = @import("../text.zig");
const Style = text_mod.Style;
const theme_mod = @import("../theme.zig");

pub const Direction = enum { lr, td };

pub const Period = struct {
    /// Borrows the parsed `text`.
    text: []const u8,
    /// Start and length of this period's events in `Model.events`.
    event_start: usize,
    event_count: usize,
    /// Index into `Model.sections`, or -1 for periods before the first section.
    section: i32,

    pub fn init(text: []const u8) Period {
        return .{
            .text = text,
            .event_start = 0,
            .event_count = 0,
            .section = -1,
        };
    }
};

pub const Model = struct {
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    direction: Direction,
    sections: []const []const u8,
    periods: []const Period,
    events: []const []const u8,

    pub const empty: Model = .{
        .title = null,
        .acc_title = null,
        .acc_descr = null,
        .direction = .lr,
        .sections = &.{},
        .periods = &.{},
        .events = &.{},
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

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

/// Returns the rest of `line` after `word` when `word` ends at whitespace or
/// the end of the line. Matching is ASCII case-insensitive like Mermaid's
/// timeline lexer.
fn keywordRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (line.len < word.len) return null;
    if (!ascii.eqlIgnoreCase(line[0..word.len], word)) return null;
    if (line.len == word.len) return line[word.len..];
    if (!isSpace(line[word.len])) return null;
    return line[word.len..];
}

/// Drops full-line `%%` and `#` comments. `#` inside a title, section, event,
/// or period is text, as the upstream specs require.
fn stripLineComment(raw_line: []const u8) []const u8 {
    const trimmed = mem.trim(u8, raw_line, " \t");
    if (trimmed.len == 0) return trimmed;
    if (mem.startsWith(u8, trimmed, "%%")) return trimmed[0..0];
    if (trimmed[0] == '#') return trimmed[0..0];
    return trimmed;
}

fn parseHeader(line: []const u8, model: *Model) !void {
    const rest = keywordRest(line, "timeline") orelse return error.InvalidSyntax;
    const direction = mem.trim(u8, rest, " \t");
    if (direction.len == 0) {
        model.direction = .lr;
        return;
    }
    if (ascii.eqlIgnoreCase(direction, "lr")) {
        model.direction = .lr;
        return;
    }
    if (ascii.eqlIgnoreCase(direction, "td")) {
        model.direction = .td;
        return;
    }
    return error.InvalidSyntax;
}

/// Returns the value after `word:` when `word` is followed by optional blanks
/// and a colon.
fn accessValue(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    var i = word.len;
    while (i < line.len and isSpace(line[i])) : (i += 1) {}
    if (i >= line.len or line[i] != ':') return null;
    return mem.trim(u8, line[i + 1 ..], " \t");
}

fn parseAccessibility(
    arena: Allocator,
    line: []const u8,
    model: *Model,
    lines: *LineIterator,
) !bool {
    if (accessValue(line, "accTitle")) |value| {
        model.acc_title = if (value.len == 0) null else value;
        return true;
    }
    if (accessValue(line, "accDescr")) |value| {
        model.acc_descr = if (value.len == 0) null else value;
        return true;
    }
    if (mem.startsWith(u8, line, "accDescr")) {
        var i: usize = "accDescr".len;
        while (i < line.len and isSpace(line[i])) : (i += 1) {}
        if (i < line.len and line[i] == '{') {
            model.acc_descr = try parseAccessBlock(arena, line[i + 1 ..], lines);
            return true;
        }
    }
    return false;
}

fn parseAccessBlock(
    arena: Allocator,
    first: []const u8,
    lines: *LineIterator,
) !?[]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    var pending = first;
    while (true) {
        if (mem.findScalar(u8, pending, '}')) |close| {
            const before = mem.trim(u8, pending[0..close], " \t");
            if (before.len > 0) try appendBlockLine(arena, &buffer, before);
            break;
        }
        const trimmed = mem.trim(u8, pending, " \t");
        if (trimmed.len > 0) try appendBlockLine(arena, &buffer, trimmed);
        pending = lines.next() orelse return error.InvalidSyntax;
    }
    if (buffer.items.len == 0) return null;
    const value = try buffer.toOwnedSlice(arena);
    return value;
}

fn appendBlockLine(
    arena: Allocator,
    buffer: *std.ArrayList(u8),
    line: []const u8,
) !void {
    if (buffer.items.len > 0) try buffer.append(arena, '\n');
    try buffer.appendSlice(arena, line);
}

/// Finds the colon that separates a period from its first event: the first
/// colon followed by whitespace or the end of the line.
fn findEventColon(line: []const u8) ?usize {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] != ':') continue;
        if (i + 1 >= line.len or isSpace(line[i + 1])) return i;
    }
    return null;
}

/// Appends the events in `from_colon` (which starts with the separating colon,
/// or is a continuation line) to `events` and returns how many were added.
/// Colons inside a URL or markdown link are not followed by whitespace and
/// stay part of the event text.
fn appendEvents(
    arena: Allocator,
    events: *std.ArrayList([]const u8),
    from_colon: []const u8,
) !usize {
    var i: usize = 0;
    if (from_colon.len > 0 and from_colon[0] == ':') i = 1;
    var count: usize = 0;
    while (i <= from_colon.len) {
        while (i < from_colon.len and isSpace(from_colon[i])) : (i += 1) {}
        const start = i;
        while (i < from_colon.len) : (i += 1) {
            if (from_colon[i] != ':') continue;
            if (i + 1 == from_colon.len or isSpace(from_colon[i + 1])) break;
        }
        const piece = mem.trim(u8, from_colon[start..i], " \t");
        if (piece.len > 0) {
            try events.append(arena, piece);
            count += 1;
        }
        if (i >= from_colon.len) break;
        i += 1;
    }
    return count;
}

fn addPeriod(
    arena: Allocator,
    line: []const u8,
    section_count: usize,
    periods: *std.ArrayList(Period),
    events: *std.ArrayList([]const u8),
) !void {
    const colon = findEventColon(line);
    const period_text = if (colon) |index|
        mem.trim(u8, line[0..index], " \t")
    else
        mem.trim(u8, line, " \t");
    if (period_text.len == 0) return error.InvalidSyntax;
    const start = events.items.len;
    var count: usize = 0;
    if (colon) |index| count = try appendEvents(arena, events, line[index..]);
    try periods.append(arena, .{
        .text = period_text,
        .event_start = start,
        .event_count = count,
        .section = if (section_count == 0) -1 else @intCast(section_count - 1),
    });
}

fn addContinuation(
    arena: Allocator,
    line: []const u8,
    periods: *std.ArrayList(Period),
    events: *std.ArrayList([]const u8),
) !void {
    if (periods.items.len == 0) return error.EventWithoutPeriod;
    const count = try appendEvents(arena, events, line);
    periods.items[periods.items.len - 1].event_count += count;
}

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var model: Model = .empty;
    var lines: LineIterator = .{ .rest = text };
    var header_seen = false;
    var sections: std.ArrayList([]const u8) = .empty;
    var periods: std.ArrayList(Period) = .empty;
    var events: std.ArrayList([]const u8) = .empty;

    while (lines.next()) |raw_line| {
        const line = stripLineComment(raw_line);
        if (line.len == 0) continue;
        if (!header_seen) {
            try parseHeader(line, &model);
            header_seen = true;
            continue;
        }
        if (try parseAccessibility(arena, line, &model, &lines)) continue;
        if (keywordRest(line, "title")) |rest| {
            const trimmed = mem.trim(u8, rest, " \t");
            model.title = if (trimmed.len == 0) null else trimmed;
            continue;
        }
        if (keywordRest(line, "section")) |rest| {
            try sections.append(arena, mem.trim(u8, rest, " \t"));
            continue;
        }
        if (line[0] == ':') {
            try addContinuation(arena, line, &periods, &events);
            continue;
        }
        try addPeriod(arena, line, sections.items.len, &periods, &events);
    }

    if (!header_seen) return error.InvalidSyntax;
    model.sections = try sections.toOwnedSlice(arena);
    model.periods = try periods.toOwnedSlice(arena);
    model.events = try events.toOwnedSlice(arena);
    return model;
}

// ---------------------------------------------------------------------------
// Layout

const card_pad_x: f32 = 10;
const card_pad_y: f32 = 8;
const col_gap: f32 = 20;
const group_gap: f32 = 8;
const section_pad_x: f32 = 10;
const section_pad_y: f32 = 6;
const section_gap_below: f32 = 8;
const axis_gap: f32 = 16;
const event_axis_gap: f32 = 20;
const event_gap: f32 = 8;
const row_gap: f32 = 20;
const tail: f32 = 12;
const min_col_width: f32 = 72;
const min_section_width: f32 = 96;
const max_period_width: f32 = 160;
const max_event_width: f32 = 240;
const title_gap: f32 = 12;
const dot_radius: f32 = 4;
const arrow_len: f32 = 8;
const arrow_half: f32 = 4;

const LabelLine = struct {
    text: []const u8,
    width: f32 = 0,
};

const Label = struct {
    lines: []const LabelLine = &.{},
    width: f32 = 0,
    height: f32 = 0,
};

const TextStyle = struct {
    size: f32,
    style: Style = .{},
    max_width: f32,
    line_step: f32,
};

const Br = struct { start: usize, end: usize };

/// Finds the next `<br>`, `<br/>`, `<br />`, or mixed-case variant.
fn findBr(raw: []const u8, from: usize) ?Br {
    var i = from;
    while (i < raw.len) : (i += 1) {
        if (raw[i] != '<') continue;
        if (i + 3 > raw.len) continue;
        if (ascii.toLower(raw[i + 1]) != 'b' or ascii.toLower(raw[i + 2]) != 'r') continue;
        var j = i + 3;
        while (j < raw.len and raw[j] == ' ') : (j += 1) {}
        if (j < raw.len and raw[j] == '/') j += 1;
        while (j < raw.len and raw[j] == ' ') : (j += 1) {}
        if (j < raw.len and raw[j] == '>') return .{ .start = i, .end = j + 1 };
    }
    return null;
}

fn appendMeasuredLine(
    arena: Allocator,
    out: *std.ArrayList(LabelLine),
    measurer: text_mod.TextMeasurer,
    slice: []const u8,
    spec: TextStyle,
) !void {
    try out.append(arena, .{
        .text = slice,
        .width = measurer.width(slice, spec.size, spec.style),
    });
}

/// Wraps one `<br>`-free line at `spec.max_width`. Prefers word boundaries and
/// hard-breaks only a single word wider than a line, by code point. Every
/// returned slice borrows `hard`.
fn wrapHardLine(
    arena: Allocator,
    out: *std.ArrayList(LabelLine),
    measurer: text_mod.TextMeasurer,
    hard: []const u8,
    spec: TextStyle,
) !void {
    if (hard.len == 0) return;
    if (measurer.width(hard, spec.size, spec.style) <= spec.max_width) {
        try appendMeasuredLine(arena, out, measurer, hard, spec);
        return;
    }
    var cur_start: usize = 0;
    var cur_end: usize = 0;
    var has_cur = false;
    var i: usize = 0;
    while (i < hard.len) {
        while (i < hard.len and isSpace(hard[i])) : (i += 1) {}
        if (i >= hard.len) break;
        const word_start = i;
        while (i < hard.len and !isSpace(hard[i])) : (i += 1) {}
        const word_end = i;
        if (has_cur and
            measurer.width(hard[cur_start..word_end], spec.size, spec.style) <= spec.max_width)
        {
            cur_end = word_end;
            continue;
        }
        if (has_cur) {
            try appendMeasuredLine(arena, out, measurer, hard[cur_start..cur_end], spec);
            has_cur = false;
        }
        if (measurer.width(hard[word_start..word_end], spec.size, spec.style) <= spec.max_width) {
            cur_start = word_start;
            cur_end = word_end;
            has_cur = true;
            continue;
        }
        var piece_start = word_start;
        var idx = word_start;
        var piece_width: f32 = 0;
        while (idx < word_end) {
            const seq_len: usize = std.unicode.utf8ByteSequenceLength(hard[idx]) catch 1;
            const next = @min(idx + seq_len, word_end);
            const cp_width = measurer.width(hard[idx..next], spec.size, spec.style);
            if (piece_width > 0 and piece_width + cp_width > spec.max_width) {
                try appendMeasuredLine(arena, out, measurer, hard[piece_start..idx], spec);
                piece_start = idx;
                piece_width = 0;
            }
            piece_width += cp_width;
            idx = next;
        }
        if (piece_start < word_end) {
            cur_start = piece_start;
            cur_end = word_end;
            has_cur = true;
        }
    }
    if (has_cur) try appendMeasuredLine(arena, out, measurer, hard[cur_start..cur_end], spec);
}

/// Splits `raw` on `<br>` tags and wraps each hard line to `spec.max_width`.
fn wrapLabel(
    arena: Allocator,
    measurer: text_mod.TextMeasurer,
    raw: []const u8,
    spec: TextStyle,
) !Label {
    var out: std.ArrayList(LabelLine) = .empty;
    var start: usize = 0;
    var pos: usize = 0;
    while (true) {
        if (findBr(raw, pos)) |br| {
            const hard = mem.trim(u8, raw[start..br.start], " \t\r\n");
            try wrapHardLine(arena, &out, measurer, hard, spec);
            pos = br.end;
            start = br.end;
            continue;
        }
        const hard = mem.trim(u8, raw[start..], " \t\r\n");
        try wrapHardLine(arena, &out, measurer, hard, spec);
        break;
    }
    if (out.items.len == 0) try out.append(arena, .{ .text = raw[0..0], .width = 0 });
    const lines = try out.toOwnedSlice(arena);
    var width: f32 = 0;
    for (lines) |line| width = @max(width, line.width);
    const height = @as(f32, @floatFromInt(lines.len)) * spec.line_step;
    return .{ .lines = lines, .width = width, .height = height };
}

fn hex(rgb: u24) scene.Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
        .a = 1.0,
    };
}

fn seriesColor(th: theme_mod.Theme, index: usize) scene.Color {
    const palette = [_]scene.Color{
        th.primary_color,
        th.secondary_color,
        th.tertiary,
        hex(0xB9FF20),
        hex(0xB9B9FF),
        hex(0xFFFF45),
        hex(0xD9FF86),
        hex(0xFF86FF),
        hex(0x20FFFF),
        hex(0xFF2020),
        hex(0xFF20FF),
        hex(0x20FF90),
    };
    return palette[index % palette.len];
}

fn neutralColor() scene.Color {
    return hex(0xCFCFCF);
}

fn textOn(color: scene.Color, th: theme_mod.Theme) scene.Color {
    const brightness = 0.299 * @as(f32, @floatFromInt(color.r)) +
        0.587 * @as(f32, @floatFromInt(color.g)) +
        0.114 * @as(f32, @floatFromInt(color.b));
    if (brightness < 140) return .{ .r = 0xFF, .g = 0xFF, .b = 0xFF, .a = 1.0 };
    return th.text_color;
}

fn cardFill(color: scene.Color) scene.Color {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = 0.16 };
}

fn cardStroke(color: scene.Color) scene.Color {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = 0.55 };
}

fn eventSize(th: theme_mod.Theme) f32 {
    return @max(11, @round(th.font_size * 0.875));
}

fn titleSize(th: theme_mod.Theme) f32 {
    return th.font_size + 2;
}

const Group = struct {
    section: i32,
    period_start: usize = 0,
    period_count: usize = 0,
    x: f32 = 0,
    w: f32 = 0,
    header: Label = .{},
};

const Measured = struct {
    periods: []Label,
    events: []Label,
    colors: []scene.Color,
    groups: []Group,
    has_sections: bool,
};

fn buildGroups(arena: Allocator, model: Model) ![]Group {
    const section_count = model.sections.len;
    const counts = try arena.alloc(usize, section_count);
    @memset(counts, 0);
    var leading: usize = 0;
    for (model.periods) |period| {
        if (period.section < 0) {
            leading += 1;
        } else {
            const index: usize = @intCast(period.section);
            if (index >= section_count) return error.InvalidModel;
            counts[index] += 1;
        }
    }
    var groups: std.ArrayList(Group) = .empty;
    if (leading > 0) {
        try groups.append(arena, .{ .section = -1, .period_count = leading });
    }
    var cursor: usize = leading;
    for (counts, 0..) |count, index| {
        try groups.append(arena, .{
            .section = @intCast(index),
            .period_start = cursor,
            .period_count = count,
        });
        cursor += count;
    }
    if (cursor != model.periods.len) return error.InvalidModel;
    return groups.toOwnedSlice(arena);
}

fn measureAll(arena: Allocator, model: Model, opts: Options) !Measured {
    const th = opts.theme;
    const period_spec: TextStyle = .{
        .size = th.font_size,
        .max_width = max_period_width,
        .line_step = th.font_size * th.label_line_height,
    };
    const ev_size = eventSize(th);
    const event_spec: TextStyle = .{
        .size = ev_size,
        .max_width = max_event_width,
        .line_step = ev_size * th.label_line_height,
    };
    const period_labels = try arena.alloc(Label, model.periods.len);
    for (model.periods, 0..) |period, index| {
        period_labels[index] = try wrapLabel(arena, opts.measurer, period.text, period_spec);
    }
    const event_labels = try arena.alloc(Label, model.events.len);
    for (model.events, 0..) |event, index| {
        event_labels[index] = try wrapLabel(arena, opts.measurer, event, event_spec);
    }
    const colors = try arena.alloc(scene.Color, model.periods.len);
    for (model.periods, 0..) |period, index| {
        colors[index] = if (period.section >= 0)
            seriesColor(th, @intCast(period.section))
        else if (model.sections.len > 0)
            neutralColor()
        else
            seriesColor(th, index);
    }
    return .{
        .periods = period_labels,
        .events = event_labels,
        .colors = colors,
        .groups = try buildGroups(arena, model),
        .has_sections = model.sections.len > 0,
    };
}

fn addCenteredLabel(
    items: []scene.Item,
    at: *usize,
    label: Label,
    center_x: f32,
    top_y: f32,
    step: f32,
    size: f32,
    weight: scene.FontWeight,
    color: scene.Color,
) void {
    for (label.lines, 0..) |line, index| {
        const y = top_y + step * (@as(f32, @floatFromInt(index)) + 0.5);
        items[at.*] = .{ .text = .{
            .pos = .{ .x = center_x, .y = y },
            .text = line.text,
            .size = size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = weight,
            .color = color,
        } };
        at.* += 1;
    }
}

fn addTitle(
    items: []scene.Item,
    at: *usize,
    model: Model,
    title_label: Label,
    total_width: f32,
    pad: f32,
    title_step: f32,
    size: f32,
    th: theme_mod.Theme,
) void {
    if (model.title == null) return;
    addCenteredLabel(
        items,
        at,
        title_label,
        total_width / 2,
        pad,
        title_step,
        size,
        .bold,
        th.text_color,
    );
}

fn addPathItem(
    items: []scene.Item,
    at: *usize,
    ops: []const scene.PathOp,
    paint: scene.Paint,
) void {
    items[at.*] = .{ .path = .{ .ops = ops, .paint = paint } };
    at.* += 1;
}

fn addArrowOps(ops: []scene.PathOp, tip_x: f32, tip_y: f32, dir_x: f32, dir_y: f32) void {
    const base_x = tip_x - dir_x * arrow_len;
    const base_y = tip_y - dir_y * arrow_len;
    const perp_x = -dir_y * arrow_half;
    const perp_y = dir_x * arrow_half;
    ops[0] = .{ .move_to = .{ .x = tip_x, .y = tip_y } };
    ops[1] = .{ .line_to = .{ .x = base_x + perp_x, .y = base_y + perp_y } };
    ops[2] = .{ .line_to = .{ .x = base_x - perp_x, .y = base_y - perp_y } };
    ops[3] = .close;
}

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const measured = try measureAll(arena, model, opts);
    return switch (model.direction) {
        .lr => layoutLr(arena, model, opts, measured),
        .td => layoutTd(arena, model, opts, measured),
    };
}

fn layoutLr(
    arena: Allocator,
    model: Model,
    opts: Options,
    m: Measured,
) !scene.Scene {
    const th = opts.theme;
    const pad = th.diagram_padding;
    const period_step = th.font_size * th.label_line_height;
    const ev_size = eventSize(th);
    const event_step = ev_size * th.label_line_height;
    const t_size = titleSize(th);
    const title_step = t_size * th.label_line_height;
    const count = model.periods.len;

    const col_w = try arena.alloc(f32, count);
    const col_x = try arena.alloc(f32, count);
    var chip_h: f32 = 0;
    for (model.periods, 0..) |period, index| {
        const end = period.event_start + period.event_count;
        if (end > m.events.len) return error.InvalidModel;
        var width = m.periods[index].width;
        for (m.events[period.event_start..end]) |event| width = @max(width, event.width);
        col_w[index] = @max(min_col_width, width + 2 * card_pad_x);
        chip_h = @max(chip_h, m.periods[index].height);
    }
    chip_h += 2 * card_pad_y;

    const section_spec_base: TextStyle = .{
        .size = th.font_size,
        .style = .{ .bold = true },
        .max_width = max_period_width,
        .line_step = period_step,
    };
    var body_w: f32 = 0;
    var section_label_h: f32 = 0;
    for (m.groups) |*group| {
        const section_text = sectionText(model, group.section);
        if (group.period_count == 0) {
            var spec = section_spec_base;
            spec.max_width = 240;
            group.header = try wrapLabel(arena, opts.measurer, section_text, spec);
            group.w = @max(min_section_width, group.header.width + 2 * section_pad_x);
        } else {
            const end = group.period_start + group.period_count;
            var width: f32 = 0;
            for (col_w[group.period_start..end], 0..) |value, index| {
                if (index > 0) width += col_gap;
                width += value;
            }
            group.w = width;
            if (group.section >= 0) {
                var spec = section_spec_base;
                spec.max_width = @max(60, group.w - 2 * section_pad_x);
                group.header = try wrapLabel(arena, opts.measurer, section_text, spec);
            }
        }
        if (group.section >= 0) section_label_h = @max(section_label_h, group.header.height);
    }
    for (m.groups, 0..) |group, index| {
        if (index > 0) body_w += group_gap;
        body_w += group.w;
    }
    var cursor_x: f32 = 0;
    for (m.groups, 0..) |*group, index| {
        if (index > 0) cursor_x += group_gap;
        group.x = cursor_x;
        cursor_x += group.w;
        const end = group.period_start + group.period_count;
        var cx = group.x;
        for (col_w[group.period_start..end], 0..) |value, offset| {
            if (offset > 0) cx += col_gap;
            col_x[group.period_start + offset] = cx;
            cx += value;
        }
    }

    const header_h: f32 = if (m.has_sections) section_label_h + 2 * section_pad_y else 0;
    const periods_top: f32 = if (m.has_sections) header_h + section_gap_below else 0;
    const axis_y: f32 = periods_top + chip_h + axis_gap;
    const events_top: f32 = axis_y + event_axis_gap;
    var max_events_h: f32 = 0;
    for (model.periods) |period| {
        const end = period.event_start + period.event_count;
        var height: f32 = 0;
        for (m.events[period.event_start..end], 0..) |event, index| {
            if (index > 0) height += event_gap;
            height += event.height + 2 * card_pad_y;
        }
        max_events_h = @max(max_events_h, height);
    }
    const has_periods = count > 0;
    const body_h: f32 = if (!has_periods)
        (if (m.has_sections) header_h else 0)
    else if (max_events_h > 0)
        @max(axis_y + tail, events_top + max_events_h)
    else
        axis_y + tail;

    var title_label: Label = .{};
    if (model.title) |title| {
        const spec: TextStyle = .{
            .size = t_size,
            .style = .{ .bold = true },
            .max_width = @max(body_w, 320),
            .line_step = title_step,
        };
        title_label = try wrapLabel(arena, opts.measurer, title, spec);
    }
    const content_w = @max(body_w, title_label.width);
    const offset_x = (content_w - body_w) / 2;
    const title_h: f32 = if (model.title != null) title_label.height + title_gap else 0;
    const total_w = content_w + 2 * pad;
    const total_h = pad + title_h + body_h + pad;
    const origin_x = pad + offset_x;
    const origin_y = pad + title_h;

    var item_count: usize = if (model.title != null) title_label.lines.len else 0;
    var section_rects: usize = 0;
    var section_texts: usize = 0;
    for (m.groups) |group| {
        if (group.section < 0) continue;
        section_rects += 1;
        section_texts += group.header.lines.len;
    }
    var period_texts: usize = 0;
    for (m.periods) |label| period_texts += label.lines.len;
    var event_texts: usize = 0;
    for (m.events) |label| event_texts += label.lines.len;
    item_count += section_rects + section_texts;
    item_count += count + period_texts;
    item_count += count; // Connectors.
    if (has_periods) item_count += 2; // Axis and arrowhead.
    item_count += count; // Dots.
    item_count += model.events.len + event_texts;

    const items = try arena.alloc(scene.Item, item_count);
    const connector_ops: []scene.PathOp = if (has_periods)
        try arena.alloc(scene.PathOp, count * 2)
    else
        &.{};
    const axis_ops: []scene.PathOp = if (has_periods)
        try arena.alloc(scene.PathOp, 2)
    else
        &.{};
    const arrow_ops: []scene.PathOp = if (has_periods)
        try arena.alloc(scene.PathOp, 4)
    else
        &.{};
    var at: usize = 0;
    addTitle(items, &at, model, title_label, total_w, pad, title_step, t_size, th);

    for (m.groups) |group| {
        if (group.section < 0) continue;
        const color = seriesColor(th, @intCast(group.section));
        items[at] = .{ .rect = .{
            .rect = .{ .x = origin_x + group.x, .y = origin_y, .w = group.w, .h = header_h },
            .radius = th.radius,
            .paint = .{ .fill = color },
        } };
        at += 1;
        addCenteredLabel(
            items,
            &at,
            group.header,
            origin_x + group.x + group.w / 2,
            origin_y + (header_h - group.header.height) / 2,
            period_step,
            th.font_size,
            .bold,
            textOn(color, th),
        );
    }

    const line_paint: scene.Paint = .{ .stroke = th.line_color, .stroke_width = 1.2 };
    for (model.periods, 0..) |period, index| {
        const cx = origin_x + col_x[index] + col_w[index] / 2;
        const start_y = origin_y + periods_top + chip_h;
        const end_y = origin_y + (if (period.event_count > 0) events_top else axis_y);
        const ops = connector_ops[index * 2 ..][0..2];
        ops[0] = .{ .move_to = .{ .x = cx, .y = start_y } };
        ops[1] = .{ .line_to = .{ .x = cx, .y = end_y } };
        addPathItem(items, &at, ops, line_paint);
    }
    if (has_periods) {
        const first_cx = origin_x + col_x[0] + col_w[0] / 2;
        const last_cx = origin_x + col_x[count - 1] + col_w[count - 1] / 2;
        const y = origin_y + axis_y;
        axis_ops[0] = .{ .move_to = .{ .x = first_cx, .y = y } };
        axis_ops[1] = .{ .line_to = .{ .x = last_cx + tail, .y = y } };
        addPathItem(items, &at, axis_ops, .{ .stroke = th.line_color, .stroke_width = 1.5 });
        addArrowOps(arrow_ops, last_cx + tail + arrow_len, y, 1, 0);
        addPathItem(items, &at, arrow_ops, .{ .fill = th.line_color });
    }
    for (model.periods, 0..) |_, index| {
        const cx = origin_x + col_x[index] + col_w[index] / 2;
        items[at] = .{ .ellipse = .{
            .rect = .{
                .x = cx - dot_radius,
                .y = origin_y + axis_y - dot_radius,
                .w = dot_radius * 2,
                .h = dot_radius * 2,
            },
            .paint = .{
                .fill = m.colors[index],
                .stroke = th.background,
                .stroke_width = 1.5,
            },
        } };
        at += 1;
    }
    for (model.periods, 0..) |_, index| {
        const rect_x = origin_x + col_x[index];
        items[at] = .{ .rect = .{
            .rect = .{ .x = rect_x, .y = origin_y + periods_top, .w = col_w[index], .h = chip_h },
            .radius = th.radius,
            .paint = .{ .fill = m.colors[index] },
        } };
        at += 1;
        addCenteredLabel(
            items,
            &at,
            m.periods[index],
            rect_x + col_w[index] / 2,
            origin_y + periods_top + (chip_h - m.periods[index].height) / 2,
            period_step,
            th.font_size,
            .normal,
            textOn(m.colors[index], th),
        );
    }
    for (model.periods, 0..) |period, index| {
        const rect_x = origin_x + col_x[index];
        var y = origin_y + events_top;
        const end = period.event_start + period.event_count;
        for (m.events[period.event_start..end]) |label| {
            const card_h = label.height + 2 * card_pad_y;
            items[at] = .{ .rect = .{
                .rect = .{ .x = rect_x, .y = y, .w = col_w[index], .h = card_h },
                .radius = th.radius,
                .paint = .{
                    .fill = cardFill(m.colors[index]),
                    .stroke = cardStroke(m.colors[index]),
                    .stroke_width = 1.0,
                },
            } };
            at += 1;
            addCenteredLabel(
                items,
                &at,
                label,
                rect_x + col_w[index] / 2,
                y + card_pad_y,
                event_step,
                ev_size,
                .normal,
                th.text_color,
            );
            y += card_h + event_gap;
        }
    }
    assert(at == item_count);

    return .{
        .view_box = .{ .x = 0, .y = 0, .w = total_w, .h = total_h },
        .items = items,
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

fn sectionText(model: Model, section: i32) []const u8 {
    if (section < 0) return "";
    return model.sections[@intCast(section)];
}

fn layoutTd(
    arena: Allocator,
    model: Model,
    opts: Options,
    m: Measured,
) !scene.Scene {
    const th = opts.theme;
    const pad = th.diagram_padding;
    const period_step = th.font_size * th.label_line_height;
    const ev_size = eventSize(th);
    const event_step = ev_size * th.label_line_height;
    const t_size = titleSize(th);
    const title_step = t_size * th.label_line_height;
    const count = model.periods.len;

    var period_col_w: f32 = 0;
    var chip_h: f32 = 0;
    for (m.periods) |label| {
        period_col_w = @max(period_col_w, label.width + 2 * card_pad_x);
        chip_h = @max(chip_h, label.height);
    }
    if (count > 0) period_col_w = @max(period_col_w, 88);
    chip_h += 2 * card_pad_y;
    var event_col_w: f32 = 0;
    for (m.events) |label| event_col_w = @max(event_col_w, label.width + 2 * card_pad_x);
    if (model.events.len > 0) event_col_w = @max(event_col_w, 140);
    const axis_x: f32 = period_col_w + 10;
    const events_x: f32 = axis_x + 14;
    const body_w: f32 = if (count == 0)
        0
    else if (model.events.len > 0)
        events_x + event_col_w
    else
        period_col_w + 40;

    const section_spec: TextStyle = .{
        .size = th.font_size,
        .style = .{ .bold = true },
        .max_width = @max(60, body_w - 2 * section_pad_x),
        .line_step = period_step,
    };
    var section_label_h: f32 = 0;
    for (m.groups) |*group| {
        if (group.section < 0) continue;
        group.header = try wrapLabel(
            arena,
            opts.measurer,
            sectionText(model, group.section),
            section_spec,
        );
        section_label_h = @max(section_label_h, group.header.height);
    }
    const header_h: f32 = if (m.has_sections) section_label_h + 2 * section_pad_y else 0;

    const header_y = try arena.alloc(f32, m.groups.len);
    const chip_y = try arena.alloc(f32, count);
    const events_y = try arena.alloc(f32, count);
    var cursor: f32 = 0;
    var has_rows = false;
    var spine_first: f32 = 0;
    var spine_last: f32 = 0;
    for (m.groups, 0..) |group, group_index| {
        header_y[group_index] = -1;
        if (group.section >= 0) {
            header_y[group_index] = cursor;
            cursor += header_h + section_gap_below;
        }
        const end = group.period_start + group.period_count;
        for (group.period_start..end) |index| {
            const period = model.periods[index];
            var ev_h: f32 = 0;
            const ev_end = period.event_start + period.event_count;
            if (ev_end > m.events.len) return error.InvalidModel;
            for (m.events[period.event_start..ev_end], 0..) |event, k| {
                if (k > 0) ev_h += event_gap;
                ev_h += event.height + 2 * card_pad_y;
            }
            const row_h = @max(chip_h, ev_h);
            chip_y[index] = cursor + (row_h - chip_h) / 2;
            events_y[index] = cursor + (row_h - ev_h) / 2;
            const dot_y = chip_y[index] + chip_h / 2;
            if (!has_rows) {
                spine_first = dot_y;
                has_rows = true;
            }
            spine_last = dot_y;
            cursor += row_h + row_gap;
        }
    }
    const rows_bottom: f32 = if (has_rows) cursor - row_gap else cursor;
    const spine_bottom: f32 = if (has_rows) spine_last + tail + arrow_len else 0;
    const body_h = @max(rows_bottom, spine_bottom);

    var title_label: Label = .{};
    if (model.title) |title| {
        const spec: TextStyle = .{
            .size = t_size,
            .style = .{ .bold = true },
            .max_width = @max(body_w, 320),
            .line_step = title_step,
        };
        title_label = try wrapLabel(arena, opts.measurer, title, spec);
    }
    const content_w = @max(body_w, title_label.width);
    const offset_x = (content_w - body_w) / 2;
    const title_h: f32 = if (model.title != null) title_label.height + title_gap else 0;
    const total_w = content_w + 2 * pad;
    const total_h = pad + title_h + body_h + pad;
    const origin_x = pad + offset_x;
    const origin_y = pad + title_h;

    var item_count: usize = if (model.title != null) title_label.lines.len else 0;
    var section_rects: usize = 0;
    var section_texts: usize = 0;
    for (m.groups) |group| {
        if (group.section < 0) continue;
        section_rects += 1;
        section_texts += group.header.lines.len;
    }
    var period_texts: usize = 0;
    for (m.periods) |label| period_texts += label.lines.len;
    var event_texts: usize = 0;
    for (m.events) |label| event_texts += label.lines.len;
    item_count += section_rects + section_texts;
    item_count += count + period_texts;
    item_count += count; // Connectors.
    item_count += count; // Dots.
    if (has_rows) item_count += 2; // Spine and arrowhead.
    item_count += model.events.len + event_texts;

    const items = try arena.alloc(scene.Item, item_count);
    const connector_ops: []scene.PathOp = if (count > 0)
        try arena.alloc(scene.PathOp, count * 2)
    else
        &.{};
    const spine_ops: []scene.PathOp = if (has_rows)
        try arena.alloc(scene.PathOp, 2)
    else
        &.{};
    const arrow_ops: []scene.PathOp = if (has_rows)
        try arena.alloc(scene.PathOp, 4)
    else
        &.{};
    var at: usize = 0;
    addTitle(items, &at, model, title_label, total_w, pad, title_step, t_size, th);

    for (m.groups, 0..) |group, group_index| {
        if (group.section < 0) continue;
        const y = origin_y + header_y[group_index];
        const color = seriesColor(th, @intCast(group.section));
        items[at] = .{ .rect = .{
            .rect = .{ .x = origin_x, .y = y, .w = body_w, .h = header_h },
            .radius = th.radius,
            .paint = .{ .fill = color },
        } };
        at += 1;
        addCenteredLabel(
            items,
            &at,
            group.header,
            origin_x + body_w / 2,
            y + (header_h - group.header.height) / 2,
            period_step,
            th.font_size,
            .bold,
            textOn(color, th),
        );
    }

    for (model.periods, 0..) |_, index| {
        const dot_y = origin_y + chip_y[index] + chip_h / 2;
        const ops = connector_ops[index * 2 ..][0..2];
        ops[0] = .{ .move_to = .{ .x = origin_x + period_col_w, .y = dot_y } };
        ops[1] = .{ .line_to = .{ .x = origin_x + axis_x, .y = dot_y } };
        addPathItem(items, &at, ops, .{ .stroke = th.line_color, .stroke_width = 1.2 });
    }
    if (has_rows) {
        const spine_x = origin_x + axis_x;
        const top_y = origin_y + spine_first;
        const bottom_y = origin_y + spine_last + tail;
        spine_ops[0] = .{ .move_to = .{ .x = spine_x, .y = top_y } };
        spine_ops[1] = .{ .line_to = .{ .x = spine_x, .y = bottom_y } };
        addPathItem(items, &at, spine_ops, .{ .stroke = th.line_color, .stroke_width = 1.5 });
        addArrowOps(arrow_ops, spine_x, bottom_y + arrow_len, 0, 1);
        addPathItem(items, &at, arrow_ops, .{ .fill = th.line_color });
    }
    for (model.periods, 0..) |_, index| {
        const dot_y = origin_y + chip_y[index] + chip_h / 2;
        items[at] = .{ .ellipse = .{
            .rect = .{
                .x = origin_x + axis_x - dot_radius,
                .y = dot_y - dot_radius,
                .w = dot_radius * 2,
                .h = dot_radius * 2,
            },
            .paint = .{
                .fill = m.colors[index],
                .stroke = th.background,
                .stroke_width = 1.5,
            },
        } };
        at += 1;
    }
    for (model.periods, 0..) |_, index| {
        const y = origin_y + chip_y[index];
        items[at] = .{ .rect = .{
            .rect = .{ .x = origin_x, .y = y, .w = period_col_w, .h = chip_h },
            .radius = th.radius,
            .paint = .{ .fill = m.colors[index] },
        } };
        at += 1;
        addCenteredLabel(
            items,
            &at,
            m.periods[index],
            origin_x + period_col_w / 2,
            y + (chip_h - m.periods[index].height) / 2,
            period_step,
            th.font_size,
            .normal,
            textOn(m.colors[index], th),
        );
    }
    for (model.periods, 0..) |period, index| {
        var y = origin_y + events_y[index];
        const end = period.event_start + period.event_count;
        for (m.events[period.event_start..end]) |label| {
            const card_h = label.height + 2 * card_pad_y;
            items[at] = .{ .rect = .{
                .rect = .{ .x = origin_x + events_x, .y = y, .w = event_col_w, .h = card_h },
                .radius = th.radius,
                .paint = .{
                    .fill = cardFill(m.colors[index]),
                    .stroke = cardStroke(m.colors[index]),
                    .stroke_width = 1.0,
                },
            } };
            at += 1;
            addCenteredLabel(
                items,
                &at,
                label,
                origin_x + events_x + event_col_w / 2,
                y + card_pad_y,
                event_step,
                ev_size,
                .normal,
                th.text_color,
            );
            y += card_h + event_gap;
        }
    }
    assert(at == item_count);

    return .{
        .view_box = .{ .x = 0, .y = 0, .w = total_w, .h = total_h },
        .items = items,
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

// ---------------------------------------------------------------------------
// Tests

fn testStripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---")) return source;
    var pos = mem.findScalar(u8, source, '\n') orelse return source;
    pos += 1;
    while (pos < source.len) {
        const line_end = mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = mem.trim(u8, source[pos..line_end], " \t\r");
        if (mem.eql(u8, line, "---")) {
            return if (line_end < source.len) source[line_end + 1 ..] else source[source.len..];
        }
        if (line_end >= source.len) break;
        pos = line_end + 1;
    }
    return source;
}

fn loadTimelineDocs(arena: Allocator) ![]const []const u8 {
    const docs_json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/timeline-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const items = parsed.array.items;
    const docs = try arena.alloc([]const u8, items.len);
    for (items, 0..) |item, index| docs[index] = item.string;
    return docs;
}

fn expectPointInside(point: scene.Point, box: scene.Rect) !void {
    try testing.expect(point.isFinite());
    try testing.expect(point.x >= box.x);
    try testing.expect(point.x <= box.x + box.w);
    try testing.expect(point.y >= box.y);
    try testing.expect(point.y <= box.y + box.h);
}

fn expectRectInside(rect: scene.Rect, box: scene.Rect) !void {
    try testing.expect(rect.isFinite());
    try testing.expect(rect.x >= box.x);
    try testing.expect(rect.y >= box.y);
    try testing.expect(rect.x + rect.w <= box.x + box.w + 0.001);
    try testing.expect(rect.y + rect.h <= box.y + box.h + 0.001);
}

fn expectSceneFiniteInside(sc: *const scene.Scene) !void {
    const box = sc.view_box;
    try testing.expect(box.isFinite());
    try testing.expect(box.w > 0);
    try testing.expect(box.h > 0);
    for (sc.items) |item| switch (item) {
        .rect => |r| try expectRectInside(r.rect, box),
        .ellipse => |e| try expectRectInside(e.rect, box),
        .text => |t| try expectPointInside(t.pos, box),
        .path => |p| for (p.ops) |op| switch (op) {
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
        },
    };
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (mem.find(u8, haystack, needle) == null) {
        print("missing '{s}' in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn renderChecked(arena: Allocator, source: []const u8) ![]const u8 {
    const sc = try renderScene(arena, source, .{});
    try expectSceneFiniteInside(&sc);
    const buffer = try arena.alloc(u8, 1 << 20);
    var writer: Io.Writer = .fixed(buffer);
    try svg.write(&sc, &writer);
    const bytes = writer.buffered();
    try testing.expectStringStartsWith(bytes, "<svg xmlns=\"http://www.w3.org/2000/svg\" ");
    try testing.expectStringEndsWith(bytes, "</g></svg>");
    try testing.expect(mem.find(u8, bytes, "NaN") == null);
    try testing.expect(mem.find(u8, bytes, "inf") == null);
    try testing.expect(mem.find(u8, bytes, "-0\"") == null);
    return bytes;
}

test "timeline parses all 14 corpus docs examples" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadTimelineDocs(arena);
    try testing.expectEqual(@as(usize, 14), docs.len);

    var models: std.ArrayList(Model) = .empty;
    for (docs) |raw| {
        const source = testStripFrontmatter(raw);
        const model = try parse(arena, source);
        try models.append(arena, model);
    }

    // 0: title, four periods, and a continuation line for 2004.
    const m0 = models.items[0];
    try testing.expectEqualStrings("History of Social Media Platform", m0.title.?);
    try testing.expectEqual(Direction.lr, m0.direction);
    try testing.expectEqual(@as(usize, 4), m0.periods.len);
    try testing.expectEqual(@as(usize, 5), m0.events.len);
    try testing.expectEqualStrings("2002", m0.periods[0].text);
    try testing.expectEqualStrings("LinkedIn", m0.events[m0.periods[0].event_start]);
    try testing.expectEqual(@as(usize, 2), m0.periods[1].event_count);
    try testing.expectEqualStrings("Facebook", m0.events[m0.periods[1].event_start]);
    try testing.expectEqualStrings("Google", m0.events[m0.periods[1].event_start + 1]);
    try testing.expectEqual(@as(i32, -1), m0.periods[0].section);

    // 1: two inline events on one period line.
    const m1 = models.items[1];
    try testing.expectEqual(@as(usize, 2), m1.periods[1].event_count);
    try testing.expectEqualStrings("Facebook", m1.events[m1.periods[1].event_start]);
    try testing.expectEqualStrings("Google", m1.events[m1.periods[1].event_start + 1]);

    // 2: two sections, five periods, <br> kept in model text for layout.
    const m2 = models.items[2];
    try testing.expectEqual(@as(usize, 2), m2.sections.len);
    try testing.expectEqualStrings("17th-20th century", m2.sections[0]);
    try testing.expectEqualStrings("21st century", m2.sections[1]);
    try testing.expectEqual(@as(usize, 5), m2.periods.len);
    try testing.expectEqual(@as(i32, 0), m2.periods[0].section);
    try testing.expectEqual(@as(i32, 1), m2.periods[3].section);
    try testing.expectEqualStrings(
        "Machinery, Water power, Steam <br>power",
        m2.events[m2.periods[0].event_start],
    );

    // 3: continuation events attach to the previous period.
    const m3 = models.items[3];
    try testing.expectEqual(@as(usize, 4), m3.periods.len);
    try testing.expectEqual(@as(usize, 1), m3.periods[1].event_count);
    try testing.expectEqual(@as(usize, 2), m3.periods[2].event_count);
    try testing.expectEqualStrings("2300 BC", m3.periods[2].text);
    try testing.expectEqualStrings(
        "New styles of pottery and ways of burying the dead appear.",
        m3.events[m3.periods[2].event_start + 1],
    );
    try testing.expectEqual(@as(usize, 2), m3.periods[3].event_count);

    // 4: continuation after multi-event periods, sections with <br>.
    const m4 = models.items[4];
    try testing.expectEqual(@as(usize, 2), m4.sections.len);
    try testing.expectEqualStrings("2023 Q1 <br> Release Personal Tier", m4.sections[0]);
    try testing.expectEqual(@as(usize, 4), m4.periods.len);
    try testing.expectEqual(@as(usize, 3), m4.periods[0].event_count);
    try testing.expectEqual(@as(usize, 3), m4.periods[2].event_count);
    try testing.expectEqualStrings("sub-point 1c", m4.events[m4.periods[0].event_start + 2]);

    // 5: TD direction.
    const m5 = models.items[5];
    try testing.expectEqual(Direction.td, m5.direction);
    try testing.expectEqual(@as(usize, 4), m5.periods.len);

    // 6: leading whitespace and blank lines.
    const m6 = models.items[6];
    try testing.expectEqual(@as(usize, 4), m6.periods.len);
    try testing.expectEqualStrings("History of Social Media Platform", m6.title.?);

    // 7-13: config/theme variants; 7 has four periods, the rest seven.
    for (models.items[7..], 7..) |model, index| {
        if (index == 7) {
            try testing.expectEqual(@as(usize, 4), model.periods.len);
        } else {
            try testing.expectEqual(@as(usize, 7), model.periods.len);
        }
        try testing.expectEqualStrings("History of Social Media Platform", model.title.?);
    }
}

test "all timeline docs examples render deterministic finite SVG" {
    var parse_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer parse_state.deinit();
    const docs = try loadTimelineDocs(parse_state.allocator());
    try testing.expectEqual(@as(usize, 14), docs.len);

    for (docs, 0..) |raw, index| {
        const source = testStripFrontmatter(raw);
        var state_a: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state_a.deinit();
        var state_b: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state_b.deinit();
        const bytes_a = try renderChecked(state_a.allocator(), source);
        const bytes_b = try renderChecked(state_b.allocator(), source);
        try testing.expectEqualStrings(bytes_a, bytes_b);
        try testing.expect(mem.find(u8, bytes_a, "&lt;br") == null);
        switch (index) {
            0 => {
                try expectContains(bytes_a, "History of Social Media Platform");
                try expectContains(bytes_a, ">2002</text>");
                try expectContains(bytes_a, ">LinkedIn</text>");
                try expectContains(bytes_a, ">Google</text>");
                try expectContains(bytes_a, ">Twitter</text>");
            },
            1 => {
                try expectContains(bytes_a, ">Facebook</text>");
                try expectContains(bytes_a, ">Google</text>");
            },
            2 => {
                try expectContains(bytes_a, "17th-20th century");
                try expectContains(bytes_a, "Industry 1.0");
                try expectContains(bytes_a, "Machinery, Water power, Steam");
                try expectContains(bytes_a, ">power</text>");
                try expectContains(bytes_a, "Industry 4.0");
            },
            3 => {
                try expectContains(bytes_a, "Stone Age");
                try expectContains(bytes_a, "oldest known house");
                try expectContains(bytes_a, "New styles of pottery");
                try expectContains(bytes_a, "Stonehenge");
            },
            4 => {
                try expectContains(bytes_a, ">2023 Q1</text>");
                try expectContains(bytes_a, "Release Personal Tier");
                try expectContains(bytes_a, ">Bullet 1</text>");
                try expectContains(bytes_a, "sub-point 1c");
                try expectContains(bytes_a, "Release XYZ Tier");
            },
            5 => {
                try expectContains(bytes_a, ">Bullet 4</text>");
                try expectContains(bytes_a, "Release XYZ Tier");
                try expectContains(bytes_a, "sub-point 2b");
            },
            else => {
                try expectContains(bytes_a, "History of Social Media Platform");
                try expectContains(bytes_a, ">LinkedIn</text>");
            },
        }
        if (index >= 8) try expectContains(bytes_a, ">Pinterest</text>");
    }
}

test "timeline parse handles punctuation, links, directions, and errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const semis = "timeline\n" ++
        "  title ;my;title;\n" ++
        "  section ;a;bc-123;\n" ++
        "  ;ta;sk1;: ;ev;ent1; : ;ev;ent2; : ;ev;ent3;\n";
    const m = try parse(arena, semis);
    try testing.expectEqualStrings(";my;title;", m.title.?);
    try testing.expectEqualStrings(";a;bc-123;", m.sections[0]);
    try testing.expectEqualStrings(";ta;sk1;", m.periods[0].text);
    try testing.expectEqual(@as(usize, 3), m.periods[0].event_count);
    try testing.expectEqualStrings(";ev;ent1;", m.events[0]);
    try testing.expectEqualStrings(";ev;ent2;", m.events[1]);
    try testing.expectEqualStrings(";ev;ent3;", m.events[2]);

    const hashes = "timeline\n" ++
        "  title #my#title#\n" ++
        "  section #a#bc-123#\n" ++
        "  task1: #ev#ent1# : #ev#ent2# : #ev#ent3#\n";
    const mh = try parse(arena, hashes);
    try testing.expectEqualStrings("#my#title#", mh.title.?);
    try testing.expectEqualStrings("#a#bc-123#", mh.sections[0]);
    try testing.expectEqualStrings("#ev#ent1#", mh.events[0]);
    try testing.expectEqualStrings("#ev#ent3#", mh.events[2]);

    const links = "timeline\n" ++
        "  section abc-123\n" ++
        "  task1: [event1](http://example.com)\n" ++
        "  task2: event2: event3\n" ++
        "       : event4: event5\n";
    const ml = try parse(arena, links);
    try testing.expectEqual(@as(usize, 2), ml.periods.len);
    try testing.expectEqual(@as(usize, 1), ml.periods[0].event_count);
    try testing.expectEqualStrings("[event1](http://example.com)", ml.events[0]);
    try testing.expectEqual(@as(usize, 4), ml.periods[1].event_count);
    try testing.expectEqualStrings("event4", ml.events[3]);
    try testing.expectEqualStrings("event5", ml.events[4]);

    const td = try parse(arena, "timeline TD\nsection abc-123\n");
    try testing.expectEqual(Direction.td, td.direction);
    try testing.expectEqual(@as(usize, 1), td.sections.len);
    try testing.expectEqual(@as(usize, 0), td.periods.len);
    const lr = try parse(arena, "timeline LR\nsection abc-123\n");
    try testing.expectEqual(Direction.lr, lr.direction);

    const bare = try parse(arena, "timeline\nsection abc-123\n task1\n task2\n");
    try testing.expectEqual(@as(usize, 2), bare.periods.len);
    try testing.expectEqual(@as(usize, 0), bare.periods[0].event_count);
    try testing.expectEqualStrings("task2", bare.periods[1].text);

    const access_source = "timeline\n" ++
        "accTitle: a neat title\n" ++
        "accDescr {\n  first line\n  second line\n}\n" ++
        "2002 : x\n";
    const access = try parse(arena, access_source);
    try testing.expectEqualStrings("a neat title", access.acc_title.?);
    try testing.expectEqualStrings("first line\nsecond line", access.acc_descr.?);

    try testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "timeline XX\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "timeline LR extra\n"));
    try testing.expectError(error.EventWithoutPeriod, parse(arena, "timeline\n: orphan\n"));
}

test "timeline layout edge cases stay finite and inside the view box" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const empty = try renderScene(arena, "timeline\n", .{});
    try expectSceneFiniteInside(&empty);
    try testing.expectEqual(@as(usize, 0), empty.items.len);

    const sources = [_][]const u8{
        "timeline\n2002\n",
        "timeline\ntitle Only A Title\n",
        "timeline TD\nsection Empty\nsection Full\n2002 : x\n2003 : y : z\n",
        "timeline\n1999 : before\nsection S\n2000 : inside\n",
        "timeline\n2002 : supercalifragilisticexpialidocious supercalifragilisticexpialidocious\n",
        "timeline\n标题 : 事件 😀 日本語\n",
        "timeline TD\n2001 : alpha <br> beta\n2002 : gamma\n",
    };
    for (sources) |source| {
        const sc = try renderScene(arena, source, .{});
        try expectSceneFiniteInside(&sc);
        try testing.expect(sc.view_box.w > 0);
    }

    const long_word = try renderScene(
        arena,
        "timeline\n2002 : " ++
            "supercalifragilisticexpialidocious" ++
            "supercalifragilisticexpialidocious" ++
            "supercalifragilisticexpialidocious\n",
        .{},
    );
    var text_count: usize = 0;
    for (long_word.items) |item| {
        if (item == .text) text_count += 1;
    }
    try testing.expect(text_count >= 4);
}

test "timeline renders a generated 50-period diagram deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "timeline\n title Generated Timeline\n");
    var period_count: usize = 0;
    var event_count: usize = 0;
    for (0..3) |section| {
        const header = try arena.print(" section Phase {d}\n", .{section});
        try source.appendSlice(arena, header);
        const per_section: usize = if (section == 2) 16 else 17;
        for (0..per_section) |index| {
            const id = section * 17 + index;
            const line = try arena.print(
                " {d} : event alpha {d} : event beta with a longer phrase {d} <br> second line\n",
                .{ 2000 + id, id, id },
            );
            try source.appendSlice(arena, line);
            period_count += 1;
            event_count += 2;
        }
    }
    try testing.expectEqual(@as(usize, 50), period_count);

    const model = try parse(arena, source.items);
    try testing.expectEqual(@as(usize, 50), model.periods.len);
    try testing.expectEqual(@as(usize, 100), model.events.len);

    const bytes_a = try renderChecked(arena, source.items);
    const bytes_b = try renderChecked(arena, source.items);
    try testing.expectEqualStrings(bytes_a, bytes_b);
    try expectContains(bytes_a, "Generated Timeline");
    try expectContains(bytes_a, ">2049</text>");

    const td_source = try arena.print(
        "timeline TD\n{s}",
        .{source.items["timeline\n".len..]},
    );
    const td = try renderScene(arena, td_source, .{});
    try expectSceneFiniteInside(&td);
}
