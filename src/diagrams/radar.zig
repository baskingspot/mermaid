//! Radar chart: parser, model, and layout.
//!
//! Syntax follows the Mermaid 12.1.0 `radar-beta` language: a `radar-beta`
//! header (optionally followed by `:`), `title`, `accTitle:`, `accDescr:`
//! (and `accDescr { ... }`), one or more `axis id["Label"], ...` lines,
//! `curve id["Label"]{values}` (positional or named `axis: value` entries,
//! multiple curves separated by commas), and the options `ticks N`, `min N`,
//! `max N`, `showLegend true|false`, and `graticule circle|polygon`. `%%`
//! comments, blank lines, frontmatter, and init directives are ignored;
//! frontmatter config is stripped by `preprocess.zig` and is not read here.
//!
//! The model is arena-owned: `parse` allocates axis, curve, value, and label
//! storage in `arena`; unescaped labels and multi-line curve text also live
//! there, while other slices borrow `text`. Keep `text` and `arena` alive while
//! the model or a scene built from it is used. `layout` allocates the scene's
//! item, path, and scratch arrays in `arena`.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");
const TextMeasurer = @import("../text.zig").TextMeasurer;
const Theme = @import("../theme.zig").Theme;

/// Mermaid leaves radar series colors to theme `cScale` variables that
/// `theme.Theme` does not model, so the layout cycles this categorical palette,
/// matching the fixed series palette used by the other chart modules.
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

const plot_radius: f32 = 120.0;
const axis_label_gap: f32 = 16.0;
const axis_label_nudge: f32 = 4.0;
const marker_radius: f32 = 3.0;
const swatch_size: f32 = 12.0;
const legend_gap: f32 = 8.0;
const legend_row: f32 = 24.0;
const legend_chart_gap: f32 = 20.0;
const title_gap: f32 = 10.0;
const title_line_factor: f32 = 1.4;
const curve_fill_alpha: f32 = 0.2;
const curve_stroke_width: f32 = 1.5;
const swatch_fill_alpha: f32 = 0.35;
const grid_alpha: f32 = 0.35;
const spoke_alpha: f32 = 0.6;
const label_half_factor: f32 = 0.55;
const max_ticks: f64 = 32.0;
const anchor_side_threshold: f32 = 0.35;
const axis_quantum: f32 = 1e-6;

pub const Axis = struct {
    name: []const u8,
    label: []const u8,
};

pub const Curve = struct {
    name: []const u8,
    label: []const u8,
    /// Values in axis order for named entries, or as written for positional
    /// entries. A curve draws only when its length equals the axis count.
    values: []const f64,
};

pub const Graticule = enum { circle, polygon };

pub const ChartOptions = struct {
    show_legend: bool = true,
    ticks: f64 = 5,
    max: ?f64 = null,
    min: f64 = 0,
    graticule: Graticule = .circle,
};

