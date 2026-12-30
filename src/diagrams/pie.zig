//! Pie chart: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0`: `pie [showData]`, an optional `title` on
//! the header line or on its own line, `accTitle:` and `accDescr:` (single
//! line or `{ ... }` block), and sections `"label" : value` or `label : value`
//! with non-negative finite numbers. `%%` comments and blank lines are
//! ignored. Frontmatter config is stripped by `preprocess.zig`; pie options
//! such as `donutHole` are not read here, so the chart is always a full pie.
//!
//! The model is arena-owned: `parse` allocates unescaped labels and formatted
//! strings in `arena`, and every other slice borrows `text`. Keep `text` and
//! `arena` alive while the model or a scene built from it is used. `layout`
//! allocates the scene's item and path arrays in `arena` as well.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");
const TextStyle = @import("../text.zig").Style;

/// Mermaid's default theme pie palette (`pie1`..`pie12` in `theme-default.js`):
/// primary #ECECFF, secondary #FFFFDE, and the hue/lightness adjustments of
/// `theme-base.js` applied to `tertiaryColor` (#F9FFEC).
const palette = [_]scene.Color{
    hex(0xECECFF),
    hex(0xFFFFDE),
    hex(0xB9FF20),
    hex(0xB9B9FF),
    hex(0xFFFF45),
    hex(0xD9FF86),
    hex(0xFF86FF),
    hex(0x20FFFF),
    hex(0xFF2020),
    hex(0xFF20FF),
    hex(0x20FF90),
    hex(0xFF5353),
};

const radius: f32 = 120;
const swatch: f32 = 12;
const swatch_gap: f32 = 8;
const row_height: f32 = 26;
const legend_gap: f32 = 32;
const label_size: f32 = 14;
const title_size_delta: f32 = 2;
const inside_label_radius: f32 = 0.62;
const full_circle_epsilon: f64 = 1e-9;
const dark_ink: scene.Color = .{ .r = 0x33, .g = 0x33, .b = 0x33, .a = 1.0 };
/// Arial tables under-measure the wider fallback fonts viewers pick for the
/// theme font stack; DejaVu Sans runs up to 16% wider. Scale measured widths
/// when sizing the canvas so rendered labels keep their padding instead of
/// clipping at the right edge.
const fallback_width_scale: f32 = 1.2;

pub const Slice = struct {
    label: []const u8,
    value: f64,
};

