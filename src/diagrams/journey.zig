//! User journey: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0` (`journey.jison`): a `journey` header,
//! optional `title`, `accTitle:` and `accDescr:` (single line or `{ ... }`
//! block), `section <name>`, and tasks `Task name: <score>[: <actors>]` where
//! actors are comma-separated. `#` and `%%` start comments to the end of a
//! line; a `;` outside a description is a syntax error, as in the grammar.
//!
//! Layout draws a title, one horizontal band per run of tasks that share a
//! section, and a row of task cards. Each card holds the wrapped task label,
//! five score dots (filled up to the clamped score, 1 to 5) and the wrapped
//! actor list. Scores are clamped to 1..5; actor names keep their written
//! order and empty names are not drawn.
//!
//! The model is arena-owned: labels and actors borrow `text` or live in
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

const card_w: f32 = 164;
const card_gap: f32 = 14;
const card_pad: f32 = 10;
const band_gap: f32 = 8;
const dot_size: f32 = 8;
const dot_step: f32 = 13;
const dots_gap: f32 = 8;
const title_gap: f32 = 10;
const min_body: f32 = 24;
const empty_dot_stroke: scene.Color = .{ .r = 0xBB, .g = 0xBB, .b = 0xBB };

const score_colors = [5]scene.Color{
    hex(0xD9534F),
    hex(0xE67E22),
    hex(0xE0A800),
    hex(0x7FB800),
    hex(0x2E9E5B),
};

fn hex(rgb: u24) scene.Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
    };
}

pub const Task = struct {
    name: []const u8,
    score: f32,
    actors: []const []const u8,
    section: []const u8,
};

pub const Model = struct {
    title: ?[]const u8 = null,
    acc_title: ?[]const u8 = null,
    acc_descr: ?[]const u8 = null,
    sections: []const []const u8 = &.{},
    tasks: []const Task = &.{},
};

