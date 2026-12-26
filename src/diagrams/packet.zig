//! Packet diagram: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0` (`packet` and `packet-beta`): an optional
//! `title`, `accTitle:`, `accDescr:`, then contiguous bit fields
//! `<start>-<end>: "<label>"`, `<bit>: "<label>"` or relative `+<bits>: "<label>"`.
//! Fields must start at the bit after the previous one, a range must not end
//! before it starts, and `+0` is rejected, matching Mermaid's parser tests.
//!
//! Layout draws 32-bit rows with byte tinting, byte dividers, absolute bit
//! numbers and one colored box per field span. The frontmatter `packet`
//! options (`bitsPerRow`, `bitOrder`, `showBits`) and theme variables are not
//! read here: rows are always 32 bits, ascending, with bit numbers shown.
//!
//! The model is arena-owned: labels are decoded into `arena` or borrowed from
//! `text`; keep both alive while the model or a scene from it is used.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");
const text_mod = @import("../text.zig");
const TextMeasurer = text_mod.TextMeasurer;

/// Hard cap on packet width so a single field cannot force unbounded output.
/// 4096 bits is 128 rows of 32 bits, or 512 bytes.
pub const max_bits: u32 = 4096;
const max_rows: u32 = max_bits / 32;

const bits_per_row: u32 = 32;
const bit_width: f32 = 32;
const row_height: f32 = 34;
const bit_number_size: f32 = 10;
const num_band: f32 = 16;
const row_gap: f32 = 10;
const label_size: f32 = 14;
const label_min_size: f32 = 9;
const title_size_delta: f32 = 2;

const grid_stroke: scene.Color = .{ .r = 0xAA, .g = 0xAA, .b = 0xAA };
const divider_stroke: scene.Color = .{ .r = 0x88, .g = 0x88, .b = 0x88 };

const FieldStyle = struct { fill: scene.Color, stroke: scene.Color };

const palette = [_]FieldStyle{
    .{ .fill = hex(0xECECFF), .stroke = hex(0x9370DB) },
    .{ .fill = hex(0xFFFFDE), .stroke = hex(0xAAAA33) },
    .{ .fill = hex(0xF9FFEC), .stroke = hex(0x8FA83A) },
    .{ .fill = hex(0xE3F2FD), .stroke = hex(0x5B8DB8) },
    .{ .fill = hex(0xFFF3E0), .stroke = hex(0xC08A4A) },
    .{ .fill = hex(0xF3E5F5), .stroke = hex(0x9C6BB0) },
    .{ .fill = hex(0xE8F5E9), .stroke = hex(0x5E9E6B) },
    .{ .fill = hex(0xFFEBEE), .stroke = hex(0xC26A78) },
};

fn hex(rgb: u24) scene.Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
    };
}

pub const Field = struct {
    start: u32,
    end: u32,
    label: []const u8,
};

pub const Model = struct {
    title: ?[]const u8 = null,
    acc_title: ?[]const u8 = null,
    acc_descr: ?[]const u8 = null,
    fields: []const Field = &.{},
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
    var model: Model = .{};
    var fields: std.ArrayList(Field) = .empty;
    var lines: LineIterator = .{ .rest = text };
    var header_seen = false;
    var next_bit: u32 = 0;

    while (lines.next()) |raw_line| {
        const trimmed = mem.trim(u8, stripComment(raw_line), " \t");
        if (trimmed.len == 0) continue;
        if (!header_seen) {
            try parseHeader(arena, trimmed, &model);
            header_seen = true;
            continue;
        }
        if (keywordRest(trimmed, "title")) |rest| {
            model.title = try normalize(arena, rest);
            continue;
        }
        if (try parseAccessibilityLine(arena, trimmed, &model, &lines)) continue;
        const field = try parseField(arena, trimmed, next_bit);
        next_bit = field.end + 1;
        if (field.end >= max_bits) return error.TooManyBits;
        try fields.append(arena, field);
    }
    if (!header_seen) return error.InvalidSyntax;
    model.fields = try fields.toOwnedSlice(arena);
    return model;
}