pub const Model = struct {
    title: ?[]const u8 = null,
    acc_title: ?[]const u8 = null,
    acc_descr: ?[]const u8 = null,
    axes: []const Axis = &.{},
    curves: []const Curve = &.{},
    options: ChartOptions = .{},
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

const RawEntry = union(enum) {
    positional: f64,
    named: struct {
        axis: []const u8,
        value: f64,
    },
};

const RawCurve = struct {
    name: []const u8,
    label: []const u8,
    entries: []const RawEntry,
};

const Parser = struct {
    arena: Allocator,
    lines: LineIterator,
    axes: std.ArrayList(Axis) = .empty,
    raw_curves: std.ArrayList(RawCurve) = .empty,
    model: Model = .{},

    fn parseHeader(self: *Parser, line: []const u8) !void {
        const keyword = "radar-beta";
        if (!mem.startsWith(u8, line, keyword)) return error.InvalidSyntax;
        var rest = line[keyword.len..];
        if (rest.len > 0) {
            if (rest[0] == ':') {
                rest = rest[1..];
            } else if (rest[0] != ' ' and rest[0] != '\t') {
                return error.InvalidSyntax;
            }
        }
        const body = mem.trim(u8, rest, " \t");
        if (body.len == 0) return;
        try self.statement(body);
    }

    fn statement(self: *Parser, line: []const u8) !void {
        if (keywordRest(line, "title")) |rest| {
            self.model.title = try normalizedOrNull(self.arena, rest);
            return;
        }
        if (accColonRest(line, "accTitle")) |rest| {
            self.model.acc_title = try normalizedOrNull(self.arena, rest);
            return;
        }
        if (accColonRest(line, "accDescr")) |rest| {
            self.model.acc_descr = try normalizedOrNull(self.arena, rest);
            return;
        }
        if (accBlockRest(line, "accDescr")) |rest| {
            try self.parseAccDescrBlock(rest);
            return;
        }
        if (keywordRest(line, "axis")) |rest| {
            try self.parseAxes(rest);
            return;
        }
        if (keywordRest(line, "curve")) |rest| {
            try self.parseCurveStatement(rest);
            return;
        }
        if (keywordRest(line, "ticks")) |rest| {
            const value = try parseNumberWhole(rest);
            self.model.options.ticks = @min(value, max_ticks);
            return;
        }
        if (keywordRest(line, "max")) |rest| {
            self.model.options.max = try parseNumberWhole(rest);
            return;
        }
        if (keywordRest(line, "min")) |rest| {
            self.model.options.min = try parseNumberWhole(rest);
            return;
        }
        if (keywordRest(line, "showLegend")) |rest| {
            const value = mem.trim(u8, rest, " \t");
            if (mem.eql(u8, value, "true")) {
                self.model.options.show_legend = true;
            } else if (mem.eql(u8, value, "false")) {
                self.model.options.show_legend = false;
            } else {
                return error.InvalidSyntax;
            }
            return;
        }
        if (keywordRest(line, "graticule")) |rest| {
            const value = mem.trim(u8, rest, " \t");
            if (mem.eql(u8, value, "circle")) {
                self.model.options.graticule = .circle;
            } else if (mem.eql(u8, value, "polygon")) {
                self.model.options.graticule = .polygon;
            } else {
                return error.InvalidSyntax;
            }
            return;
        }
        return error.InvalidSyntax;
    }

    fn parseAxes(self: *Parser, text: []const u8) !void {
        var i: usize = 0;
        skipSpace(text, &i);
        if (i == text.len) return error.InvalidSyntax;
        while (true) {
            skipSpace(text, &i);
            const name = parseId(text, &i) orelse return error.InvalidSyntax;
            skipSpace(text, &i);
            var label = name;
            if (i < text.len and text[i] == '[') {
                i += 1;
                skipSpace(text, &i);
                label = try parseQuoted(self.arena, text, &i);
                skipSpace(text, &i);
                if (i >= text.len or text[i] != ']') return error.InvalidSyntax;
                i += 1;
                skipSpace(text, &i);
            }
            try self.axes.append(self.arena, .{ .name = name, .label = label });
            if (i == text.len) break;
            if (text[i] != ',') return error.InvalidSyntax;
            i += 1;
            skipSpace(text, &i);
            if (i == text.len) return error.InvalidSyntax;
        }
    }

    fn parseCurveStatement(self: *Parser, rest: []const u8) !void {
        var buffer: std.ArrayList(u8) = .empty;
        const segment = rest;
        while (true) {
            try buffer.appendSlice(self.arena, segment);
            if (bracesClosed(buffer.items)) break;
            const raw = self.lines.next() orelse return error.InvalidSyntax;
            const next_line = mem.trim(u8, stripComment(raw), " \t");
            try buffer.append(self.arena, ' ');
            try buffer.appendSlice(self.arena, next_line);
        }
        try self.parseCurveList(buffer.items);
    }

    fn parseCurveList(self: *Parser, text: []const u8) !void {
        var i: usize = 0;
        while (true) {
            skipSpace(text, &i);
            const name = parseId(text, &i) orelse return error.InvalidSyntax;
            skipSpace(text, &i);
            var label = name;
            if (i < text.len and text[i] == '[') {
                i += 1;
                skipSpace(text, &i);
                label = try parseQuoted(self.arena, text, &i);
                skipSpace(text, &i);
                if (i >= text.len or text[i] != ']') return error.InvalidSyntax;
                i += 1;
                skipSpace(text, &i);
            }
            if (i >= text.len or text[i] != '{') return error.InvalidSyntax;
            i += 1;
            const entries = try self.parseEntries(text, &i);
            try self.raw_curves.append(self.arena, .{
                .name = name,
                .label = label,
                .entries = entries,
            });
            skipSpace(text, &i);
            if (i == text.len) break;
            if (text[i] != ',') return error.InvalidSyntax;
            i += 1;
            skipSpace(text, &i);
            if (i == text.len) return error.InvalidSyntax;
        }
    }

    fn parseEntries(self: *Parser, text: []const u8, i: *usize) ![]const RawEntry {
        var entries: std.ArrayList(RawEntry) = .empty;
        try parseEntriesInto(self.arena, text, i, &entries);
        return entries.toOwnedSlice(self.arena);
    }

    fn parseAccDescrBlock(self: *Parser, first: []const u8) !void {
        var buffer: std.ArrayList(u8) = .empty;
        var rest = first;
        while (true) {
            if (mem.findScalar(u8, rest, '}')) |close| {
                try appendDescrPart(self.arena, &buffer, rest[0..close]);
                break;
            }
            try appendDescrPart(self.arena, &buffer, rest);
            const raw = self.lines.next() orelse return error.InvalidSyntax;
            rest = stripComment(raw);
        }
        self.model.acc_descr = if (buffer.items.len == 0)
            null
        else
            try buffer.toOwnedSlice(self.arena);
    }

    fn finish(self: *Parser) !Model {
        const axes = try self.axes.toOwnedSlice(self.arena);
        const curves = try self.arena.alloc(Curve, self.raw_curves.items.len);
        for (self.raw_curves.items, 0..) |raw, ci| {
            curves[ci] = try resolveCurve(self.arena, raw, axes);
        }
        self.model.axes = axes;
        self.model.curves = curves;
        return self.model;
    }
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var parser: Parser = .{ .arena = arena, .lines = .{ .rest = text } };
    var header_seen = false;
    while (parser.lines.next()) |raw_line| {
        const line = mem.trim(u8, stripComment(raw_line), " \t");
        if (line.len == 0) continue;
        if (!header_seen) {
            try parser.parseHeader(line);
            header_seen = true;
            continue;
        }
        try parser.statement(line);
    }
    if (!header_seen) return error.InvalidSyntax;
    return parser.finish();
}

fn parseEntriesInto(
    arena: Allocator,
    text: []const u8,
    i: *usize,
    entries: *std.ArrayList(RawEntry),
) !void {
    var mode: ?bool = null;
    skipSpace(text, i);
    if (i.* < text.len and text[i.*] == '}') return error.InvalidSyntax;
    while (true) {
        skipSpace(text, i);
        if (i.* >= text.len) return error.InvalidSyntax;
        const byte = text[i.*];
        const named = byte == '_' or std.ascii.isAlphabetic(byte);
        if (mode) |previous| {
            if (previous != named) return error.InvalidSyntax;
        } else {
            mode = named;
        }
        if (named) {
            const axis = parseId(text, i) orelse return error.InvalidSyntax;
            skipSpace(text, i);
            if (i.* < text.len and text[i.*] == ':') {
                i.* += 1;
                skipSpace(text, i);
            }
            const value = try parseNumber(text, i);
            try entries.append(arena, .{ .named = .{ .axis = axis, .value = value } });
        } else {
            const value = try parseNumber(text, i);
            try entries.append(arena, .{ .positional = value });
        }
        skipSpace(text, i);
        if (i.* >= text.len) return error.InvalidSyntax;
        if (text[i.*] == ',') {
            i.* += 1;
            skipSpace(text, i);
            if (i.* < text.len and text[i.*] == '}') return error.InvalidSyntax;
            continue;
        }
        if (text[i.*] == '}') {
            i.* += 1;
            return;
        }
        return error.InvalidSyntax;
    }
}

fn resolveCurve(arena: Allocator, raw: RawCurve, axes: []const Axis) !Curve {
    if (raw.entries.len == 0) return error.InvalidSyntax;
    const named_mode = switch (raw.entries[0]) {
        .named => true,
        .positional => false,
    };
    if (!named_mode) {
        const values = try arena.alloc(f64, raw.entries.len);
        for (raw.entries, 0..) |entry, ei| {
            values[ei] = switch (entry) {
                .positional => |value| value,
                .named => return error.InvalidSyntax,
            };
        }
        return .{ .name = raw.name, .label = raw.label, .values = values };
    }
    if (axes.len == 0) return error.MissingAxis;
    const values = try arena.alloc(f64, axes.len);
    const found = try arena.alloc(bool, axes.len);
    @memset(found, false);
    for (raw.entries) |entry| {
        const named = switch (entry) {
            .named => |named| named,
            .positional => return error.InvalidSyntax,
        };
        for (axes, 0..) |axis, ai| {
            if (!mem.eql(u8, axis.name, named.axis)) continue;
            if (!found[ai]) {
                values[ai] = named.value;
                found[ai] = true;
            }
            break;
        }
    }
    for (found) |seen| {
        if (!seen) return error.MissingAxis;
    }
    return .{ .name = raw.name, .label = raw.label, .values = values };
}

fn keywordRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    if (line.len == word.len) return line[word.len..];
    const next = line[word.len];
    if (next != ' ' and next != '\t') return null;
    return line[word.len..];
}

fn accColonRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    var i = word.len;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    if (i < line.len and line[i] == ':') return line[i + 1 ..];
    return null;
}

fn accBlockRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    var i = word.len;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    if (i < line.len and line[i] == '{') return line[i + 1 ..];
    return null;
}

fn skipSpace(text: []const u8, i: *usize) void {
    while (i.* < text.len and isSpace(text[i.*])) : (i.* += 1) {}
}

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn parseId(text: []const u8, i: *usize) ?[]const u8 {
    if (i.* >= text.len) return null;
    const first = text[i.*];
    if (!(std.ascii.isAlphabetic(first) or first == '_')) return null;
    const start = i.*;
    var end = i.* + 1;
    while (end < text.len) : (end += 1) {
        const byte = text[end];
        if (std.ascii.isAlphanumeric(byte) or byte == '_') continue;
        if (byte == '-') {
            if (end > start and text[end - 1] == '-') return null;
            continue;
        }
        break;
    }
    if (text[end - 1] == '-') return null;
    i.* = end;
    return text[start..end];
}

fn parseQuoted(arena: Allocator, text: []const u8, i: *usize) ![]const u8 {
    if (i.* >= text.len) return error.InvalidSyntax;
    const quote = text[i.*];
    if (quote != '"' and quote != '\'') return error.InvalidSyntax;
    const start = i.* + 1;
    var j = start;
    var has_escape = false;
    while (j < text.len) : (j += 1) {
        const byte = text[j];
        if (byte == '\\') {
            has_escape = true;
            if (j + 1 >= text.len) return error.InvalidSyntax;
            j += 1;
            continue;
        }
        if (byte == quote) break;
    }
    if (j >= text.len) return error.InvalidSyntax;
    const raw = text[start..j];
    i.* = j + 1;
    if (!has_escape) return raw;
    const out = try arena.alloc(u8, raw.len);
    var n: usize = 0;
    var k: usize = 0;
    while (k < raw.len) {
        if (raw[k] != '\\') {
            out[n] = raw[k];
            n += 1;
            k += 1;
            continue;
        }
        k += 1;
        if (k >= raw.len) break;
        out[n] = switch (raw[k]) {
            'b' => 0x08,
            'f' => 0x0C,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'v' => 0x0B,
            '0' => 0,
            else => raw[k],
        };
        n += 1;
        k += 1;
    }
    return out[0..n];
}