const LineReader = struct {
    rest: []const u8,
    pending: ?[]const u8 = null,

    fn next(self: *LineReader) ?[]const u8 {
        if (self.pending) |line| {
            self.pending = null;
            return line;
        }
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
    model: Model = .{},
    sections: std.ArrayList([]const u8) = .empty,
    tasks: std.ArrayList(Task) = .empty,
    current_section: []const u8 = "",

    fn init(arena: Allocator) Parser {
        return .{ .arena = arena };
    }

    fn run(self: *Parser, text: []const u8) !Model {
        var reader: LineReader = .{ .rest = text };
        var header_seen = false;
        while (reader.next()) |raw_line| {
            const trimmed = mem.trim(u8, stripComment(raw_line), " \t");
            if (trimmed.len == 0) continue;
            if (!header_seen) {
                const rest = try parseHeader(trimmed);
                header_seen = true;
                if (rest.len > 0) try self.statement(rest, &reader);
                continue;
            }
            try self.statement(trimmed, &reader);
        }
        if (!header_seen) return error.InvalidSyntax;
        return self.finish();
    }

    fn finish(self: *Parser) !Model {
        const section_slice = try self.sections.toOwnedSlice(self.arena);
        const task_slice = try self.tasks.toOwnedSlice(self.arena);
        self.model.sections = section_slice;
        self.model.tasks = task_slice;
        return self.model;
    }

    fn statement(self: *Parser, line: []const u8, reader: *LineReader) !void {
        if (mem.findScalar(u8, line, ';') != null) return error.InvalidSyntax;
        if (keywordRest(line, "title")) |rest| {
            if (mem.trim(u8, rest, " \t").len == 0) return;
            self.model.title = try normalizeSingle(self.arena, rest);
            return;
        }
        if (try self.accessibility(line, reader)) return;
        if (keywordRest(line, "section")) |rest| {
            try self.sectionLine(rest);
            return;
        }
        try self.taskLine(line);
    }

    fn accessibility(self: *Parser, line: []const u8, reader: *LineReader) !bool {
        if (mem.startsWith(u8, line, "accTitle")) {
            const after = mem.trim(u8, line["accTitle".len..], " \t");
            if (after.len > 0 and after[0] == ':') {
                self.model.acc_title = try normalizeSingle(self.arena, after[1..]);
                return true;
            }
        }
        if (mem.startsWith(u8, line, "accDescr")) {
            const after = mem.trim(u8, line["accDescr".len..], " \t");
            if (after.len > 0 and after[0] == ':') {
                self.model.acc_descr = try normalizeSingle(self.arena, after[1..]);
                return true;
            }
            if (after.len > 0 and after[0] == '{') {
                try self.accDescrBlock(after[1..], reader);
                return true;
            }
        }
        return false;
    }

    fn sectionLine(self: *Parser, rest: []const u8) !void {
        var name = mem.trim(u8, rest, " \t");
        if (mem.findScalar(u8, name, ':')) |colon| {
            name = mem.trim(u8, name[0..colon], " \t");
        }
        if (name.len == 0) return error.InvalidSyntax;
        try self.sections.append(self.arena, name);
        self.current_section = name;
    }

    fn taskLine(self: *Parser, line: []const u8) !void {
        const colon = mem.findScalar(u8, line, ':') orelse return error.InvalidSyntax;
        const name = mem.trim(u8, line[0..colon], " \t");
        if (name.len == 0) return error.InvalidSyntax;
        const rest = line[colon + 1 ..];
        var score_part = rest;
        var actors_part: ?[]const u8 = null;
        if (mem.findScalar(u8, rest, ':')) |second| {
            score_part = rest[0..second];
            actors_part = rest[second + 1 ..];
        }
        const score_text = mem.trim(u8, score_part, " \t");
        if (score_text.len == 0) return error.InvalidScore;
        const score = std.fmt.parseFloat(f32, score_text) catch return error.InvalidScore;
        if (!math.isFinite(score)) return error.InvalidScore;
        const actors = try parseActors(self.arena, actors_part);
        try self.tasks.append(self.arena, .{
            .name = name,
            .score = score,
            .actors = actors,
            .section = self.current_section,
        });
    }

    fn accDescrBlock(self: *Parser, after_open: []const u8, reader: *LineReader) !void {
        var buffer: std.ArrayList(u8) = .empty;
        var rest = after_open;
        while (true) {
            if (mem.findScalar(u8, rest, '}')) |close| {
                if (close > 0) {
                    if (buffer.items.len > 0) try buffer.append(self.arena, '\n');
                    try buffer.appendSlice(self.arena, rest[0..close]);
                }
                const tail = mem.trim(u8, rest[close + 1 ..], " \t");
                if (tail.len > 0) reader.pending = tail;
                self.model.acc_descr = try normalizeBlock(self.arena, buffer.items);
                return;
            }
            if (rest.len > 0) {
                if (buffer.items.len > 0) try buffer.append(self.arena, '\n');
                try buffer.appendSlice(self.arena, rest);
            }
            rest = reader.next() orelse return error.InvalidSyntax;
        }
    }
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var parser: Parser = .init(arena);
    return parser.run(text);
}

fn parseHeader(trimmed: []const u8) ![]const u8 {
    const keyword = "journey";
    if (trimmed.len < keyword.len) return error.InvalidSyntax;
    if (!std.ascii.eqlIgnoreCase(trimmed[0..keyword.len], keyword)) return error.InvalidSyntax;
    const rest = trimmed[keyword.len..];
    if (rest.len == 0) return "";
    if (rest[0] != ' ' and rest[0] != '\t') return error.InvalidSyntax;
    return mem.trim(u8, rest, " \t");
}

fn parseActors(arena: Allocator, actors_part: ?[]const u8) ![]const []const u8 {
    var actors: std.ArrayList([]const u8) = .empty;
    const raw = actors_part orelse {
        const empty = try actors.toOwnedSlice(arena);
        return empty;
    };
    var start: usize = 0;
    while (start <= raw.len) {
        const comma = mem.findScalarPos(u8, raw, start, ',') orelse raw.len;
        try actors.append(arena, mem.trim(u8, raw[start..comma], " \t"));
        if (comma >= raw.len) break;
        start = comma + 1;
    }
    const slice = try actors.toOwnedSlice(arena);
    return slice;
}

fn stripComment(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '#') return line[0..i];
        if (line[i] == '%' and i + 1 < line.len and line[i + 1] == '%') return line[0..i];
    }
    return line;
}

fn keywordRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    if (line.len == word.len) return line[word.len..];
    const next = line[word.len];
    if (next != ' ' and next != '\t') return null;
    return line[word.len..];
}

fn normalizeSingle(arena: Allocator, raw: []const u8) !?[]const u8 {
    const trimmed = mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return null;
    const value = try collapse(arena, trimmed);
    return value;
}