fn parseHeader(arena: Allocator, line: []const u8, model: *Model) !void {
    const rest = keywordRest(line, "packet-beta") orelse
        keywordRest(line, "packet") orelse return error.InvalidSyntax;
    const trimmed = mem.trim(u8, rest, " \t");
    if (trimmed.len == 0) return;
    if (keywordRest(trimmed, "title")) |after| {
        model.title = try normalize(arena, after);
        return;
    }
    return error.InvalidSyntax;
}

fn parseAccessibilityLine(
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

fn parseField(arena: Allocator, line: []const u8, next_bit: u32) !Field {
    var pos: usize = 0;
    var start: u32 = 0;
    var end: u32 = 0;
    if (line[0] == '+') {
        pos = 1;
        const bits = try parseBits(line, &pos);
        if (bits == 0) return error.ZeroBitField;
        if (@as(u64, next_bit) + bits > max_bits) return error.TooManyBits;
        start = next_bit;
        end = next_bit + bits - 1;
    } else {
        start = try parseBits(line, &pos);
        if (pos < line.len and line[pos] == '-') {
            pos += 1;
            end = try parseBits(line, &pos);
            if (end < start) return error.InvalidRange;
        } else {
            end = start;
        }
        if (start != next_bit) return error.NotContiguous;
        if (end >= max_bits) return error.TooManyBits;
    }
    skipBlanks(line, &pos);
    if (pos >= line.len or line[pos] != ':') return error.InvalidSyntax;
    pos += 1;
    skipBlanks(line, &pos);
    const label = try parseQuoted(arena, line[pos..]);
    return .{ .start = start, .end = end, .label = label };
}

/// Parses a decimal bit index or count. Values beyond `max_bits` are clamped
/// to a sentinel so later range checks report `TooManyBits` without overflow.
fn parseBits(line: []const u8, pos: *usize) !u32 {
    const start = pos.*;
    var value: u64 = 0;
    while (pos.* < line.len and line[pos.*] >= '0' and line[pos.*] <= '9') {
        value = value * 10 + (line[pos.*] - '0');
        if (value > max_bits) return error.TooManyBits;
        pos.* += 1;
    }
    if (pos.* == start) return error.InvalidSyntax;
    const result: u32 = @intCast(value);
    return result;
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

fn skipBlanks(line: []const u8, pos: *usize) void {
    while (pos.* < line.len and isBlank(line[pos.*])) pos.* += 1;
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

const Fitted = struct { text: []const u8, size: f32 };

/// Shrinks a label to fit `max_width`, then truncates with an ellipsis at the
/// minimum size. Character-by-character width accumulation keeps this linear.
fn fitLabel(
    arena: Allocator,
    measurer: TextMeasurer,
    label: []const u8,
    max_width: f32,
    max_size: f32,
    min_size: f32,
) !Fitted {
    if (label.len == 0) return .{ .text = label, .size = max_size };
    const natural = measurer.width(label, max_size, .{});
    if (natural <= max_width) return .{ .text = label, .size = max_size };
    const at_min = measurer.width(label, min_size, .{});
    if (at_min <= max_width) {
        const scale = if (natural > 0) max_width / natural else 1;
        const size = @max(min_size, @min(max_size, max_size * scale));
        return .{ .text = label, .size = size };
    }
    const ellipsis = "\u{2026}";
    const ell_width = measurer.width(ellipsis, min_size, .{});
    if (ell_width > max_width) return .{ .text = "", .size = min_size };
    var width: f32 = 0;
    var cut: usize = 0;
    var i: usize = 0;
    while (i < label.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(label[i]) catch 1;
        const end = @min(i + seq_len, label.len);
        const cp_width = measurer.width(label[i..end], min_size, .{});
        if (width + cp_width + ell_width > max_width) break;
        width += cp_width;
        i = end;
        cut = end;
    }
    const out = try arena.alloc(u8, cut + ellipsis.len);
    @memcpy(out[0..cut], label[0..cut]);
    @memcpy(out[cut..], ellipsis);
    return .{ .text = out, .size = min_size };
}

fn totalBits(model: Model) u32 {
    if (model.fields.len == 0) return 0;
    return model.fields[model.fields.len - 1].end + 1;
}

fn countPieces(model: Model) usize {
    var pieces: usize = 0;
    for (model.fields) |field| {
        pieces += field.end / bits_per_row - field.start / bits_per_row + 1;
    }
    return pieces;
}

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    const title_size = th.font_size + title_size_delta;
    const title_height: f32 = if (model.title != null) title_size * th.label_line_height else 0;
    const title_gap: f32 = if (model.title != null) 12 else 0;
    const margin = @max(th.diagram_padding * 2, 16);
    const title_width: f32 = if (model.title) |title|
        opts.measurer.width(title, title_size, .{ .bold = true })
    else
        0;
    const total_bits = totalBits(model);
    if (total_bits > max_bits) return error.TooManyBits;
    const rows: u32 = if (total_bits == 0) 0 else (total_bits + bits_per_row - 1) / bits_per_row;
    if (rows > max_rows) return error.TooManyBits;
    if (rows == 0) return layoutEmpty(arena, model, opts, title_width, title_height, margin);

    const grid_width = @as(f32, @floatFromInt(bits_per_row)) * bit_width;
    const stride = row_height + num_band + row_gap;
    const grid_height = @as(f32, @floatFromInt(rows)) * stride - row_gap;
    const content_width = @max(grid_width, title_width);
    const width = content_width + margin * 2;
    const height = margin * 2 + grid_height + title_gap + title_height;
    const grid_left = (width - grid_width) / 2;
    const grid_top = margin;

    const title_count: usize = if (model.title != null) 1 else 0;
    const piece_count = countPieces(model);
    const item_count = @as(usize, rows) * 36 + piece_count * 2 + title_count;
    const items = try arena.alloc(scene.Item, item_count);
    var item_index: usize = 0;
    try drawRowChrome(arena, opts, items, &item_index, grid_left, grid_top, rows);
    try drawFieldPieces(arena, opts, items, &item_index, model, grid_left, grid_top);
    if (model.title) |title| {
        items[item_index] = .{ .text = .{
            .pos = .{
                .x = width / 2,
                .y = margin + grid_height + title_gap + title_height / 2,
            },
            .text = title,
            .size = title_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        item_index += 1;
    }
    std.debug.assert(item_index == item_count);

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
    title_width: f32,
    title_height: f32,
    margin: f32,
) !scene.Scene {
    const th = opts.theme;
    const title_count: usize = if (model.title != null) 1 else 0;
    const width = @max(title_width, 160) + margin * 2;
    const height = margin * 2 + title_height;
    const items = try arena.alloc(scene.Item, title_count);
    if (model.title) |title| {
        items[0] = .{ .text = .{
            .pos = .{ .x = width / 2, .y = margin + title_height / 2 },
            .text = title,
            .size = th.font_size + title_size_delta,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
    }
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = width, .h = height },
        .items = items,
        .background = th.background,
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

fn drawRowChrome(
    arena: Allocator,
    opts: Options,
    items: []scene.Item,
    item_index: *usize,
    grid_left: f32,
    grid_top: f32,
    rows: u32,
) !void {
    const th = opts.theme;
    const grid_width = @as(f32, @floatFromInt(bits_per_row)) * bit_width;
    const stride = row_height + num_band + row_gap;
    const byte_width = bit_width * 8;
    for (0..rows) |row| {
        const row_y = grid_top + @as(f32, @floatFromInt(row)) * stride + num_band;
        items[item_index.*] = .{ .rect = .{
            .rect = .{ .x = grid_left, .y = row_y, .w = grid_width, .h = row_height },
            .paint = .{
                .fill = th.background,
                .stroke = grid_stroke,
                .stroke_width = 1,
            },
        } };
        item_index.* += 1;
        for ([_]f32{ 8, 24 }) |byte_offset| {
            items[item_index.*] = .{ .rect = .{
                .rect = .{
                    .x = grid_left + byte_offset * bit_width,
                    .y = row_y,
                    .w = byte_width,
                    .h = row_height,
                },
                .paint = .{ .fill = th.alt_background },
            } };
            item_index.* += 1;
        }
        const divider_ops = try arena.alloc(scene.PathOp, 6);
        for (0..3) |boundary| {
            const x = grid_left + @as(f32, @floatFromInt(boundary + 1)) * byte_width;
            divider_ops[boundary * 2] = .{ .move_to = .{ .x = x, .y = row_y } };
            divider_ops[boundary * 2 + 1] = .{ .line_to = .{ .x = x, .y = row_y + row_height } };
        }
        items[item_index.*] = .{ .path = .{
            .ops = divider_ops,
            .paint = .{ .stroke = divider_stroke, .stroke_width = 1 },
        } };
        item_index.* += 1;
        const base: u32 = @intCast(row);
        for (0..bits_per_row) |col| {
            const value = base * bits_per_row + @as(u32, @intCast(col));
            items[item_index.*] = .{ .text = .{
                .pos = .{
                    .x = grid_left + @as(f32, @floatFromInt(col)) * bit_width + bit_width / 2,
                    .y = row_y - 9,
                },
                .text = try arena.print("{d}", .{value}),
                .size = bit_number_size,
                .anchor = .middle,
                .baseline = .middle,
                .color = th.text_color,
            } };
            item_index.* += 1;
        }
    }
}

fn drawFieldPieces(
    arena: Allocator,
    opts: Options,
    items: []scene.Item,
    item_index: *usize,
    model: Model,
    grid_left: f32,
    grid_top: f32,
) !void {
    const th = opts.theme;
    const stride = row_height + num_band + row_gap;
    for (model.fields, 0..) |field, field_index| {
        const style = palette[field_index % palette.len];
        const first_row = field.start / bits_per_row;
        const last_row = field.end / bits_per_row;
        var row = first_row;
        while (row <= last_row) : (row += 1) {
            const row_start = row * bits_per_row;
            const piece_start = @max(field.start, row_start);
            const piece_end = @min(field.end, row_start + bits_per_row - 1);
            const x = grid_left + @as(f32, @floatFromInt(piece_start - row_start)) * bit_width + 1;
            const span = @as(f32, @floatFromInt(piece_end - piece_start + 1));
            const w = span * bit_width - 2;
            const y = grid_top + @as(f32, @floatFromInt(row)) * stride + num_band + 4;
            const h = row_height - 8;
            items[item_index.*] = .{ .rect = .{
                .rect = .{ .x = x, .y = y, .w = w, .h = h },
                .radius = 3,
                .paint = .{
                    .fill = style.fill,
                    .stroke = style.stroke,
                    .stroke_width = 1,
                },
            } };
            item_index.* += 1;
            const fitted = try fitLabel(
                arena,
                opts.measurer,
                field.label,
                w - 4,
                label_size,
                label_min_size,
            );
            items[item_index.*] = .{ .text = .{
                .pos = .{ .x = x + w / 2, .y = y + h / 2 },
                .text = fitted.text,
                .size = fitted.size,
                .anchor = .middle,
                .baseline = .middle,
                .color = th.text_color,
            } };
            item_index.* += 1;
        }
    }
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

test "parse docs example 1: TCP packet" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs_json = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "corpus/mermaid-12.1.0/docs/packet-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const items = parsed.array.items;
    try std.testing.expectEqual(@as(usize, 4), items.len);

    const model = try parse(arena, stripFrontmatter(items[0].string));
    try std.testing.expect(model.title == null);
    try std.testing.expectEqual(@as(usize, 17), model.fields.len);
    try std.testing.expectEqual(@as(u32, 0), model.fields[0].start);
    try std.testing.expectEqual(@as(u32, 15), model.fields[0].end);
    try std.testing.expectEqualStrings("Source Port", model.fields[0].label);
    try std.testing.expectEqual(@as(u32, 192), model.fields[16].start);
    try std.testing.expectEqual(@as(u32, 255), model.fields[16].end);
    try std.testing.expectEqualStrings("Data (variable length)", model.fields[16].label);
    try std.testing.expectEqual(@as(u32, 106), model.fields[6].start);
    try std.testing.expectEqual(@as(u32, 106), model.fields[6].end);
    try std.testing.expectEqualStrings("URG", model.fields[6].label);
}

test "parse docs examples 2, 3, 4" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs_json = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "corpus/mermaid-12.1.0/docs/packet-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const items = parsed.array.items;

    const udp = try parse(arena, stripFrontmatter(items[1].string));
    try std.testing.expectEqualStrings("UDP Packet", udp.title.?);
    try std.testing.expectEqual(@as(usize, 5), udp.fields.len);
    try std.testing.expectEqual(@as(u32, 0), udp.fields[0].start);
    try std.testing.expectEqual(@as(u32, 15), udp.fields[0].end);
    try std.testing.expectEqualStrings("Source Port", udp.fields[0].label);
    try std.testing.expectEqual(@as(u32, 16), udp.fields[1].start);
    try std.testing.expectEqual(@as(u32, 31), udp.fields[1].end);
    try std.testing.expectEqualStrings("Destination Port", udp.fields[1].label);
    try std.testing.expectEqual(@as(u32, 95), udp.fields[4].end);

    const config_bits = try parse(arena, stripFrontmatter(items[2].string));
    try std.testing.expectEqual(@as(usize, 4), config_bits.fields.len);
    try std.testing.expectEqualStrings("DATA", config_bits.fields[0].label);
    try std.testing.expectEqual(@as(u32, 12), config_bits.fields[2].start);
    try std.testing.expectEqual(@as(u32, 12), config_bits.fields[2].end);
    try std.testing.expectEqualStrings("EN", config_bits.fields[2].label);

    const config_theme = try parse(arena, stripFrontmatter(items[3].string));
    try std.testing.expectEqual(@as(usize, 3), config_theme.fields.len);
    try std.testing.expectEqual(@as(u32, 32), config_theme.fields[2].start);
    try std.testing.expectEqual(@as(u32, 63), config_theme.fields[2].end);
}

test "parse spec cases: relative, single bits, splitting, errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const empty = try parse(arena, "packet-beta\n");
    try std.testing.expectEqual(@as(usize, 0), empty.fields.len);
    const empty2 = try parse(arena, "packet\n");
    try std.testing.expectEqual(@as(usize, 0), empty2.fields.len);

    const access = try parse(
        arena,
        "packet\n" ++
            "    title Packet diagram\n" ++
            "    accTitle: Packet accTitle\n" ++
            "    accDescr: Packet accDescription\n" ++
            "    0-10: \"test\"\n",
    );
    try std.testing.expectEqualStrings("Packet diagram", access.title.?);
    try std.testing.expectEqualStrings("Packet accTitle", access.acc_title.?);
    try std.testing.expectEqualStrings("Packet accDescription", access.acc_descr.?);
    try std.testing.expectEqual(@as(u32, 11), access.fields[0].end - access.fields[0].start + 1);

    const single = try parse(arena, "packet\n0-10: \"test\"\n11: \"single\"\n");
    try std.testing.expectEqual(@as(u32, 11), single.fields[1].start);
    try std.testing.expectEqual(@as(u32, 11), single.fields[1].end);

    const relative = try parse(arena, "packet\n+8: \"byte\"\n+16: \"word\"\n");
    try std.testing.expectEqual(@as(u32, 0), relative.fields[0].start);
    try std.testing.expectEqual(@as(u32, 7), relative.fields[0].end);
    try std.testing.expectEqual(@as(u32, 8), relative.fields[1].start);
    try std.testing.expectEqual(@as(u32, 23), relative.fields[1].end);

    try std.testing.expectError(
        error.NotContiguous,
        parse(arena, "packet\n0-16: \"test\"\n18-20: \"error\"\n"),
    );
    try std.testing.expectError(
        error.NotContiguous,
        parse(arena, "packet\n+16: \"test\"\n18-20: \"error\"\n"),
    );
    try std.testing.expectError(
        error.NotContiguous,
        parse(arena, "packet\n0-16: \"test\"\n18: \"error\"\n"),
    );
    try std.testing.expectError(
        error.NotContiguous,
        parse(arena, "packet\n+16: \"test\"\n18: \"error\"\n"),
    );
    try std.testing.expectError(
        error.NotContiguous,
        parse(arena, "packet\n0-16: \"test\"\n17: \"good\"\n19: \"error\"\n"),
    );
    try std.testing.expectError(
        error.InvalidRange,
        parse(arena, "packet\n0-16: \"test\"\n25-20: \"error\"\n"),
    );
    try std.testing.expectError(error.ZeroBitField, parse(arena, "packet\n+0: \"test\"\n"));
    try std.testing.expectError(error.TooManyBits, parse(arena, "packet\n0-5000: \"big\"\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "packet\n0-7: unquoted\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "packet\n0-7 \"test\"\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "packet\n0-7: \"test\" extra\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "packet\n0-7: \"open\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "packet\n-3: \"x\"\n"));
}

test "render all four docs examples" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs_json = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "corpus/mermaid-12.1.0/docs/packet-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    var buffer: [131072]u8 = undefined;
    var again_buffer: [131072]u8 = undefined;
    for (parsed.array.items, 0..) |item, index| {
        const source = stripFrontmatter(item.string);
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
                try std.testing.expect(mem.find(u8, rendered, ">Source Port</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">URG</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">FIN</text>") != null);
                try std.testing.expect(
                    mem.find(u8, rendered, ">Data (variable length)</text>") != null,
                );
                try std.testing.expect(mem.find(u8, rendered, ">255</text>") != null);
            },
            1 => {
                try std.testing.expect(mem.find(u8, rendered, "<title>UDP Packet</title>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">UDP Packet</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">Destination Port</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">Checksum</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">95</text>") != null);
            },
            2 => {
                try std.testing.expect(mem.find(u8, rendered, ">DATA</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">TYPE</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">EN</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">RESERVED</text>") != null);
            },
            else => {
                try std.testing.expect(mem.find(u8, rendered, ">Source Port</text>") != null);
                try std.testing.expect(mem.find(u8, rendered, ">Sequence Number</text>") != null);
            },
        }
    }
}

test "generated 512-bit packet renders deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "packet\ntitle Generated\n");
    for (0..64) |index| {
        try source.print(arena, "+8: \"Field {d}\"\n", .{index});
    }
    var first: [131072]u8 = undefined;
    var second: [131072]u8 = undefined;
    const a = try renderSvg(arena, source.items, .{}, &first);
    const b = try renderSvg(arena, source.items, .{}, &second);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(mem.find(u8, a, ">Field 63</text>") != null);
    try std.testing.expect(mem.find(u8, a, ">511</text>") != null);
    const sc = try renderScene(arena, source.items, .{});
    try std.testing.expect(sc.view_box.isFinite());
    try std.testing.expect(sc.view_box.h > 400);
}

test "render is deterministic, finite and inside the view box" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "packet\ntitle Determinism\n" ++
        "0-10: \"test\"\n11-90: \"multiple\"\n";
    var first: [65536]u8 = undefined;
    var second: [65536]u8 = undefined;
    const a = try renderSvg(arena, source, .{}, &first);
    const b = try renderSvg(arena, source, .{}, &second);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(mem.find(u8, a, ">multiple</text>") != null);
    try std.testing.expect(mem.find(u8, a, ">63</text>") != null);
    try std.testing.expect(mem.find(u8, a, ">90</text>") != null);

    const sc = try renderScene(arena, source, .{});
    const box = sc.view_box;
    try std.testing.expect(box.isFinite());
    try std.testing.expect(box.w > 0);
    try std.testing.expect(box.h > 0);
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

test "empty packet renders a valid scene and title" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [2048]u8 = undefined;
    const bare = try renderSvg(arena, "packet\n", .{}, &buffer);
    try std.testing.expectStringStartsWith(bare, "<svg ");
    var buffer2: [2048]u8 = undefined;
    const titled = try renderSvg(arena, "packet\ntitle Empty\n", .{}, &buffer2);
    try std.testing.expect(mem.find(u8, titled, ">Empty</text>") != null);
}