fn parseNumber(text: []const u8, i: *usize) !f64 {
    const start = i.*;
    var j = start;
    if (j < text.len and text[j] == '-') j += 1;
    const digits_start = j;
    while (j < text.len and std.ascii.isDigit(text[j])) : (j += 1) {}
    if (j == digits_start) return error.InvalidSyntax;
    if (j < text.len and text[j] == '.') {
        j += 1;
        const frac_start = j;
        while (j < text.len and std.ascii.isDigit(text[j])) : (j += 1) {}
        if (j == frac_start) return error.InvalidSyntax;
    }
    i.* = j;
    const value = std.fmt.parseFloat(f64, text[start..j]) catch return error.InvalidNumber;
    if (!math.isFinite(value)) return error.InvalidNumber;
    return if (value == 0) 0 else value;
}

fn parseNumberWhole(rest: []const u8) !f64 {
    var i: usize = 0;
    skipSpace(rest, &i);
    const value = try parseNumber(rest, &i);
    skipSpace(rest, &i);
    if (i != rest.len) return error.InvalidSyntax;
    return value;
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

fn bracesClosed(text: []const u8) bool {
    var quote: u8 = 0;
    var depth: i32 = 0;
    var seen_open = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const byte = text[i];
        if (quote != 0) {
            if (byte == '\\') {
                i += 1;
                continue;
            }
            if (byte == quote) quote = 0;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            quote = byte;
            continue;
        }
        if (byte == '{') {
            depth += 1;
            seen_open = true;
        } else if (byte == '}') {
            depth -= 1;
            if (depth < 0) return true;
        }
    }
    return seen_open and depth <= 0;
}

fn normalizedOrNull(arena: Allocator, value: []const u8) !?[]const u8 {
    const trimmed = mem.trim(u8, value, " \t");
    if (trimmed.len == 0) return null;
    var needs_rewrite = false;
    var i: usize = 0;
    while (i < trimmed.len) {
        if (!isBlank(trimmed[i])) {
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < trimmed.len and isBlank(trimmed[j])) : (j += 1) {}
        if (j - i >= 2) {
            needs_rewrite = true;
            break;
        }
        i = j;
    }
    if (!needs_rewrite) return trimmed;
    const out = try arena.alloc(u8, trimmed.len);
    var n: usize = 0;
    i = 0;
    while (i < trimmed.len) {
        if (!isBlank(trimmed[i])) {
            out[n] = trimmed[i];
            n += 1;
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < trimmed.len and isBlank(trimmed[j])) : (j += 1) {}
        out[n] = ' ';
        n += 1;
        i = j;
    }
    return out[0..n];
}

fn appendDescrPart(arena: Allocator, buffer: *std.ArrayList(u8), raw: []const u8) !void {
    const trimmed = mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return;
    const part = try normalizedOrNull(arena, trimmed);
    const line = part orelse return;
    if (buffer.items.len > 0) try buffer.append(arena, '\n');
    try buffer.appendSlice(arena, line);
}

fn isBlank(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn hex(rgb: u24) scene.Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
    };
}

fn withAlpha(color: scene.Color, alpha: f32) scene.Color {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = alpha };
}

const Scale = struct {
    min: f64,
    max: f64,
};

const Bounds = struct {
    min_x: f32,
    max_x: f32,
    min_y: f32,
    max_y: f32,
};

const LegendLayout = struct {
    visible: bool = false,
    x: f32 = 0,
    top: f32 = 0,
};

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    const meas = opts.measurer;
    if (!math.isFinite(th.font_size) or th.font_size <= 0) return error.InvalidModel;
    const font_size = th.font_size;
    const small = @max(@round(font_size * 0.875), 1.0);
    const axis_count = model.axes.len;
    const scale = try resolveScale(model);
    const units = try arena.alloc(scene.Point, axis_count);
    fillUnits(units);

    var bounds: Bounds = if (axis_count > 0)
        .{
            .min_x = -plot_radius,
            .max_x = plot_radius,
            .min_y = -plot_radius,
            .max_y = plot_radius,
        }
    else
        .{ .min_x = 0, .max_x = 0, .min_y = 0, .max_y = 0 };
    const label_pos = try arena.alloc(scene.Point, axis_count);
    const label_anchor = try arena.alloc(scene.TextAnchor, axis_count);
    try layoutAxisLabels(units, model.axes, meas, small, label_pos, label_anchor, &bounds);
    const legend = try layoutLegend(model, meas, small, axis_count, &bounds);
    var title_w: f32 = 0;
    if (model.title) |title| {
        title_w = meas.width(title, font_size, .{ .bold = true });
        if (!math.isFinite(title_w) or title_w < 0) return error.InvalidGeometry;
    }
    const frame = try frameScene(model, bounds, title_w, font_size, th);
    const ring_count: usize = if (axis_count > 0) ringCount(model.options.ticks) else 0;
    const plotted = countPlotted(model, axis_count);
    const items_total = itemCount(
        model,
        axis_count,
        ring_count,
        plotted,
        legend.visible,
        model.title != null,
    );
    const ops_total = opCount(model, axis_count, ring_count, plotted);
    const items = try arena.alloc(scene.Item, items_total);
    const ops = try arena.alloc(scene.PathOp, ops_total);
    const grid_state = emitGrid(
        items,
        ops,
        model,
        units,
        ring_count,
        th,
        frame.ox,
        frame.oy,
    );
    const shape_state = emitCurves(
        items,
        ops,
        grid_state,
        model,
        units,
        scale,
        plotted,
        th,
        frame.ox,
        frame.oy,
    );
    std.debug.assert(shape_state.next_op == ops.len);
    var item_index = emitAxisLabels(
        items,
        shape_state.next_item,
        model.axes,
        label_pos,
        label_anchor,
        small,
        th,
        frame.ox,
        frame.oy,
    );
    item_index = emitLegend(
        items,
        item_index,
        model,
        legend,
        small,
        th,
        frame.ox,
        frame.oy,
    );
    if (model.title) |title| {
        items[item_index] = .{ .text = .{
            .pos = .{ .x = frame.width / 2, .y = frame.pad + frame.title_line_h / 2 },
            .text = title,
            .size = font_size,
            .weight = .bold,
            .color = th.text_color,
        } };
        item_index += 1;
    }
    std.debug.assert(item_index == items.len);
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = frame.width, .h = frame.height },
        .items = items,
        .background = th.background,
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

const Frame = struct {
    width: f32,
    height: f32,
    ox: f32,
    oy: f32,
    pad: f32,
    title_line_h: f32,
};

fn frameScene(
    model: Model,
    bounds: Bounds,
    title_w: f32,
    font_size: f32,
    th: Theme,
) !Frame {
    const content_w = bounds.max_x - bounds.min_x;
    const content_h = bounds.max_y - bounds.min_y;
    const inner_w = @max(content_w, title_w);
    const has_title = model.title != null;
    const title_line_h = font_size * title_line_factor;
    const title_band: f32 = if (has_title) title_line_h + title_gap else 0;
    const pad = @max(th.diagram_padding, 0.0);
    const width = @max(inner_w + 2 * pad, 1.0);
    const height = @max(content_h + title_band + 2 * pad, 1.0);
    const ox = pad + (inner_w - content_w) / 2 - bounds.min_x;
    const oy = pad + title_band - bounds.min_y;
    if (!math.isFinite(width) or !math.isFinite(height)) return error.InvalidGeometry;
    if (!math.isFinite(ox) or !math.isFinite(oy)) return error.InvalidGeometry;
    return .{
        .width = width,
        .height = height,
        .ox = ox,
        .oy = oy,
        .pad = pad,
        .title_line_h = title_line_h,
    };
}