fn collapse(arena: Allocator, value: []const u8) ![]const u8 {
    var needs_rewrite = false;
    var i: usize = 0;
    while (i < value.len) {
        if (value[i] != ' ' and value[i] != '\t') {
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < value.len and (value[j] == ' ' or value[j] == '\t')) : (j += 1) {}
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
        if (value[i] != ' ' and value[i] != '\t') {
            out[n] = value[i];
            n += 1;
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < value.len and (value[j] == ' ' or value[j] == '\t')) : (j += 1) {}
        out[n] = ' ';
        n += 1;
        i = j;
    }
    return out[0..n];
}

/// Trims a multiline description and drops indentation after newlines, as
/// Mermaid's journey DB does.
fn normalizeBlock(arena: Allocator, raw: []const u8) !?[]const u8 {
    const trimmed = mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    var needs_rewrite = false;
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        if (trimmed[i] != '\n') continue;
        var j = i + 1;
        while (j < trimmed.len and (trimmed[j] == ' ' or trimmed[j] == '\t')) : (j += 1) {}
        if (j > i + 1) {
            needs_rewrite = true;
            break;
        }
    }
    if (!needs_rewrite) return trimmed;
    const out = try arena.alloc(u8, trimmed.len);
    var n: usize = 0;
    i = 0;
    while (i < trimmed.len) {
        out[n] = trimmed[i];
        n += 1;
        if (trimmed[i] == '\n') {
            i += 1;
            while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) i += 1;
        } else {
            i += 1;
        }
    }
    return out[0..n];
}

// --- layout -------------------------------------------------------------

const Metrics = struct {
    title_size: f32,
    title_line_h: f32,
    label_size: f32,
    label_line_h: f32,
    actor_size: f32,
    actor_line_h: f32,
    band_size: f32,
    band_line_h: f32,
};

const TaskLayout = struct {
    lines: []const []const u8,
    actor_lines: []const []const u8,
    level: usize,
};

const RunLayout = struct {
    start: usize,
    count: usize,
    lines: []const []const u8,
};

const ActorsText = struct {
    text: []const u8,
    count: usize,
};