pub const Model = struct {
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    show_data: bool,
    slices: []const Slice,

    pub const empty: Model = .{
        .title = null,
        .acc_title = null,
        .acc_descr = null,
        .show_data = false,
        .slices = &.{},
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

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var model: Model = .empty;
    var slices: std.ArrayList(Slice) = .empty;
    var lines: LineIterator = .{ .rest = text };
    var header_seen = false;

    while (lines.next()) |raw_line| {
        const trimmed = mem.trim(u8, stripComment(raw_line), " \t");
        if (trimmed.len == 0) continue;
        if (!header_seen) {
            try parseHeader(arena, trimmed, &model);
            header_seen = true;
            continue;
        }
        if (keywordRest(trimmed, "title")) |rest| {
            model.title = try emptyToNull(arena, rest);
            continue;
        }
        if (mem.startsWith(u8, trimmed, "accTitle")) {
            const after = mem.trim(u8, trimmed["accTitle".len..], " \t");
            if (after.len > 0 and after[0] == ':') {
                model.acc_title = try normalizeSingle(arena, after[1..]);
                continue;
            }
        }
        if (mem.startsWith(u8, trimmed, "accDescr")) {
            const after = mem.trim(u8, trimmed["accDescr".len..], " \t");
            if (after.len > 0 and after[0] == ':') {
                model.acc_descr = try normalizeSingle(arena, after[1..]);
                continue;
            }
            if (after.len > 0 and after[0] == '{') {
                model.acc_descr = try parseAccDescrBlock(arena, after[1..], &lines);
                continue;
            }
        }
        const slice = try parseSection(arena, trimmed);
        try slices.append(arena, slice);
    }

    if (!header_seen) return error.InvalidSyntax;
    if (slices.items.len == 0) return error.NoSlices;
    var total: f64 = 0;
    for (slices.items) |slice| total += slice.value;
    if (!math.isFinite(total)) return error.InvalidNumber;
    if (total <= 0) return error.ZeroTotal;
    model.slices = try slices.toOwnedSlice(arena);
    return model;
}

fn parseHeader(arena: Allocator, line: []const u8, model: *Model) !void {
    var rest = keywordRest(line, "pie") orelse return error.InvalidSyntax;
    while (true) {
        rest = mem.trim(u8, rest, " \t");
        if (rest.len == 0) return;
        if (keywordRest(rest, "showData")) |after| {
            model.show_data = true;
            rest = after;
            continue;
        }
        if (keywordRest(rest, "title")) |after| {
            model.title = try emptyToNull(arena, after);
            return;
        }
        return error.InvalidSyntax;
    }
}

fn parseSection(arena: Allocator, line: []const u8) !Slice {
    var rest: []const u8 = undefined;
    var raw_label: []const u8 = undefined;
    if (line[0] == '"' or line[0] == '\'') {
        const quote = line[0];
        var i: usize = 1;
        while (i < line.len) {
            const byte = line[i];
            if (byte == '\\') {
                i += 2;
                continue;
            }
            if (byte == quote) break;
            i += 1;
        }
        if (i >= line.len) return error.InvalidSyntax;
        raw_label = line[1..i];
        rest = mem.trim(u8, line[i + 1 ..], " \t");
        if (rest.len == 0 or rest[0] != ':') return error.InvalidSyntax;
    } else {
        const colon = mem.findScalar(u8, line, ':') orelse return error.InvalidSyntax;
        raw_label = mem.trim(u8, line[0..colon], " \t");
        if (raw_label.len == 0) return error.InvalidSyntax;
        rest = line[colon..];
    }
    const label = try unescape(arena, raw_label);
    const value = try parseValue(mem.trim(u8, rest[1..], " \t"));
    return .{ .label = label, .value = value };
}

fn parseValue(raw: []const u8) !f64 {
    if (raw.len == 0) return error.InvalidSyntax;
    var i: usize = 0;
    if (raw[i] == '-') i += 1;
    var digits: usize = 0;
    while (i < raw.len and raw[i] >= '0' and raw[i] <= '9') : (i += 1) digits += 1;
    if (digits == 0) return error.InvalidNumber;
    if (i < raw.len and raw[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < raw.len and raw[i] >= '0' and raw[i] <= '9') : (i += 1) {}
        if (i == frac_start) return error.InvalidNumber;
    }
    if (i != raw.len) return error.InvalidNumber;
    const value = std.fmt.parseFloat(f64, raw) catch return error.InvalidNumber;
    if (!math.isFinite(value)) return error.InvalidNumber;
    if (value < 0) return error.NegativeValue;
    return if (value == 0) 0 else value;
}

fn parseAccDescrBlock(arena: Allocator, first: []const u8, lines: *LineIterator) !?[]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    const first_trimmed = mem.trim(u8, first, " \t");
    if (mem.findScalar(u8, first_trimmed, '}')) |close| {
        const value = mem.trim(u8, first_trimmed[0..close], " \t");
        if (value.len == 0) return null;
        const normalized = try normalizeSingle(arena, value);
        return normalized;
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

fn emptyToNull(arena: Allocator, value: []const u8) !?[]const u8 {
    const normalized = try normalizeSingle(arena, value);
    return if (normalized.len == 0) null else normalized;
}

/// Collapses runs of spaces and tabs to one space; returns a slice of `value`
/// when there is nothing to rewrite.
fn normalizeSingle(arena: Allocator, value: []const u8) ![]const u8 {
    const trimmed = mem.trim(u8, value, " \t");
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

fn isBlank(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn unescape(arena: Allocator, raw: []const u8) ![]const u8 {
    if (mem.findScalar(u8, raw, '\\') == null) return raw;
    const out = try arena.alloc(u8, raw.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const byte = raw[i];
        if (byte != '\\') {
            out[n] = byte;
            n += 1;
            i += 1;
            continue;
        }
        i += 1;
        if (i >= raw.len) break;
        out[n] = switch (raw[i]) {
            'b' => '\x08',
            'f' => '\x0c',
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'v' => '\x0b',
            '0' => 0,
            else => raw[i],
        };
        n += 1;
        i += 1;
    }
    return out[0..n];
}

/// Returns the remainder after `word` when `word` ends at whitespace or the
/// end of the line (Mermaid keywords end at whitespace, a comment, or EOF).
fn keywordRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    if (line.len == word.len) return line[word.len..];
    const next = line[word.len];
    if (next != ' ' and next != '\t') return null;
    return line[word.len..];
}

/// Drops a trailing `%%` comment that is not inside a quoted label.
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

/// Picks dark or light ink for text drawn on a slice fill, independent of the
/// page text color, so labels stay readable with a dark Options.theme.
fn inkOn(fill: scene.Color) scene.Color {
    const brightness = 0.299 * @as(f32, @floatFromInt(fill.r)) +
        0.587 * @as(f32, @floatFromInt(fill.g)) +
        0.114 * @as(f32, @floatFromInt(fill.b));
    if (brightness < 140.0) return .{ .r = 0xFF, .g = 0xFF, .b = 0xFF, .a = 1.0 };
    return dark_ink;
}

fn layoutWidth(opts: Options, label: []const u8, size: f32, style: TextStyle) f32 {
    return opts.measurer.width(label, size, style) * fallback_width_scale;
}

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    const count = model.slices.len;
    if (count == 0) return error.NoSlices;
    var total: f64 = 0;
    for (model.slices) |slice| {
        if (!math.isFinite(slice.value) or slice.value < 0) return error.InvalidModel;
        total += slice.value;
    }
    if (!math.isFinite(total)) return error.InvalidNumber;
    if (total <= 0) return error.ZeroTotal;

    const title_size = th.font_size + title_size_delta;
    const title_height: f32 = if (model.title != null)
        title_size * th.label_line_height
    else
        0;
    const diameter = radius * 2;

    const labels = try arena.alloc([]const u8, count);
    var legend_width: f32 = 0;
    for (model.slices, 0..) |slice, index| {
        labels[index] = if (model.show_data)
            try arena.print("{s} [{d}]", .{ slice.label, slice.value })
        else
            slice.label;
        legend_width = @max(
            legend_width,
            layoutWidth(opts, labels[index], label_size, .{}),
        );
    }
    legend_width += swatch + swatch_gap;
    const legend_height = @as(f32, @floatFromInt(count)) * row_height;

    const chart_width = diameter + legend_gap + legend_width;
    const title_width: f32 = if (model.title) |title|
        layoutWidth(opts, title, title_size, .{ .bold = true })
    else
        0;
    const content_width = @max(chart_width, title_width);
    const content_height = @max(diameter, legend_height);
    const pad = th.diagram_padding;
    const width = content_width + pad * 2;
    const height = pad * 2 + title_height + content_height;

    const cx = pad + radius;
    const cy = pad + title_height + content_height / 2;
    const legend_x = pad + diameter + legend_gap;
    const legend_y = pad + title_height + (content_height - legend_height) / 2;
    const title_y = pad + title_height / 2;

    var wedge_count: usize = 0;
    var inside_count: usize = 0;
    for (model.slices) |slice| {
        if (slice.value <= 0) continue;
        wedge_count += 1;
        inside_count += 1;
    }
    const title_count: usize = if (model.title != null) 1 else 0;
    const item_count = title_count + wedge_count + inside_count + count * 2;
    const items = try arena.alloc(scene.Item, item_count);
    const ops = try arena.alloc(scene.PathOp, wedge_count * 4);
    var item_index: usize = 0;
    var op_index: usize = 0;

    if (model.title) |title| {
        items[item_index] = .{ .text = .{
            .pos = .{ .x = width / 2, .y = title_y },
            .text = title,
            .size = title_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        item_index += 1;
    }

    var angle: f64 = 0;
    for (model.slices, 0..) |slice, index| {
        if (slice.value <= 0) continue;
        const share = slice.value / total;
        const end = angle + share * math.pi * 2;
        const color = palette[index % palette.len];
        const wedge_ops = ops[op_index..][0..4];
        writeWedge(wedge_ops, cx, cy, angle, end);
        items[item_index] = .{ .path = .{
            .ops = wedge_ops,
            .paint = .{
                .fill = color,
                .stroke = th.background,
                .stroke_width = 1.0,
            },
        } };
        item_index += 1;
        op_index += 4;
        const mid = (angle + end) / 2;
        const pos = polar(cx, cy, mid, radius * inside_label_radius);
        const percent = percentOf(slice.value, total);
        items[item_index] = .{ .text = .{
            .pos = pos,
            .text = try arena.print("{d}%", .{percent}),
            .size = label_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = inkOn(color),
        } };
        item_index += 1;
        angle = end;
    }

    for (model.slices, 0..) |_, index| {
        const row_y = legend_y + @as(f32, @floatFromInt(index)) * row_height;
        items[item_index] = .{ .rect = .{
            .rect = .{
                .x = legend_x,
                .y = row_y + (row_height - swatch) / 2,
                .w = swatch,
                .h = swatch,
            },
            .radius = 2,
            .paint = .{ .fill = palette[index % palette.len] },
        } };
        item_index += 1;
        items[item_index] = .{ .text = .{
            .pos = .{ .x = legend_x + swatch + swatch_gap, .y = row_y + row_height / 2 },
            .text = labels[index],
            .size = label_size,
            .anchor = .start,
            .baseline = .middle,
            .color = th.text_color,
        } };
        item_index += 1;
    }
    assert(item_index == item_count);
    assert(op_index == wedge_count * 4);

    return .{
        .view_box = .{ .x = 0, .y = 0, .w = width, .h = height },
        .items = items,
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

fn writeWedge(
    out: []scene.PathOp,
    cx: f32,
    cy: f32,
    start: f64,
    end: f64,
) void {
    if (end - start >= math.pi * 2 - full_circle_epsilon) {
        // A full circle cannot be one arc with coincident endpoints; draw two
        // half rings, the shape Pele's `slice` uses.
        out[0] = .{ .move_to = polar(cx, cy, 0, radius) };
        out[1] = .{ .arc_to = .{
            .rx = radius,
            .ry = radius,
            .x_rotation = 0,
            .large_arc = true,
            .sweep = true,
            .to = polar(cx, cy, math.pi, radius),
        } };
        out[2] = .{ .arc_to = .{
            .rx = radius,
            .ry = radius,
            .x_rotation = 0,
            .large_arc = true,
            .sweep = true,
            .to = polar(cx, cy, 0, radius),
        } };
        out[3] = .close;
        return;
    }
    out[0] = .{ .move_to = .{ .x = cx, .y = cy } };
    out[1] = .{ .line_to = polar(cx, cy, start, radius) };
    out[2] = .{ .arc_to = .{
        .rx = radius,
        .ry = radius,
        .x_rotation = 0,
        .large_arc = end - start > math.pi,
        .sweep = true,
        .to = polar(cx, cy, end, radius),
    } };
    out[3] = .close;
}

/// Angle 0 is at the top and increases clockwise, matching Mermaid's pie.
fn polar(cx: f32, cy: f32, angle: f64, distance: f32) scene.Point {
    const x_offset: f32 = @floatCast(@sin(angle) * @as(f64, distance));
    const y_offset: f32 = @floatCast(@cos(angle) * @as(f64, distance));
    return .{ .x = cx + x_offset, .y = cy - y_offset };
}

fn percentOf(value: f64, total: f64) u32 {
    const rounded = @round(value / total * 100.0);
    if (rounded <= 0) return 0;
    return @intFromFloat(rounded);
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

const docs_pie_1 = "pie title Pets adopted by volunteers\n" ++
    "    \"Dogs\" : 386\n" ++
    "    \"Cats\" : 85\n" ++
    "    \"Rats\" : 15\n";

const docs_pie_2 = "---\n" ++
    "config:\n" ++
    "  pie:\n" ++
    "    textPosition: 0.5\n" ++
    "    donutHole: 0.2\n" ++
    "    highlightSlice: Potassium\n" ++
    "  themeVariables:\n" ++
    "    pieOuterStrokeWidth: \"5px\"\n" ++
    "---\n" ++
    "pie showData\n" ++
    "    title Key elements in Product X\n" ++
    "    \"Calcium\" : 42.96\n" ++
    "    \"Potassium\" : 50.05\n" ++
    "    \"Magnesium\" : 10.01\n" ++
    "    \"Iron\" :  5\n";

fn testStripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---\n")) return source;
    const rest = source[4..];
    const close = mem.find(u8, rest, "\n---\n") orelse return source;
    return rest[close + "\n---\n".len ..];
}

fn renderPie(source: []const u8, opts: Options, buffer: []u8) ![]const u8 {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sc = try renderScene(arena, source, opts);
    var writer: Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    return writer.buffered();
}

test "parse docs example 1" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try parse(arena, docs_pie_1);
    try testing.expectEqualStrings("Pets adopted by volunteers", model.title.?);
    try testing.expect(!model.show_data);
    try testing.expectEqual(@as(usize, 3), model.slices.len);
    try testing.expectEqualStrings("Dogs", model.slices[0].label);
    try testing.expectEqual(@as(f64, 386), model.slices[0].value);
    try testing.expectEqualStrings("Cats", model.slices[1].label);
    try testing.expectEqual(@as(f64, 85), model.slices[1].value);
    try testing.expectEqualStrings("Rats", model.slices[2].label);
    try testing.expectEqual(@as(f64, 15), model.slices[2].value);
}

test "parse docs example 2 after frontmatter" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try parse(arena, testStripFrontmatter(docs_pie_2));
    try testing.expect(model.show_data);
    try testing.expectEqualStrings("Key elements in Product X", model.title.?);
    try testing.expectEqual(@as(usize, 4), model.slices.len);
    try testing.expectEqualStrings("Calcium", model.slices[0].label);
    try testing.expectEqual(@as(f64, 42.96), model.slices[0].value);
    try testing.expectEqualStrings("Potassium", model.slices[1].label);
    try testing.expectEqual(@as(f64, 50.05), model.slices[1].value);
    try testing.expectEqualStrings("Magnesium", model.slices[2].label);
    try testing.expectEqual(@as(f64, 10.01), model.slices[2].value);
    try testing.expectEqualStrings("Iron", model.slices[3].label);
    try testing.expectEqual(@as(f64, 5), model.slices[3].value);
}

test "parse unquoted labels, spacing, comments, and accessors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "%% leading comment\n" ++
        "pie   showData   title   a   60/40   pie\n" ++
        "accTitle: a neat acc title\n" ++
        "accDescr {\n" ++
        "  first line\n" ++
        "  second line\n" ++
        "}\n" ++
        "alpha : 60 %% trailing comment\n" ++
        "beta:40.5\n" ++
        "\"gam ma\" : 0\n";
    const model = try parse(arena, source);
    try testing.expect(model.show_data);
    try testing.expectEqualStrings("a 60/40 pie", model.title.?);
    try testing.expectEqualStrings("a neat acc title", model.acc_title.?);
    try testing.expectEqualStrings("first line\nsecond line", model.acc_descr.?);
    try testing.expectEqual(@as(usize, 3), model.slices.len);
    try testing.expectEqualStrings("alpha", model.slices[0].label);
    try testing.expectEqual(@as(f64, 60), model.slices[0].value);
    try testing.expectEqualStrings("beta", model.slices[1].label);
    try testing.expectEqual(@as(f64, 40.5), model.slices[1].value);
    try testing.expectEqualStrings("gam ma", model.slices[2].label);
    try testing.expectEqual(@as(f64, 0), model.slices[2].value);
}

test "parse escapes, accDescr colon form, and no-space sections" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "pie\n" ++
        "accTitle: t\n" ++
        "accDescr:  one   line \n" ++
        "\"a \\\"quote\\\"\" : 1\n" ++
        "'single' : 2\n";
    const model = try parse(arena, source);
    try testing.expectEqualStrings("t", model.acc_title.?);
    try testing.expectEqualStrings("one line", model.acc_descr.?);
    try testing.expectEqualStrings("a \"quote\"", model.slices[0].label);
    try testing.expectEqualStrings("single", model.slices[1].label);
}

test "parse errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "pie\nnot a section\n"));
    try testing.expectError(error.NoSlices, parse(arena, "pie\n"));
    try testing.expectError(error.NoSlices, parse(arena, "pie title only\n"));
    try testing.expectError(error.InvalidNumber, parse(arena, "pie\n\"a\" : abc\n"));
    try testing.expectError(error.InvalidNumber, parse(arena, "pie\n\"a\" : 1.2.3\n"));
    try testing.expectError(error.InvalidNumber, parse(arena, "pie\n\"a\" : 1e5\n"));
    try testing.expectError(error.InvalidNumber, parse(arena, "pie\n\"a\" : 5.\n"));
    try testing.expectError(error.InvalidNumber, parse(arena, "pie\n\"a\" : NaN\n"));
    try testing.expectError(error.InvalidNumber, parse(arena, "pie\n\"a\" : inf\n"));
    try testing.expectError(error.NegativeValue, parse(arena, "pie\n\"a\" : -60.67\n"));
    try testing.expectError(error.ZeroTotal, parse(arena, "pie\n\"a\" : 0\n\"b\" : 0\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "pie\n\"a : 1\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "pie\n\"a\" 1\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "pie\naccDescr {\n  open\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "pie bogus\n\"a\" : 1\n"));
    try testing.expectError(error.InvalidNumber, parse(arena, "pie\n\"a\" : 1 extra\n"));
}

test "render docs example 1" {
    var buffer: [8192]u8 = undefined;
    const rendered = try renderPie(docs_pie_1, .{}, &buffer);
    try testing.expectStringStartsWith(rendered, "<svg ");
    try testing.expect(
        mem.find(u8, rendered, "<title>Pets adopted by volunteers</title>") != null,
    );
    try testing.expect(mem.find(u8, rendered, ">Pets adopted by volunteers</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">Dogs</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">Cats</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">Rats</text>") != null);
    // Every nonzero slice carries its inside percentage label.
    try testing.expect(mem.find(u8, rendered, ">79%</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">17%</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">3%</text>") != null);
    try testing.expect(mem.find(u8, rendered, "<path ") != null);
    try testing.expect(mem.find(u8, rendered, "NaN") == null);
    try testing.expect(mem.find(u8, rendered, "inf") == null);
}

const test_fallback_scale: f32 = 1.18;

/// Re-measures text at DejaVu Sans's wider advance ratio with headroom above
/// the widest measured run, to check the layout's fallback allowance.
fn wideMeasure(_: ?*anyopaque, label: []const u8, size: f32, style: TextStyle) f32 {
    const base: Options = .{};
    return base.measurer.width(label, size, style) * test_fallback_scale;
}

fn textBox(t: scene.Text, wide: Options) scene.Rect {
    const w = wide.measurer.width(t.text, t.size, .{ .bold = t.weight == .bold });
    const x = switch (t.anchor) {
        .start => t.pos.x,
        .middle => t.pos.x - w / 2,
        .end => t.pos.x - w,
    };
    return .{ .x = x, .y = t.pos.y - t.size / 2, .w = w, .h = t.size };
}

test "fallback font text extents stay inside the view box with margin" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opts: Options = .{};
    const wide: Options = .{ .measurer = .{ .measureFn = wideMeasure } };
    const sources = [_][]const u8{
        docs_pie_1,
        testStripFrontmatter(docs_pie_2),
        "pie\n\"Only\" : 1\n",
        "pie\n\"dogs\" : 0\n\"rats\" : 40.12\n",
    };
    for (sources) |source| {
        const sc = try renderScene(arena, source, opts);
        const box = sc.view_box;
        var texts: usize = 0;
        for (sc.items) |item| switch (item) {
            .text => |t| {
                const rect = textBox(t, wide);
                try testing.expect(rect.x >= box.x + 4);
                try testing.expect(rect.y >= box.y + 4);
                try testing.expect(rect.x + rect.w <= box.x + box.w - 4);
                try testing.expect(rect.y + rect.h <= box.y + box.h - 4);
                texts += 1;
            },
            else => {},
        };
        try testing.expect(texts > 0);
    }
}

test "render docs example 2 with showData" {
    var buffer: [16384]u8 = undefined;
    const rendered = try renderPie(testStripFrontmatter(docs_pie_2), .{}, &buffer);
    try testing.expect(mem.find(u8, rendered, ">Calcium [42.96]</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">Potassium [50.05]</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">Magnesium [10.01]</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">Iron [5]</text>") != null);
    try testing.expect(mem.find(u8, rendered, "Key elements in Product X") != null);
}

test "render is deterministic and finite" {
    var first: [8192]u8 = undefined;
    var second: [8192]u8 = undefined;
    const a = try renderPie(docs_pie_1, .{}, &first);
    const b = try renderPie(docs_pie_1, .{}, &second);
    try testing.expectEqualStrings(a, b);
    try testing.expect(mem.find(u8, a, "-0\"") == null);
}

test "single slice renders a full circle with two arcs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sc = try renderScene(arena, "pie\n\"Only\" : 1\n", .{});
    // One wedge, one inside percentage label, one legend swatch and label.
    try testing.expectEqual(@as(usize, 4), sc.items.len);
    var path_count: usize = 0;
    var arc_count: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .path => |path| {
                path_count += 1;
                try testing.expectEqual(@as(usize, 4), path.ops.len);
                for (path.ops) |op| {
                    if (op == .arc_to) {
                        arc_count += 1;
                        try testing.expect(op.arc_to.large_arc);
                        try testing.expect(op.arc_to.sweep);
                    }
                }
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 1), path_count);
    try testing.expectEqual(@as(usize, 2), arc_count);
    try testing.expectEqual(@as(f32, 120), sc.items[0].path.ops[1].arc_to.rx);
}

test "zero slice stays in legend with no wedge" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "pie\n\"dogs\" : 0\n\"rats\" : 40.12\n";
    const model = try parse(arena, source);
    try testing.expectEqual(@as(usize, 2), model.slices.len);
    const sc = try layout(arena, model, .{});
    var paths: usize = 0;
    var texts: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .path => paths += 1,
            .text => texts += 1,
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 1), paths);
    // One legend text per slice plus one inside percentage label.
    try testing.expectEqual(@as(usize, 3), texts);
}