fn resolveScale(model: Model) !Scale {
    const min = model.options.min;
    if (!math.isFinite(min)) return error.InvalidNumber;
    var data_max: f64 = -math.inf(f64);
    for (model.curves) |curve| {
        for (curve.values) |value| {
            if (!math.isFinite(value)) return error.InvalidNumber;
            data_max = @max(data_max, value);
        }
    }
    var max: f64 = undefined;
    if (model.options.max) |explicit| {
        if (!math.isFinite(explicit)) return error.InvalidNumber;
        max = explicit;
    } else if (data_max > min and math.isFinite(data_max)) {
        max = data_max;
    } else {
        max = min;
    }
    if (!(max > min)) max = try fallbackMax(min);
    return .{ .min = min, .max = max };
}

fn fallbackMax(min: f64) !f64 {
    const delta = @max(1.0, @abs(min) * 0.25);
    const candidate = min + delta;
    if (math.isFinite(candidate) and candidate > min) return candidate;
    return error.InvalidNumber;
}

fn radiusFor(value: f64, scale: Scale, radius: f32) f32 {
    const clamped = @min(@max(value, scale.min), scale.max);
    const span = scale.max - scale.min;
    var frac: f64 = undefined;
    if (span > 0 and math.isFinite(span)) {
        frac = (clamped - scale.min) / span;
    } else {
        const half_span = scale.max * 0.5 - scale.min * 0.5;
        if (!(half_span > 0) or !math.isFinite(half_span)) return 0;
        frac = (clamped * 0.5 - scale.min * 0.5) / half_span;
    }
    if (!math.isFinite(frac)) return 0;
    const ratio: f32 = @floatCast(@min(@max(frac, 0.0), 1.0));
    return ratio * radius;
}

fn fillUnits(units: []scene.Point) void {
    const count = units.len;
    if (count == 0) return;
    const total: f64 = @floatFromInt(count);
    for (units, 0..) |*unit, i| {
        const angle = -math.pi / 2.0 + 2.0 * math.pi * @as(f64, @floatFromInt(i)) / total;
        var x: f32 = @floatCast(@cos(angle));
        var y: f32 = @floatCast(@sin(angle));
        if (@abs(x) < axis_quantum) x = 0;
        if (@abs(y) < axis_quantum) y = 0;
        unit.* = .{ .x = x, .y = y };
    }
}

fn layoutAxisLabels(
    units: []const scene.Point,
    axes: []const Axis,
    meas: TextMeasurer,
    small: f32,
    label_pos: []scene.Point,
    label_anchor: []scene.TextAnchor,
    bounds: *Bounds,
) !void {
    const radius = plot_radius + axis_label_gap;
    for (axes, units, 0..) |axis, unit, i| {
        const width = meas.width(axis.label, small, .{});
        if (!math.isFinite(width) or width < 0) return error.InvalidGeometry;
        var x = unit.x * radius;
        const y = unit.y * radius;
        const anchor: scene.TextAnchor = if (unit.x > anchor_side_threshold)
            .start
        else if (unit.x < -anchor_side_threshold)
            .end
        else
            .middle;
        switch (anchor) {
            .start => x += axis_label_nudge,
            .end => x -= axis_label_nudge,
            .middle => {},
        }
        label_pos[i] = .{ .x = x, .y = y };
        label_anchor[i] = anchor;
        var x0: f32 = undefined;
        var x1: f32 = undefined;
        switch (anchor) {
            .start => {
                x0 = x;
                x1 = x + width;
            },
            .end => {
                x0 = x - width;
                x1 = x;
            },
            .middle => {
                x0 = x - width / 2;
                x1 = x + width / 2;
            },
        }
        const half_h = small * label_half_factor;
        bounds.min_x = @min(bounds.min_x, x0);
        bounds.max_x = @max(bounds.max_x, x1);
        bounds.min_y = @min(bounds.min_y, y - half_h);
        bounds.max_y = @max(bounds.max_y, y + half_h);
    }
}

fn layoutLegend(
    model: Model,
    meas: TextMeasurer,
    small: f32,
    axis_count: usize,
    bounds: *Bounds,
) !LegendLayout {
    if (!model.options.show_legend or model.curves.len == 0) return .{};
    var max_w: f32 = 0;
    for (model.curves) |curve| {
        const width = meas.width(curve.label, small, .{});
        if (!math.isFinite(width) or width < 0) return error.InvalidGeometry;
        max_w = @max(max_w, width);
    }
    const legend_w = swatch_size + legend_gap + max_w;
    const legend_h = @as(f32, @floatFromInt(model.curves.len)) * legend_row;
    const x = if (axis_count > 0) bounds.max_x + legend_chart_gap else 0.0;
    const top = -legend_h / 2;
    bounds.max_x = @max(bounds.max_x, x + legend_w);
    bounds.min_y = @min(bounds.min_y, top);
    bounds.max_y = @max(bounds.max_y, top + legend_h);
    return .{ .visible = true, .x = x, .top = top };
}

fn ringCount(ticks: f64) usize {
    if (!math.isFinite(ticks) or ticks <= 0) return 1;
    const capped = @min(ticks, max_ticks);
    const count: usize = @intFromFloat(@ceil(capped));
    return @max(count, 1);
}

fn countPlotted(model: Model, axis_count: usize) usize {
    if (axis_count == 0) return 0;
    var plotted: usize = 0;
    for (model.curves) |curve| {
        if (curve.values.len == axis_count) plotted += 1;
    }
    return plotted;
}

fn itemCount(
    model: Model,
    axis_count: usize,
    ring_count: usize,
    plotted: usize,
    legend_visible: bool,
    has_title: bool,
) usize {
    var total: usize = 0;
    if (axis_count > 0) total += ring_count + 1 + axis_count;
    total += plotted + plotted * axis_count;
    if (legend_visible) total += 2 * model.curves.len;
    if (has_title) total += 1;
    return total;
}

fn opCount(model: Model, axis_count: usize, ring_count: usize, plotted: usize) usize {
    var total: usize = 2 * axis_count;
    if (model.options.graticule == .polygon) total += ring_count * (axis_count + 1);
    total += plotted * (axis_count + 1);
    return total;
}

const Emitted = struct {
    next_item: usize,
    next_op: usize,
};

fn emitGrid(
    items: []scene.Item,
    ops: []scene.PathOp,
    model: Model,
    units: []const scene.Point,
    ring_count: usize,
    th: Theme,
    ox: f32,
    oy: f32,
) Emitted {
    var item_index: usize = 0;
    var op_index: usize = 0;
    const grid_paint: scene.Paint = .{
        .stroke = withAlpha(th.line_color, grid_alpha),
        .stroke_width = 1.0,
    };
    if (units.len > 0) {
        var ring: usize = 0;
        while (ring < ring_count) : (ring += 1) {
            const step: f32 = @floatFromInt(ring + 1);
            const denom: f32 = @floatFromInt(ring_count);
            const r = plot_radius * step / denom;
            if (model.options.graticule == .circle) {
                items[item_index] = .{ .ellipse = .{
                    .rect = .{ .x = -r + ox, .y = -r + oy, .w = 2 * r, .h = 2 * r },
                    .paint = grid_paint,
                } };
                item_index += 1;
            } else {
                const op_len = units.len + 1;
                const ring_ops = ops[op_index..][0..op_len];
                writeRingPolygon(ring_ops, units, r, ox, oy);
                items[item_index] = .{ .path = .{ .ops = ring_ops, .paint = grid_paint } };
                item_index += 1;
                op_index += op_len;
            }
        }
        const spoke_ops = ops[op_index..][0 .. 2 * units.len];
        writeSpokes(spoke_ops, units, plot_radius, ox, oy);
        items[item_index] = .{ .path = .{
            .ops = spoke_ops,
            .paint = .{
                .stroke = withAlpha(th.line_color, spoke_alpha),
                .stroke_width = 1.0,
            },
        } };
        item_index += 1;
        op_index += spoke_ops.len;
    }
    return .{ .next_item = item_index, .next_op = op_index };
}