fn metricsFor(opts: Options) Metrics {
    const th = opts.theme;
    const label_size = @max(th.font_size - 2, 10);
    const actor_size = @max(th.font_size - 4, 9);
    const band_size = @max(th.font_size - 3, 10);
    const title_size = th.font_size + 2;
    return .{
        .title_size = title_size,
        .title_line_h = title_size * th.label_line_height,
        .label_size = label_size,
        .label_line_h = label_size * 1.4,
        .actor_size = actor_size,
        .actor_line_h = actor_size * 1.4,
        .band_size = band_size,
        .band_line_h = band_size * 1.4,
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

/// Joins non-empty actor names with `, `; returns the count of names kept.
fn actorsText(arena: Allocator, actors: []const []const u8) !ActorsText {
    var buffer: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for (actors) |name| {
        const trimmed = mem.trim(u8, name, " \t");
        if (trimmed.len == 0) continue;
        if (count > 0) try buffer.appendSlice(arena, ", ");
        try buffer.appendSlice(arena, trimmed);
        count += 1;
    }
    const text = try buffer.toOwnedSlice(arena);
    return .{ .text = text, .count = count };
}

fn scoreLevel(score: f32) usize {
    const rounded = @round(score);
    const clamped = math.clamp(rounded, 1, 5);
    return @intFromFloat(clamped - 1);
}

const LayoutData = struct {
    title_lines: []const []const u8,
    title_width: f32,
    tasks: []const TaskLayout,
    runs: []const RunLayout,
    max_label_lines: usize,
    max_actor_lines: usize,
    max_band_lines: usize,
};

fn buildRuns(
    arena: Allocator,
    model: Model,
    measurer: TextMeasurer,
    m: Metrics,
    max_band_lines: *usize,
) ![]const RunLayout {
    var runs: std.ArrayList(RunLayout) = .empty;
    var start: usize = 0;
    while (start < model.tasks.len) {
        var end = start + 1;
        while (end < model.tasks.len and
            mem.eql(u8, model.tasks[end].section, model.tasks[start].section)) : (end += 1)
        {}
        const count = end - start;
        const run_w = @as(f32, @floatFromInt(count)) * card_w +
            @as(f32, @floatFromInt(count - 1)) * card_gap;
        const section = mem.trim(u8, model.tasks[start].section, " \t");
        const lines = if (section.len > 0)
            try wrapLines(arena, measurer, section, m.band_size, @max(run_w - 40, 60))
        else
            &[_][]const u8{};
        max_band_lines.* = @max(max_band_lines.*, lines.len);
        try runs.append(arena, .{ .start = start, .count = count, .lines = lines });
        start = end;
    }
    const slice = try runs.toOwnedSlice(arena);
    return slice;
}

fn buildLayoutData(
    arena: Allocator,
    model: Model,
    opts: Options,
    m: Metrics,
    plot_w: f32,
) !LayoutData {
    const title_max = @max(plot_w, 320);
    const title_lines = if (model.title) |title|
        try wrapLines(arena, opts.measurer, title, m.title_size, title_max)
    else
        &[_][]const u8{};
    var title_width: f32 = 0;
    for (title_lines) |line| {
        title_width = @max(title_width, opts.measurer.width(line, m.title_size, .{ .bold = true }));
    }
    const tasks = try arena.alloc(TaskLayout, model.tasks.len);
    var max_label_lines: usize = 1;
    var max_actor_lines: usize = 0;
    for (model.tasks, 0..) |task, index| {
        const lines = try wrapLines(
            arena,
            opts.measurer,
            task.name,
            m.label_size,
            card_w - 2 * card_pad,
        );
        const joined = try actorsText(arena, task.actors);
        const actor_lines = if (joined.count > 0)
            try wrapLines(arena, opts.measurer, joined.text, m.actor_size, card_w - 2 * card_pad)
        else
            &[_][]const u8{};
        tasks[index] = .{
            .lines = lines,
            .actor_lines = actor_lines,
            .level = scoreLevel(task.score),
        };
        max_label_lines = @max(max_label_lines, @max(lines.len, 1));
        max_actor_lines = @max(max_actor_lines, actor_lines.len);
    }
    var max_band_lines: usize = 0;
    const runs = try buildRuns(arena, model, opts.measurer, m, &max_band_lines);
    return .{
        .title_lines = title_lines,
        .title_width = title_width,
        .tasks = tasks,
        .runs = runs,
        .max_label_lines = max_label_lines,
        .max_actor_lines = max_actor_lines,
        .max_band_lines = max_band_lines,
    };
}

fn countItems(data: LayoutData) usize {
    var count: usize = data.title_lines.len;
    for (data.runs) |run| {
        if (run.lines.len > 0) count += 1 + run.lines.len;
    }
    for (data.tasks) |task| {
        count += 1 + task.lines.len + 5 + task.actor_lines.len;
    }
    return count;
}

fn drawTitle(
    opts: Options,
    data: LayoutData,
    width: f32,
    margin: f32,
    m: Metrics,
    items: []scene.Item,
    index: *usize,
) void {
    const th = opts.theme;
    for (data.title_lines, 0..) |line, li| {
        const y = margin + @as(f32, @floatFromInt(li)) * m.title_line_h + m.title_line_h / 2;
        items[index.*] = .{ .text = .{
            .pos = .{ .x = width / 2, .y = y },
            .text = line,
            .size = m.title_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        index.* += 1;
    }
}

fn drawRun(
    opts: Options,
    run: RunLayout,
    band_y: f32,
    band_height: f32,
    plot_x: f32,
    m: Metrics,
    items: []scene.Item,
    index: *usize,
) void {
    if (run.lines.len == 0) return;
    const th = opts.theme;
    const run_w = @as(f32, @floatFromInt(run.count)) * card_w +
        @as(f32, @floatFromInt(run.count - 1)) * card_gap;
    const run_x = plot_x + @as(f32, @floatFromInt(run.start)) * (card_w + card_gap);
    items[index.*] = .{ .rect = .{
        .rect = .{ .x = run_x, .y = band_y, .w = run_w, .h = band_height },
        .radius = 6,
        .paint = .{
            .fill = th.secondary_color,
            .stroke = th.secondary_border,
            .stroke_width = 1,
        },
    } };
    index.* += 1;
    const lines_height = @as(f32, @floatFromInt(run.lines.len)) * m.band_line_h;
    const start_y = band_y + (band_height - lines_height) / 2;
    for (run.lines, 0..) |line, li| {
        const y = start_y + @as(f32, @floatFromInt(li)) * m.band_line_h + m.band_line_h / 2;
        items[index.*] = .{ .text = .{
            .pos = .{ .x = run_x + run_w / 2, .y = y },
            .text = line,
            .size = m.band_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        index.* += 1;
    }
}

fn drawTaskCard(
    opts: Options,
    task: TaskLayout,
    card_x: f32,
    card_y: f32,
    dots_y: f32,
    actor_start_y: f32,
    card_h: f32,
    m: Metrics,
    items: []scene.Item,
    index: *usize,
) void {
    const th = opts.theme;
    items[index.*] = .{ .rect = .{
        .rect = .{ .x = card_x, .y = card_y, .w = card_w, .h = card_h },
        .radius = th.radius,
        .paint = .{
            .fill = th.primary_color,
            .stroke = th.primary_border,
            .stroke_width = 1,
        },
    } };
    index.* += 1;
    const center_x = card_x + card_w / 2;
    for (task.lines, 0..) |line, li| {
        const y = card_y + card_pad + @as(f32, @floatFromInt(li)) * m.label_line_h +
            m.label_line_h / 2;
        items[index.*] = .{ .text = .{
            .pos = .{ .x = center_x, .y = y },
            .text = line,
            .size = m.label_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = th.primary_text,
        } };
        index.* += 1;
    }
    const filled = task.level + 1;
    for (0..5) |dot| {
        const cx = center_x + (@as(f32, @floatFromInt(dot)) - 2) * dot_step;
        const is_filled = dot < filled;
        items[index.*] = .{ .ellipse = .{
            .rect = .{
                .x = cx - dot_size / 2,
                .y = dots_y,
                .w = dot_size,
                .h = dot_size,
            },
            .paint = if (is_filled)
                .{ .fill = score_colors[task.level] }
            else
                .{ .fill = th.background, .stroke = empty_dot_stroke, .stroke_width = 1 },
        } };
        index.* += 1;
    }
    for (task.actor_lines, 0..) |line, li| {
        const y = actor_start_y + @as(f32, @floatFromInt(li)) * m.actor_line_h +
            m.actor_line_h / 2;
        items[index.*] = .{ .text = .{
            .pos = .{ .x = center_x, .y = y },
            .text = line,
            .size = m.actor_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = th.text_color,
        } };
        index.* += 1;
    }
}

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    const m = metricsFor(opts);
    const margin = @max(th.diagram_padding * 2, 16);
    const n = model.tasks.len;
    const plot_w: f32 = if (n > 0)
        @as(f32, @floatFromInt(n)) * card_w + @as(f32, @floatFromInt(n - 1)) * card_gap
    else
        0;
    const data = try buildLayoutData(arena, model, opts, m, plot_w);
    const title_block: f32 = if (data.title_lines.len > 0)
        @as(f32, @floatFromInt(data.title_lines.len)) * m.title_line_h + title_gap
    else
        0;
    if (n == 0) return layoutEmpty(arena, model, opts, data, m, margin, title_block);

    const band_height: f32 = if (data.max_band_lines > 0)
        @max(28, @as(f32, @floatFromInt(data.max_band_lines)) * m.band_line_h + 10)
    else
        0;
    const band_area = if (data.max_band_lines > 0) band_height + band_gap else 0;
    const label_area = @as(f32, @floatFromInt(data.max_label_lines)) * m.label_line_h;
    const actor_area: f32 = if (data.max_actor_lines > 0)
        dots_gap + @as(f32, @floatFromInt(data.max_actor_lines)) * m.actor_line_h
    else
        0;
    const card_h = 2 * card_pad + label_area + dots_gap + dot_size + actor_area;
    const content_w = @max(@max(plot_w, data.title_width), 160);
    const width = content_w + 2 * margin;
    const height = 2 * margin + title_block + band_area + card_h;
    const plot_x = (width - plot_w) / 2;
    const band_y = margin + title_block;
    const cards_y = band_y + band_area;
    const dots_y = cards_y + card_pad + label_area + dots_gap;
    const actor_start_y = dots_y + dot_size + dots_gap;

    const items = try arena.alloc(scene.Item, countItems(data));
    var index: usize = 0;
    drawTitle(opts, data, width, margin, m, items, &index);
    for (data.runs) |run| {
        drawRun(opts, run, band_y, band_height, plot_x, m, items, &index);
    }
    for (data.tasks, 0..) |task, task_index| {
        const card_x = plot_x + @as(f32, @floatFromInt(task_index)) * (card_w + card_gap);
        drawTaskCard(
            opts,
            task,
            card_x,
            cards_y,
            dots_y,
            actor_start_y,
            card_h,
            m,
            items,
            &index,
        );
    }
    std.debug.assert(index == items.len);
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = width, .h = height },
        .items = items,
        .background = th.background,
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

fn layoutEmpty(
    arena: Allocator,
    model: Model,
    opts: Options,
    data: LayoutData,
    m: Metrics,
    margin: f32,
    title_block: f32,
) !scene.Scene {
    const th = opts.theme;
    const width = @max(data.title_width, 160) + margin * 2;
    const height = margin * 2 + if (data.title_lines.len > 0) title_block else min_body;
    const items = try arena.alloc(scene.Item, data.title_lines.len);
    var index: usize = 0;
    drawTitle(opts, data, width, margin, m, items, &index);
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = width, .h = height },
        .items = items,
        .background = th.background,
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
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
        "corpus/mermaid-12.1.0/docs/journey-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    return parsed.array.items;
}

test "parse docs example" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    try std.testing.expectEqual(@as(usize, 1), docs.len);
    const model = try parse(arena, docs[0].string);
    try std.testing.expectEqualStrings("My working day", model.title.?);
    try std.testing.expectEqual(@as(usize, 2), model.sections.len);
    try std.testing.expectEqualStrings("Go to work", model.sections[0]);
    try std.testing.expectEqualStrings("Go home", model.sections[1]);
    try std.testing.expectEqual(@as(usize, 5), model.tasks.len);

    try std.testing.expectEqualStrings("Make tea", model.tasks[0].name);
    try std.testing.expectEqual(@as(f32, 5), model.tasks[0].score);
    try std.testing.expectEqual(@as(usize, 1), model.tasks[0].actors.len);
    try std.testing.expectEqualStrings("Me", model.tasks[0].actors[0]);
    try std.testing.expectEqualStrings("Go to work", model.tasks[0].section);

    try std.testing.expectEqualStrings("Go upstairs", model.tasks[1].name);
    try std.testing.expectEqual(@as(f32, 3), model.tasks[1].score);

    try std.testing.expectEqualStrings("Do work", model.tasks[2].name);
    try std.testing.expectEqual(@as(f32, 1), model.tasks[2].score);
    try std.testing.expectEqual(@as(usize, 2), model.tasks[2].actors.len);
    try std.testing.expectEqualStrings("Me", model.tasks[2].actors[0]);
    try std.testing.expectEqualStrings("Cat", model.tasks[2].actors[1]);

    try std.testing.expectEqualStrings("Go downstairs", model.tasks[3].name);
    try std.testing.expectEqualStrings("Go home", model.tasks[3].section);
    try std.testing.expectEqualStrings("Sit down", model.tasks[4].name);
    try std.testing.expectEqual(@as(f32, 5), model.tasks[4].score);
}

test "parse spec cases" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const title_only = try parse(
        arena,
        "journey\ntitle Adding journey diagram functionality to mermaid",
    );
    try std.testing.expectEqualStrings(
        "Adding journey diagram functionality to mermaid",
        title_only.title.?,
    );
    try std.testing.expectEqual(@as(usize, 0), title_only.tasks.len);

    const descr_single = try parse(
        arena,
        "journey\n" ++
            "accDescr: A user journey for family shopping\n" ++
            "title Adding journey diagram functionality to mermaid\n" ++
            "section Order from website\n",
    );
    try std.testing.expectEqualStrings(
        "A user journey for family shopping",
        descr_single.acc_descr.?,
    );
    try std.testing.expectEqual(@as(usize, 1), descr_single.sections.len);
    try std.testing.expectEqualStrings("Order from website", descr_single.sections[0]);

    const descr_multi = try parse(
        arena,
        "journey\n" ++
            "accDescr {\n" ++
            "        A user journey for\n" ++
            "        family shopping\n" ++
            "      }" ++
            "title Adding journey diagram functionality to mermaid\n" ++
            "accTitle: Adding acc journey diagram functionality to mermaid\n" ++
            "section Order from website",
    );
    try std.testing.expectEqualStrings(
        "A user journey for\nfamily shopping",
        descr_multi.acc_descr.?,
    );
    try std.testing.expectEqualStrings(
        "Adding journey diagram functionality to mermaid",
        descr_multi.title.?,
    );
    try std.testing.expectEqualStrings(
        "Adding acc journey diagram functionality to mermaid",
        descr_multi.acc_title.?,
    );

    const acc_title_only = try parse(
        arena,
        "journey\n    accTitle: The title\n    section Order from website",
    );
    try std.testing.expect(acc_title_only.acc_descr == null);
    try std.testing.expectEqualStrings("The title", acc_title_only.acc_title.?);

    const breaks = try parse(
        arena,
        "journey\n" ++
            "title Adding gantt diagram functionality to mermaid\n" ++
            "section Line1<br>Line2<br/>Line3</br />Line4<br\t/>Line5",
    );
    try std.testing.expectStringStartsWith(breaks.sections[0], "Line1<br>Line2");

    const tasks = try parse(
        arena,
        "journey\n" ++
            "title T\n" ++
            "section Documentation\n" ++
            "A task: 5: Alice, Bob, Charlie\n" ++
            "B task: 3:Bob, Charlie\n" ++
            "C task: 5\n" ++
            "D task: 5: Charlie, Alice\n" ++
            "E task: 5:\n" ++
            "section Another section\n" ++
            "P task: 5:\n" ++
            "Q task: 5:\n" ++
            "R task: 5:",
    );
    try std.testing.expectEqual(@as(usize, 8), tasks.tasks.len);
    try std.testing.expectEqualStrings("A task", tasks.tasks[0].name);
    try std.testing.expectEqual(@as(usize, 3), tasks.tasks[0].actors.len);
    try std.testing.expectEqualStrings("Alice", tasks.tasks[0].actors[0]);
    try std.testing.expectEqualStrings("Bob", tasks.tasks[0].actors[1]);
    try std.testing.expectEqualStrings("Charlie", tasks.tasks[0].actors[2]);
    try std.testing.expectEqualStrings("Documentation", tasks.tasks[0].section);
    try std.testing.expectEqual(@as(usize, 2), tasks.tasks[1].actors.len);
    try std.testing.expectEqual(@as(usize, 0), tasks.tasks[2].actors.len);
    try std.testing.expectEqual(@as(usize, 2), tasks.tasks[3].actors.len);
    try std.testing.expectEqualStrings("Charlie", tasks.tasks[3].actors[0]);
    try std.testing.expectEqual(@as(usize, 1), tasks.tasks[4].actors.len);
    try std.testing.expectEqualStrings("", tasks.tasks[4].actors[0]);
    try std.testing.expectEqualStrings("Another section", tasks.tasks[5].section);
    try std.testing.expectEqual(@as(usize, 1), tasks.tasks[7].actors.len);
    try std.testing.expectEqualStrings("", tasks.tasks[7].actors[0]);
}

test "parse errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "journey\nsection\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "journey\nnot a task\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "journey\n: 5: Me\n"));
    try std.testing.expectError(error.InvalidScore, parse(arena, "journey\nA: nope: Me\n"));
    try std.testing.expectError(error.InvalidScore, parse(arena, "journey\nA:\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "journey\nA: 5: Me; B\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "journey\naccDescr {\n open\n"));
}

test "render docs example" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    var buffer: [65536]u8 = undefined;
    var again_buffer: [16384]u8 = undefined;
    const rendered = try renderSvg(arena, docs[0].string, .{}, &buffer);
    const again = try renderSvg(arena, docs[0].string, .{}, &again_buffer);
    try std.testing.expectEqualStrings(rendered, again);
    const sc = try renderScene(arena, docs[0].string, .{});
    try std.testing.expect(sc.view_box.isFinite());
    try std.testing.expect(sc.view_box.w > 0);
    try std.testing.expect(sc.view_box.h > 0);
    try std.testing.expectStringStartsWith(rendered, "<svg ");
    try std.testing.expect(mem.find(u8, rendered, "NaN") == null);
    try std.testing.expect(mem.find(u8, rendered, "-0\"") == null);
    try std.testing.expect(mem.find(u8, rendered, ">My working day</text>") != null);
    try std.testing.expect(mem.find(u8, rendered, ">Go to work</text>") != null);
    try std.testing.expect(mem.find(u8, rendered, ">Go home</text>") != null);
    try std.testing.expect(mem.find(u8, rendered, ">Make tea</text>") != null);
    try std.testing.expect(mem.find(u8, rendered, ">Go upstairs</text>") != null);
    try std.testing.expect(mem.find(u8, rendered, ">Do work</text>") != null);
    try std.testing.expect(mem.find(u8, rendered, ">Go downstairs</text>") != null);
    try std.testing.expect(mem.find(u8, rendered, ">Sit down</text>") != null);
    try std.testing.expect(mem.find(u8, rendered, ">Me, Cat</text>") != null);
}