test "every item stays inside the view box" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opts: Options = .{};
    const sources = [_][]const u8{
        docs_pie_1,
        testStripFrontmatter(docs_pie_2),
        "pie\n\"Only\" : 1\n",
    };
    for (sources) |source| {
        const sc = try renderScene(arena, source, opts);
        const box = sc.view_box;
        try testing.expect(box.isFinite());
        try testing.expect(box.w > 0);
        try testing.expect(box.h > 0);
        for (sc.items) |item| {
            switch (item) {
                .rect => |rect| {
                    try testing.expect(rect.rect.x >= box.x);
                    try testing.expect(rect.rect.y >= box.y);
                    try testing.expect(rect.rect.x + rect.rect.w <= box.x + box.w);
                    try testing.expect(rect.rect.y + rect.rect.h <= box.y + box.h);
                },
                .text => |t| {
                    try testing.expect(t.pos.x >= box.x);
                    try testing.expect(t.pos.x <= box.x + box.w);
                    try testing.expect(t.pos.y >= box.y);
                    try testing.expect(t.pos.y <= box.y + box.h);
                },
                .path => |path| {
                    for (path.ops) |op| switch (op) {
                        .move_to => |p| try checkInside(p, box),
                        .line_to => |p| try checkInside(p, box),
                        .quad_to => |q| {
                            try checkInside(q.ctrl, box);
                            try checkInside(q.to, box);
                        },
                        .cubic_to => |c| {
                            try checkInside(c.c1, box);
                            try checkInside(c.c2, box);
                            try checkInside(c.to, box);
                        },
                        .arc_to => |a| try checkInside(a.to, box),
                        .close => {},
                    };
                },
                .ellipse => |ellipse| {
                    try testing.expect(ellipse.rect.isFinite());
                },
            }
        }
    }
}

fn checkInside(point: scene.Point, box: scene.Rect) !void {
    try testing.expect(point.isFinite());
    try testing.expect(point.x >= box.x);
    try testing.expect(point.x <= box.x + box.w);
    try testing.expect(point.y >= box.y);
    try testing.expect(point.y <= box.y + box.h);
}

test "inside slice labels contrast with the slice fill" {
    try testing.expectEqual(dark_ink, inkOn(palette[0]));
    try testing.expectEqual(dark_ink, inkOn(palette[1]));
    try testing.expectEqual(@as(u8, 0xFF), inkOn(palette[8]).r);
}