fn emitCurves(
    items: []scene.Item,
    ops: []scene.PathOp,
    start: Emitted,
    model: Model,
    units: []const scene.Point,
    scale: Scale,
    plotted: usize,
    th: Theme,
    ox: f32,
    oy: f32,
) Emitted {
    var item_index = start.next_item;
    var op_index = start.next_op;
    const axis_count = units.len;
    var emitted: usize = 0;
    for (model.curves, 0..) |curve, ci| {
        if (axis_count == 0 or curve.values.len != axis_count) continue;
        const color = palette[ci % palette.len];
        const op_len = axis_count + 1;
        const curve_ops = ops[op_index..][0..op_len];
        writeCurvePolygon(curve_ops, units, curve.values, scale, plot_radius, ox, oy);
        items[item_index] = .{ .path = .{
            .ops = curve_ops,
            .paint = .{
                .fill = withAlpha(color, curve_fill_alpha),
                .stroke = color,
                .stroke_width = curve_stroke_width,
                .line_join = .round,
            },
        } };
        item_index += 1;
        op_index += op_len;
        emitted += 1;
    }
    std.debug.assert(emitted == plotted);
    for (model.curves, 0..) |curve, ci| {
        if (axis_count == 0 or curve.values.len != axis_count) continue;
        const color = palette[ci % palette.len];
        for (units, curve.values) |unit, value| {
            const r = radiusFor(value, scale, plot_radius);
            const cxp = unit.x * r + ox;
            const cyp = unit.y * r + oy;
            items[item_index] = .{ .ellipse = .{
                .rect = .{
                    .x = cxp - marker_radius,
                    .y = cyp - marker_radius,
                    .w = 2 * marker_radius,
                    .h = 2 * marker_radius,
                },
                .paint = .{
                    .fill = color,
                    .stroke = th.background,
                    .stroke_width = 1.0,
                },
            } };
            item_index += 1;
        }
    }
    return .{ .next_item = item_index, .next_op = op_index };
}

fn writeSpokes(
    ops: []scene.PathOp,
    units: []const scene.Point,
    radius: f32,
    ox: f32,
    oy: f32,
) void {
    var n: usize = 0;
    for (units) |unit| {
        ops[n] = .{ .move_to = .{ .x = ox, .y = oy } };
        n += 1;
        ops[n] = .{ .line_to = .{ .x = unit.x * radius + ox, .y = unit.y * radius + oy } };
        n += 1;
    }
    std.debug.assert(n == ops.len);
}

fn writeRingPolygon(
    ops: []scene.PathOp,
    units: []const scene.Point,
    radius: f32,
    ox: f32,
    oy: f32,
) void {
    std.debug.assert(units.len > 0);
    var n: usize = 0;
    for (units, 0..) |unit, i| {
        const point: scene.Point = .{
            .x = unit.x * radius + ox,
            .y = unit.y * radius + oy,
        };
        ops[n] = if (i == 0) .{ .move_to = point } else .{ .line_to = point };
        n += 1;
    }
    ops[n] = .close;
    n += 1;
    std.debug.assert(n == ops.len);
}

fn writeCurvePolygon(
    ops: []scene.PathOp,
    units: []const scene.Point,
    values: []const f64,
    scale: Scale,
    radius: f32,
    ox: f32,
    oy: f32,
) void {
    std.debug.assert(units.len == values.len);
    var n: usize = 0;
    for (units, values, 0..) |unit, value, i| {
        const r = radiusFor(value, scale, radius);
        const point: scene.Point = .{ .x = unit.x * r + ox, .y = unit.y * r + oy };
        ops[n] = if (i == 0) .{ .move_to = point } else .{ .line_to = point };
        n += 1;
    }
    ops[n] = .close;
    n += 1;
    std.debug.assert(n == ops.len);
}

fn emitAxisLabels(
    items: []scene.Item,
    start: usize,
    axes: []const Axis,
    label_pos: []const scene.Point,
    label_anchor: []const scene.TextAnchor,
    small: f32,
    th: Theme,
    ox: f32,
    oy: f32,
) usize {
    var item_index = start;
    for (axes, label_pos, label_anchor) |axis, pos, anchor| {
        items[item_index] = .{ .text = .{
            .pos = .{ .x = pos.x + ox, .y = pos.y + oy },
            .text = axis.label,
            .size = small,
            .anchor = anchor,
            .color = th.text_color,
        } };
        item_index += 1;
    }
    return item_index;
}

fn emitLegend(
    items: []scene.Item,
    start: usize,
    model: Model,
    legend: LegendLayout,
    small: f32,
    th: Theme,
    ox: f32,
    oy: f32,
) usize {
    if (!legend.visible) return start;
    var item_index = start;
    for (model.curves, 0..) |curve, ci| {
        const color = palette[ci % palette.len];
        const row_y = legend.top + (@as(f32, @floatFromInt(ci)) + 0.5) * legend_row + oy;
        items[item_index] = .{ .rect = .{
            .rect = .{
                .x = legend.x + ox,
                .y = row_y - swatch_size / 2,
                .w = swatch_size,
                .h = swatch_size,
            },
            .radius = 2,
            .paint = .{
                .fill = withAlpha(color, swatch_fill_alpha),
                .stroke = color,
                .stroke_width = 1.0,
            },
        } };
        item_index += 1;
        items[item_index] = .{ .text = .{
            .pos = .{ .x = legend.x + swatch_size + legend_gap + ox, .y = row_y },
            .text = curve.label,
            .size = small,
            .anchor = .start,
            .color = th.text_color,
        } };
        item_index += 1;
    }
    return item_index;
}

const docs_basic =
    "radar-beta\n" ++
    "  axis A, B, C, D\n" ++
    "  curve one[\"First\"]{1,2,3,4}\n" ++
    "  curve two{4,3,2,1}\n";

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

fn stripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---\n")) return source;
    const rest = source[4..];
    const close = mem.find(u8, rest, "\n---\n") orelse return source;
    return rest[close + "\n---\n".len ..];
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

fn expectTextInsideBoxes(sc: *const scene.Scene) !void {
    const meas: TextMeasurer = .{};
    const box = sc.view_box;
    for (sc.items) |item| {
        switch (item) {
            .text => |t| {
                const bold = t.weight == .bold;
                const width = meas.width(t.text, t.size, .{ .bold = bold });
                const half_h = t.size / 2;
                const x0: f32 = switch (t.anchor) {
                    .start => t.pos.x,
                    .middle => t.pos.x - width / 2,
                    .end => t.pos.x - width,
                };
                const x1: f32 = switch (t.anchor) {
                    .start => t.pos.x + width,
                    .middle => t.pos.x + width / 2,
                    .end => t.pos.x,
                };
                try std.testing.expect(x0 >= box.x);
                try std.testing.expect(x1 <= box.x + box.w);
                try std.testing.expect(t.pos.y - half_h >= box.y);
                try std.testing.expect(t.pos.y + half_h <= box.y + box.h);
            },
            else => {},
        }
    }
}