test "generated 48-task journey renders deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "journey\ntitle Generated\n");
    for (0..4) |section| {
        try source.print(arena, "section Section {d}\n", .{section});
        for (0..12) |task| {
            try source.print(
                arena,
                "Task {d}: {d}: Alice, Bob\n",
                .{ task, (task % 5) + 1 },
            );
        }
    }
    var first: [65536]u8 = undefined;
    var second: [65536]u8 = undefined;
    const a = try renderSvg(arena, source.items, .{}, &first);
    const b = try renderSvg(arena, source.items, .{}, &second);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(mem.find(u8, a, ">Section 3</text>") != null);
    try std.testing.expect(mem.find(u8, a, ">Task 11</text>") != null);
    try std.testing.expect(mem.find(u8, a, ">Alice, Bob</text>") != null);
    const sc = try renderScene(arena, source.items, .{});
    try std.testing.expect(sc.view_box.isFinite());
    try std.testing.expect(sc.view_box.w > 1000);
}

test "layout score dots, determinism, finite geometry" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "journey\n  title Scale\n  section S\n  Low: 0: Me\n  High: 9: Me\n";
    var first: [32768]u8 = undefined;
    var second: [32768]u8 = undefined;
    const a = try renderSvg(arena, source, .{}, &first);
    const b = try renderSvg(arena, source, .{}, &second);
    try std.testing.expectEqualStrings(a, b);

    const sc = try renderScene(arena, source, .{});
    const box = sc.view_box;
    try std.testing.expect(box.isFinite());
    try std.testing.expect(box.w > 0);
    try std.testing.expect(box.h > 0);
    var ellipses: usize = 0;
    var filled: usize = 0;
    var empty: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .rect => |rect| {
                try std.testing.expect(rect.rect.isFinite());
                try std.testing.expect(rect.rect.x >= box.x);
                try std.testing.expect(rect.rect.y >= box.y);
                try std.testing.expect(rect.rect.x + rect.rect.w <= box.x + box.w);
                try std.testing.expect(rect.rect.y + rect.rect.h <= box.y + box.h);
            },
            .ellipse => |ellipse| {
                ellipses += 1;
                try std.testing.expect(ellipse.rect.isFinite());
                try std.testing.expect(ellipse.rect.x >= box.x);
                try std.testing.expect(ellipse.rect.y >= box.y);
                try std.testing.expect(ellipse.rect.x + ellipse.rect.w <= box.x + box.w);
                try std.testing.expect(ellipse.rect.y + ellipse.rect.h <= box.y + box.h);
                const paint = ellipse.paint;
                if (paint.stroke != null) {
                    empty += 1;
                } else {
                    filled += 1;
                }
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
        }
    }
    try std.testing.expectEqual(@as(usize, 10), ellipses);
    // Score 0 clamps to 1 filled dot; score 9 clamps to 5.
    try std.testing.expectEqual(@as(usize, 6), filled);
    try std.testing.expectEqual(@as(usize, 4), empty);
}

test "render empty journey and wrapping" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [8192]u8 = undefined;
    const bare = try renderSvg(arena, "journey\n", .{}, &buffer);
    try std.testing.expectStringStartsWith(bare, "<svg ");
    var titled_buf: [8192]u8 = undefined;
    const titled = try renderSvg(
        arena,
        "journey\ntitle Only a title\n",
        .{},
        &titled_buf,
    );
    try std.testing.expect(mem.find(u8, titled, ">Only a title</text>") != null);

    const long_source =
        "journey\n  section Planning\n" ++
        "  Prepare a very long task description that needs to wrap over several lines: 4: " ++
        "Alice, Bob, Charlie, Dana, Eve, Frank\n";
    const sc = try renderScene(arena, long_source, .{});
    try std.testing.expect(sc.view_box.isFinite());
    var text_count: usize = 0;
    for (sc.items) |item| {
        if (item == .text) text_count += 1;
    }
    try std.testing.expect(text_count > 5);
}