fn countItems(sc: *const scene.Scene, tag: std.meta.Tag(scene.Item)) usize {
    var count: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .rect => if (tag == .rect) {
                count += 1;
            },
            .ellipse => if (tag == .ellipse) {
                count += 1;
            },
            .path => if (tag == .path) {
                count += 1;
            },
            .text => if (tag == .text) {
                count += 1;
            },
        }
    }
    return count;
}

test "radar: parse simple definition" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "radar-beta\n" ++
        "    axis A,B,C\n" ++
        "    curve mycurve{1,2,3}\n";
    const model = try parse(arena, source);
    try std.testing.expectEqual(@as(usize, 3), model.axes.len);
    try std.testing.expectEqualStrings("A", model.axes[0].name);
    try std.testing.expectEqualStrings("A", model.axes[0].label);
    try std.testing.expectEqualStrings("C", model.axes[2].name);
    try std.testing.expectEqual(@as(usize, 1), model.curves.len);
    try std.testing.expectEqualStrings("mycurve", model.curves[0].name);
    try std.testing.expectEqualStrings("mycurve", model.curves[0].label);
    try std.testing.expectEqual(@as(usize, 3), model.curves[0].values.len);
    try std.testing.expectEqual(@as(f64, 2), model.curves[0].values[1]);
    try std.testing.expect(model.options.show_legend);
    try std.testing.expectEqual(@as(f64, 5), model.options.ticks);
    try std.testing.expectEqual(@as(?f64, null), model.options.max);
    try std.testing.expectEqual(@as(f64, 0), model.options.min);
    try std.testing.expectEqual(Graticule.circle, model.options.graticule);
}

test "radar: parse title, accessibility, and labels" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "radar-beta\n" ++
        "    title Radar diagram\n" ++
        "    accTitle: Radar accTitle\n" ++
        "    accDescr: Radar accDescription\n" ++
        "    axis A[\"Axis A\"], B[\"Axis B\"] ,C[\"Axis C\"]\n" ++
        "    curve mycurve[\"My Curve\"]{1,2,3}\n" ++
        "    curve mycurve2[\"My Curve 2\"]{ C: 1, A: 2, B: 3 }\n";
    const model = try parse(arena, source);
    try std.testing.expectEqualStrings("Radar diagram", model.title.?);
    try std.testing.expectEqualStrings("Radar accTitle", model.acc_title.?);
    try std.testing.expectEqualStrings("Radar accDescription", model.acc_descr.?);
    try std.testing.expectEqualStrings("Axis A", model.axes[0].label);
    try std.testing.expectEqualStrings("Axis B", model.axes[1].label);
    try std.testing.expectEqualStrings("Axis C", model.axes[2].label);
    try std.testing.expectEqualStrings("My Curve", model.curves[0].label);
    try std.testing.expectEqualStrings("My Curve 2", model.curves[1].label);
    try std.testing.expectEqual(@as(f64, 1), model.curves[0].values[0]);
    try std.testing.expectEqual(@as(f64, 2), model.curves[1].values[0]);
    try std.testing.expectEqual(@as(f64, 3), model.curves[1].values[1]);
    try std.testing.expectEqual(@as(f64, 1), model.curves[1].values[2]);
}

test "radar: options, repeated values, and tick cap" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "radar-beta\n" ++
        "    ticks 10\n" ++
        "    showLegend false\n" ++
        "    graticule polygon\n" ++
        "    min 1\n" ++
        "    max 10\n";
    const model = try parse(arena, source);
    try std.testing.expectEqual(@as(f64, 10), model.options.ticks);
    try std.testing.expect(!model.options.show_legend);
    try std.testing.expectEqual(Graticule.polygon, model.options.graticule);
    try std.testing.expectEqual(@as(f64, 1), model.options.min);
    try std.testing.expectEqual(@as(?f64, 10), model.options.max);
    const cases = [_]struct { ticks: u32, expected: f64 }{
        .{ .ticks = 12, .expected = 12 },
        .{ .ticks = 32, .expected = 32 },
        .{ .ticks = 33, .expected = 32 },
    };
    for (cases) |case| {
        const text = try arena.print("radar-beta\n ticks {d}\n", .{case.ticks});
        const parsed = try parse(arena, text);
        try std.testing.expectEqual(case.expected, parsed.options.ticks);
    }
    const repeated = try parse(arena, "radar-beta\n ticks 3\n ticks 100\n max 5\n max 7\n min 2\n");
    try std.testing.expectEqual(@as(f64, 32), repeated.options.ticks);
    try std.testing.expectEqual(@as(?f64, 7), repeated.options.max);
    try std.testing.expectEqual(@as(f64, 2), repeated.options.min);
}

test "radar: named entries, multiple lines, and unknown entries" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "radar-beta\n" ++
        "  axis m[\"Math\"], s[\"Science\"], e[\"English\"]\n" ++
        "  axis h[\"History\"], g[\"Geography\"], a[\"Art\"]\n" ++
        "  curve a[\"Alice\"]{85, 90, 80, 70, 75, 90}\n" ++
        "  curve b[\"Bob\"]{ e: 3, a: 1, unknown: 9, m: 4, s: 5, h: 6, g: 7, e: 8 }\n";
    const model = try parse(arena, source);
    try std.testing.expectEqual(@as(usize, 6), model.axes.len);
    try std.testing.expectEqualStrings("Geography", model.axes[4].label);
    try std.testing.expectEqual(@as(usize, 2), model.curves.len);
    try std.testing.expectEqual(@as(usize, 6), model.curves[0].values.len);
    const want = [_]f64{ 4, 5, 3, 6, 7, 1 };
    for (want, model.curves[1].values) |expected, actual| {
        try std.testing.expectEqual(expected, actual);
    }
    const names = try parse(
        arena,
        "radar-beta\n axis circles, polygonal, trueNorth, falsey, titles\n" ++
            " curve titles{1, 2, 3, 4, 5}, circles{ circles: 1, polygonal 2, " ++
            "trueNorth: 3, falsey 4, titles: 5 }\n  graticule polygon\n",
    );
    try std.testing.expectEqual(@as(usize, 5), names.axes.len);
    try std.testing.expectEqual(@as(usize, 2), names.curves.len);
    try std.testing.expectEqual(Graticule.polygon, names.options.graticule);
    try std.testing.expectEqual(@as(f64, 3), names.curves[1].values[2]);
}

test "radar: comments, directives, header colon, and accDescr block" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "%% a leading comment\n" ++
        "%%{init: {'radar': {'marginTop': 80, 'axisLabelFactor': 1.25}}}%%\n" ++
        "radar-beta:\n" ++
        "  %% axis follows\n" ++
        "  axis A, B, C\n" ++
        "  curve mycurve{1,2,3}\n" ++
        "  accDescr {\n" ++
        "    first line\n" ++
        "    second   line\n" ++
        "  }\n";
    const model = try parse(arena, source);
    try std.testing.expectEqual(@as(usize, 3), model.axes.len);
    try std.testing.expectEqual(@as(usize, 1), model.curves.len);
    try std.testing.expectEqualStrings("first line\nsecond line", model.acc_descr.?);
    const inline_title = try parse(arena, "radar-beta title Inline\n");
    try std.testing.expectEqualStrings("Inline", inline_title.title.?);
}

fn expectInvalid(arena: Allocator, source: []const u8) !void {
    try std.testing.expectError(error.InvalidSyntax, parse(arena, source));
}

test "radar: parse errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectInvalid(arena, "");
    try expectInvalid(arena, "flowchart LR\n");
    try expectInvalid(arena, "radar-beta\nbogus\n");
    try expectInvalid(arena, "radar-beta\n axis A[\n");
    try expectInvalid(arena, "radar-beta\n axis A, \n");
    try expectInvalid(arena, "radar-beta\n axis A, B\n curve c{1,2\n");
    try expectInvalid(arena, "radar-beta\n axis A, B\n curve c{}\n");
    try expectInvalid(arena, "radar-beta\n axis A, B\n curve c{1,}\n");
    try expectInvalid(arena, "radar-beta\n axis A, B\n curve c{1,2},\n");
    try expectInvalid(arena, "radar-beta\n axis A, B\n curve c{a: 1, 2}\n");
    try expectInvalid(arena, "radar-beta\n axis A, B\n curve c{1, b: 2}\n");
    try std.testing.expectError(
        error.MissingAxis,
        parse(arena, "radar-beta\n axis A, B\n curve c{a: 1}\n"),
    );
    try std.testing.expectError(
        error.MissingAxis,
        parse(arena, "radar-beta\n curve c{a: 1}\n"),
    );
    try expectInvalid(arena, "radar-beta\n showLegend maybe\n");
    try expectInvalid(arena, "radar-beta\n graticule hex\n");
    try expectInvalid(arena, "radar-beta\n max abc\n");
    try expectInvalid(arena, "radar-beta\n max \n");
    try expectInvalid(arena, "radar-beta\n max 1.2.3\n");
    var huge: std.ArrayList(u8) = .empty;
    try huge.appendSlice(arena, "radar-beta\n max ");
    for (0..400) |_| try huge.append(arena, '9');
    try huge.append(arena, '\n');
    try std.testing.expectError(error.InvalidNumber, parse(arena, huge.items));
    try expectInvalid(arena, "radar-beta\n axis a[\"open], b\n");
    try expectInvalid(arena, "radar-beta\n accDescr {\n open\n");
}

test "radar: renders docs examples deterministically and finite" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs_json = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "corpus/mermaid-12.1.0/docs/radar-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const items = parsed.array.items;
    try std.testing.expectEqual(@as(usize, 3), items.len);
    const needles = [_][5][]const u8{
        .{
            ">Math</text>",
            ">Science</text>",
            ">English</text>",
            ">Alice</text>",
            ">Bob</text>",
        },
        .{
            ">Restaurant Comparison</text>",
            ">Food Quality</text>",
            ">Ambiance</text>",
            ">Restaurant A</text>",
            ">Restaurant D</text>",
        },
        .{ ">A</text>", ">B</text>", ">C</text>", ">D</text>", ">E</text>" },
    };
    for (items, needles, 0..) |item, wanted, index| {
        const source = stripFrontmatter(item.string);
        const sc = try renderScene(arena, source, .{});
        try expectValidScene(&sc);
        try expectTextInsideBoxes(&sc);
        var first: [65536]u8 = undefined;
        var second: [65536]u8 = undefined;
        const a = try renderToString(arena, source, .{}, &first);
        const b = try renderToString(arena, source, .{}, &second);
        try std.testing.expectEqualStrings(a, b);
        try std.testing.expectStringStartsWith(a, "<svg ");
        try std.testing.expectStringEndsWith(a, "</svg>");
        try std.testing.expect(mem.find(u8, a, "NaN") == null);
        try std.testing.expect(mem.find(u8, a, "Infinity") == null);
        try std.testing.expect(mem.find(u8, a, "fill-opacity=\"0.2\"") != null);
        for (wanted) |needle| {
            if (mem.find(u8, a, needle) == null) {
                std.debug.print("docs example {d} missing {s}\n", .{ index + 1, needle });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "radar: docs example 3 also renders curve names" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs_json = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "corpus/mermaid-12.1.0/docs/radar-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const source = stripFrontmatter(parsed.array.items[2].string);
    const model = try parse(arena, source);
    try std.testing.expectEqual(@as(usize, 5), model.axes.len);
    try std.testing.expectEqual(@as(usize, 3), model.curves.len);
    const sc = try renderScene(arena, source, .{});
    // Three curve polygons, one spoke path, five circle rings, 15 markers,
    // six legend swatches, eight labels (5 axes + 3 curves).
    try std.testing.expectEqual(@as(usize, 4), countItems(&sc, .path));
    try std.testing.expectEqual(@as(usize, 5 + 15), countItems(&sc, .ellipse));
    try std.testing.expectEqual(@as(usize, 8), countItems(&sc, .text));
    try std.testing.expectEqual(@as(usize, 3), countItems(&sc, .rect));
    var buffer: [65536]u8 = undefined;
    const svg = try renderToString(arena, source, .{}, &buffer);
    try std.testing.expect(mem.find(u8, svg, ">c1</text>") != null);
    try std.testing.expect(mem.find(u8, svg, ">c2</text>") != null);
    try std.testing.expect(mem.find(u8, svg, ">c3</text>") != null);
}

test "radar: scaling honours min, max, and clipping" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prefix = "radar-beta\n axis A, B, C\n curve c{50, 0, 0}\n";
    const cases = [_]struct { suffix: []const u8, expected: f32 }{
        .{ .suffix = "", .expected = 120 },
        .{ .suffix = " max 100\n", .expected = 60 },
        .{ .suffix = " max 100\n min 20\n", .expected = 45 },
        .{ .suffix = " max 25\n", .expected = 120 },
        .{ .suffix = " min 60\n max 100\n", .expected = 0 },
    };
    for (cases) |case| {
        const source = try arena.print("{s}{s}", .{ prefix, case.suffix });
        const sc = try renderScene(arena, source, .{});
        var center: scene.Point = undefined;
        var found_spokes = false;
        var marker_centers: [3]scene.Point = undefined;
        var marker_count: usize = 0;
        for (sc.items) |item| {
            switch (item) {
                .path => |p| {
                    if (!found_spokes and p.ops.len == 6 and p.ops[0] == .move_to) {
                        center = p.ops[0].move_to;
                        found_spokes = true;
                    }
                },
                .ellipse => |e| {
                    if (e.rect.w == 6 and marker_count < marker_centers.len) {
                        marker_centers[marker_count] = e.rect.center();
                        marker_count += 1;
                    }
                },
                else => {},
            }
        }
        try std.testing.expect(found_spokes);
        try std.testing.expectEqual(@as(usize, 3), marker_count);
        // Axis 0 points straight up; marker 0 sits at center.x, center.y - expected.
        try std.testing.expectApproxEqAbs(center.x, marker_centers[0].x, 0.01);
        try std.testing.expectApproxEqAbs(center.y - case.expected, marker_centers[0].y, 0.01);
        // Zero values sit at the center.
        try std.testing.expectApproxEqAbs(center.x, marker_centers[1].x, 0.01);
        try std.testing.expectApproxEqAbs(center.y, marker_centers[1].y, 0.01);
    }
}

test "radar: graticule, ticks, and legend options" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const basic = try renderScene(arena, docs_basic, .{});
    try expectValidScene(&basic);
    try std.testing.expectEqual(@as(usize, 3), countItems(&basic, .path));
    // Five grid rings and 8 markers; the two legend swatches are rects.
    try std.testing.expectEqual(@as(usize, 13), countItems(&basic, .ellipse));
    try std.testing.expectEqual(@as(usize, 2), countItems(&basic, .rect));
    try std.testing.expectEqual(@as(usize, 6), countItems(&basic, .text));

    const poly_source =
        "radar-beta\n" ++
        "  axis A, B, C, D\n" ++
        "  curve one{1,2,3,4}\n" ++
        "  curve two{4,3,2,1}\n" ++
        "  graticule polygon\n" ++
        "  ticks 3\n";
    const poly = try renderScene(arena, poly_source, .{});
    try expectValidScene(&poly);
    // 3 polygon rings + 1 spoke path + 2 curve polygons.
    try std.testing.expectEqual(@as(usize, 6), countItems(&poly, .path));
    // 8 markers, no circle rings; two legend swatch rects.
    try std.testing.expectEqual(@as(usize, 8), countItems(&poly, .ellipse));
    try std.testing.expectEqual(@as(usize, 2), countItems(&poly, .rect));

    const hidden_source =
        "radar-beta\n" ++
        "  axis A, B, C, D\n" ++
        "  curve one{1,2,3,4}\n" ++
        "  curve two{4,3,2,1}\n" ++
        "  showLegend false\n";
    const hidden = try renderScene(arena, hidden_source, .{});
    try expectValidScene(&hidden);
    try std.testing.expectEqual(@as(usize, 0), countItems(&hidden, .rect));
    try std.testing.expectEqual(@as(usize, 5 + 8), countItems(&hidden, .ellipse));
    try std.testing.expectEqual(@as(usize, 4), countItems(&hidden, .text));
    var hidden_buffer: [65536]u8 = undefined;
    const hidden_svg = try renderToString(arena, hidden_source, .{}, &hidden_buffer);
    try std.testing.expect(mem.find(u8, hidden_svg, ">one</text>") == null);

    const tick_base = "radar-beta\n axis A, B\n curve c{1,2}\n";
    const zero_ticks = try renderScene(
        arena,
        try arena.print("{s} ticks 0\n", .{tick_base}),
        .{},
    );
    try expectValidScene(&zero_ticks);
    // One outer ring and 2 markers; one legend swatch rect.
    try std.testing.expectEqual(@as(usize, 3), countItems(&zero_ticks, .ellipse));
    const many_ticks = try renderScene(
        arena,
        try arena.print("{s} ticks 100\n", .{tick_base}),
        .{},
    );
    try expectValidScene(&many_ticks);
    try std.testing.expectEqual(@as(usize, 32 + 2), countItems(&many_ticks, .ellipse));
}

test "radar: escaping and edge cases" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hostile =
        "radar-beta\n" ++
        "  axis a[\"\\\"q\\\" & co\"], b\n" ++
        "  curve c[\"<img src=x>\"]{1,2}\n";
    var hostile_buffer: [65536]u8 = undefined;
    const hostile_svg = try renderToString(arena, hostile, .{}, &hostile_buffer);
    try std.testing.expect(mem.find(u8, hostile_svg, "&quot;q&quot; &amp; co") != null);
    try std.testing.expect(mem.find(u8, hostile_svg, "&lt;img src=x&gt;") != null);
    try std.testing.expect(mem.find(u8, hostile_svg, "<img") == null);

    const sources = [_][]const u8{
        "radar-beta",
        "radar-beta\n axis A, B, C\n",
        "radar-beta\n axis A\n curve c{5}\n",
        "radar-beta\n curve c{1,2,3}\n",
        "radar-beta\n axis A, B\n curve c{1,1}\n min 1\n max 1\n",
        "radar-beta\n axis A, B\n curve c{1,2}\n min 9\n max 2\n",
        "radar-beta\n axis A, B\n curve c{0,0}\n",
        "radar-beta\n axis A, B\n curve c{1,2}\n ticks 0.3\n graticule polygon\n",
        "radar-beta\n axis A, B\n curve c{1,2}\n showLegend false\n",
        "radar-beta\n accTitle: Accessible\n accDescr: Description\n axis A, B\n curve c{1,2}\n",
        "radar-beta\n axis A, B\n curve c{1,2}\n curve d{1}\n",
    };
    for (sources) |source| {
        const sc = try renderScene(arena, source, .{});
        try expectValidScene(&sc);
        try expectTextInsideBoxes(&sc);
        var first: [65536]u8 = undefined;
        var second: [65536]u8 = undefined;
        const a = try renderToString(arena, source, .{}, &first);
        const b = try renderToString(arena, source, .{}, &second);
        try std.testing.expectEqualStrings(a, b);
        try std.testing.expect(mem.find(u8, a, "NaN") == null);
        try std.testing.expect(mem.find(u8, a, "Infinity") == null);
    }
    var huge: std.ArrayList(u8) = .empty;
    try huge.appendSlice(arena, "radar-beta\n axis A, B\n curve c{1");
    for (0..300) |_| try huge.append(arena, '0');
    try huge.appendSlice(arena, ", 2}\n");
    const huge_source = huge.items;
    const huge_scene = try renderScene(arena, huge_source, .{});
    try expectValidScene(&huge_scene);
    const accessible = try renderScene(
        arena,
        "radar-beta\n accTitle: Accessible\n accDescr: Description\n axis A, B\n curve c{1,2}\n",
        .{},
    );
    try std.testing.expectEqualStrings("Accessible", accessible.title.?);
    try std.testing.expectEqualStrings("Description", accessible.desc.?);
}

test "radar: generated 8 axes, 6 curves, 50 points" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "radar-beta\n  title Generated radar\n  axis");
    var axis_i: usize = 0;
    while (axis_i < 8) : (axis_i += 1) {
        const comma: []const u8 = if (axis_i == 0) " " else ", ";
        try source.print(arena, "{s}a{d}[\"Axis {d}\"]", .{ comma, axis_i, axis_i });
    }
    try source.append(arena, '\n');
    var curve_i: usize = 0;
    while (curve_i < 5) : (curve_i += 1) {
        try source.print(arena, "  curve c{d}[\"Curve {d}\"]{{", .{ curve_i, curve_i });
        var point: usize = 0;
        while (point < 8) : (point += 1) {
            const comma: []const u8 = if (point == 0) "" else ", ";
            const value = (curve_i * 11 + point * 7) % 100;
            try source.print(arena, "{s}{d}", .{ comma, value });
        }
        try source.appendSlice(arena, "}\n");
    }
    // The sixth curve uses named entries including two unknown axis names, so
    // the input carries 50 parsed points and 48 plotted markers.
    try source.appendSlice(arena, "  curve c5[\"Curve 5\"]{");
    var named: usize = 0;
    while (named < 10) : (named += 1) {
        const comma: []const u8 = if (named == 0) "" else ", ";
        if (named < 8) {
            try source.print(arena, "{s}a{d}: {d}", .{ comma, named, (named * 13) % 100 });
        } else {
            try source.print(arena, "{s}extra{d}: {d}", .{ comma, named, named });
        }
    }
    try source.appendSlice(arena, "}\n");
    const model = try parse(arena, source.items);
    try std.testing.expectEqual(@as(usize, 8), model.axes.len);
    try std.testing.expectEqual(@as(usize, 6), model.curves.len);
    try std.testing.expectEqual(@as(usize, 8), model.curves[5].values.len);
    const sc = try renderScene(arena, source.items, .{});
    try expectValidScene(&sc);
    try expectTextInsideBoxes(&sc);
    // 6 curve polygons + 1 spoke path; 5 rings + 48 markers; 6 swatch rects.
    try std.testing.expectEqual(@as(usize, 7), countItems(&sc, .path));
    try std.testing.expectEqual(@as(usize, 5 + 48), countItems(&sc, .ellipse));
    try std.testing.expectEqual(@as(usize, 6), countItems(&sc, .rect));
    try std.testing.expectEqual(@as(usize, 8 + 6 + 1), countItems(&sc, .text));
    var first: [131072]u8 = undefined;
    var second: [131072]u8 = undefined;
    const a = try renderToString(arena, source.items, .{}, &first);
    const b = try renderToString(arena, source.items, .{}, &second);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(mem.find(u8, a, ">Axis 7</text>") != null);
    try std.testing.expect(mem.find(u8, a, ">Curve 5</text>") != null);
    try std.testing.expect(mem.find(u8, a, ">Generated radar</text>") != null);
    try std.testing.expect(mem.find(u8, a, "NaN") == null);
}

pub fn renderScene(
    arena: Allocator,
    text: []const u8,
    opts: Options,
) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}
