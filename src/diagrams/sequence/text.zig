//! Sequence label text: entity decoding, `<br>`/newline splitting, optional
//! greedy word wrapping, and measurement.
//!
//! Returned `PreparedText` lines are arena-owned decoded strings (or borrow
//! `raw` when no decoding was needed). Measurement goes through the caller's
//! `TextMeasurer`; no global state and no allocation outside the arena.

const std = @import("std");
const ascii = std.ascii;
const mem = std.mem;
const Allocator = mem.Allocator;

const metrics_mod = @import("../../text.zig");

pub const Style = metrics_mod.Style;
pub const TextMeasurer = metrics_mod.TextMeasurer;

pub const PreparedText = struct {
    lines: []const []const u8,
    width: f32,
    size: f32,
    line_height: f32,
    height: f32,

    pub const empty: PreparedText = .{
        .lines = &.{},
        .width = 0,
        .size = 0,
        .line_height = 0,
        .height = 0,
    };
};

/// Size and line-height factor for one text style. `bold` selects the bold
/// advance table when measuring.
// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Metrics = struct {
    size: f32,
    line_height_factor: f32,
    bold: bool = false,
};

/// Decodes entities, splits line-break markup, wraps when `wrap_width > 0`,
/// and measures the result.
pub fn prepare(
    arena: Allocator,
    measurer: TextMeasurer,
    raw: []const u8,
    metrics: Metrics,
    wrap_width: f32,
) !PreparedText {
    const raw_lines = try splitDecoded(arena, raw);
    const lines = if (wrap_width > 0)
        try wrapLines(arena, measurer, raw_lines, metrics, wrap_width)
    else
        raw_lines;
    return measureLines(measurer, lines, metrics);
}

fn makeStyle(metrics: Metrics) Style {
    return .{ .bold = metrics.bold };
}

fn measureLines(
    measurer: TextMeasurer,
    lines: []const []const u8,
    metrics: Metrics,
) PreparedText {
    const style = makeStyle(metrics);
    var width: f32 = 0;
    for (lines) |line| {
        width = @max(width, measurer.width(line, metrics.size, style));
    }
    const line_height = metrics.size * metrics.line_height_factor;
    return .{
        .lines = lines,
        .width = width,
        .size = metrics.size,
        .line_height = line_height,
        .height = line_height * @as(f32, @floatFromInt(lines.len)),
    };
}

const Entity = struct {
    cp: u21,
    next: usize,
};

const named_entities: std.StaticStringMap(u21) = .initComptime(.{
    .{ "quot", 0x22 },
    .{ "amp", 0x26 },
    .{ "lt", 0x3C },
    .{ "gt", 0x3E },
    .{ "apos", 0x27 },
    .{ "nbsp", 0xA0 },
    .{ "infin", 0x221E },
    .{ "hearts", 0x2665 },
    .{ "heart", 0x2665 },
    .{ "hellip", 0x2026 },
    .{ "mdash", 0x2014 },
    .{ "ndash", 0x2013 },
    .{ "copy", 0xA9 },
    .{ "reg", 0xAE },
    .{ "trade", 0x2122 },
    .{ "deg", 0xB0 },
    .{ "plusmn", 0xB1 },
    .{ "times", 0xD7 },
    .{ "divide", 0xF7 },
    .{ "ne", 0x2260 },
    .{ "le", 0x2264 },
    .{ "ge", 0x2265 },
    .{ "larr", 0x2190 },
    .{ "rarr", 0x2192 },
    .{ "uarr", 0x2191 },
    .{ "darr", 0x2193 },
    .{ "harr", 0x2194 },
    .{ "alpha", 0x3B1 },
    .{ "beta", 0x3B2 },
    .{ "gamma", 0x3B3 },
    .{ "delta", 0x3B4 },
    .{ "mu", 0x3BC },
    .{ "pi", 0x3C0 },
    .{ "sigma", 0x3C3 },
    .{ "omega", 0x3C9 },
});

fn needsWork(raw: []const u8) bool {
    for (raw) |byte| {
        switch (byte) {
            '&', '#', '<', '\n', '\r' => return true,
            else => {},
        }
    }
    return false;
}

fn splitDecoded(arena: Allocator, raw: []const u8) ![]const []const u8 {
    if (!needsWork(raw)) {
        const single = try arena.alloc([]const u8, 1);
        single[0] = raw;
        return single;
    }
    var lines: std.ArrayList([]const u8) = .empty;
    var buffer: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        const byte = raw[i];
        if (byte == '\n' or byte == '\r') {
            try pushLine(arena, &lines, &buffer);
            if (byte == '\r' and i + 1 < raw.len and raw[i + 1] == '\n') i += 1;
            i += 1;
            continue;
        }
        if (byte == '<') {
            if (matchBr(raw, i)) |after| {
                try pushLine(arena, &lines, &buffer);
                i = after;
                continue;
            }
        }
        if (byte == '&' or byte == '#') {
            if (decodeEntity(raw, i)) |entity| {
                var utf8: [4]u8 = undefined;
                if (std.unicode.utf8Encode(entity.cp, &utf8)) |len| {
                    try buffer.appendSlice(arena, utf8[0..len]);
                    i = entity.next;
                    continue;
                } else |_| {}
            }
        }
        try buffer.append(arena, byte);
        i += 1;
    }
    if (buffer.items.len > 0 or lines.items.len == 0) {
        try pushLine(arena, &lines, &buffer);
    }
    return lines.toOwnedSlice(arena);
}

fn pushLine(
    arena: Allocator,
    lines: *std.ArrayList([]const u8),
    buffer: *std.ArrayList(u8),
) !void {
    const owned = try arena.dupe(u8, buffer.items);
    try lines.append(arena, owned);
    buffer.clearRetainingCapacity();
}

/// Matches `<br>`, `<br/>`, `<br />`, `<br \t/>` and mixed case, returning
/// the index just past `>`.
fn matchBr(raw: []const u8, start: usize) ?usize {
    if (start + 3 > raw.len) return null;
    if (ascii.toLower(raw[start + 1]) != 'b') return null;
    if (ascii.toLower(raw[start + 2]) != 'r') return null;
    var i = start + 3;
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) i += 1;
    if (i < raw.len and raw[i] == '/') i += 1;
    if (i < raw.len and raw[i] == '>') return i + 1;
    return null;
}

fn decodeEntity(raw: []const u8, start: usize) ?Entity {
    const amp = raw[start] == '&';
    const body_start = if (amp) start + 1 else start;
    if (body_start >= raw.len) return null;
    const semi = mem.findScalarPos(u8, raw, body_start, ';') orelse return null;
    if (semi == body_start or semi - body_start > 16) return null;
    var body = raw[body_start..semi];
    if (body[0] == '#') {
        body = body[1..];
        if (body.len == 0) return null;
        if (body[0] == 'x' or body[0] == 'X') {
            const cp = parseHex(body[1..]) orelse return null;
            return checkedEntity(cp, semi + 1);
        }
        if (allDigits(body)) {
            const cp = parseDecimal(body) orelse return null;
            return checkedEntity(cp, semi + 1);
        }
        if (amp) return null;
        if (named_entities.get(body)) |cp| return .{ .cp = cp, .next = semi + 1 };
        return null;
    }
    if (allDigits(body)) return null;
    if (named_entities.get(body)) |cp| return .{ .cp = cp, .next = semi + 1 };
    return null;
}

fn checkedEntity(cp: u21, next: usize) ?Entity {
    if (cp == 0) return null;
    if (cp > 0x10FFFF) return null;
    if (cp >= 0xD800 and cp <= 0xDFFF) return null;
    return .{ .cp = cp, .next = next };
}

fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        if (!ascii.isDigit(byte)) return false;
    }
    return true;
}

fn parseDecimal(text: []const u8) ?u21 {
    var value: u32 = 0;
    for (text) |byte| {
        value = value * 10 + (byte - '0');
        if (value > 0x10FFFF) return null;
    }
    return @intCast(value);
}

fn parseHex(text: []const u8) ?u21 {
    if (text.len == 0 or text.len > 6) return null;
    var value: u32 = 0;
    for (text) |byte| {
        const digit: u32 = switch (byte) {
            '0'...'9' => byte - '0',
            'a'...'f' => byte - 'a' + 10,
            'A'...'F' => byte - 'A' + 10,
            else => return null,
        };
        value = value * 16 + digit;
    }
    if (value > 0x10FFFF) return null;
    return @intCast(value);
}

fn wrapLines(
    arena: Allocator,
    measurer: TextMeasurer,
    lines: []const []const u8,
    metrics: Metrics,
    max_width: f32,
) ![]const []const u8 {
    const style = makeStyle(metrics);
    const space_width = measurer.width(" ", metrics.size, style);
    var out: std.ArrayList([]const u8) = .empty;
    for (lines) |line| {
        if (measurer.width(line, metrics.size, style) <= max_width) {
            try out.append(arena, line);
            continue;
        }
        try wrapOneLine(arena, measurer, line, metrics, max_width, space_width, &out);
    }
    return out.toOwnedSlice(arena);
}

fn wrapOneLine(
    arena: Allocator,
    measurer: TextMeasurer,
    line: []const u8,
    metrics: Metrics,
    max_width: f32,
    space_width: f32,
    out: *std.ArrayList([]const u8),
) !void {
    const style = makeStyle(metrics);
    var buffer: std.ArrayList(u8) = .empty;
    var line_width: f32 = 0;
    var has_word = false;
    var i: usize = 0;
    while (i <= line.len) {
        const end = mem.findScalarPos(u8, line, i, ' ') orelse line.len;
        const word = line[i..end];
        const word_width = measurer.width(word, metrics.size, style);
        if (!has_word) {
            try buffer.appendSlice(arena, word);
            line_width = word_width;
            has_word = true;
        } else if (line_width + space_width + word_width <= max_width) {
            try buffer.append(arena, ' ');
            try buffer.appendSlice(arena, word);
            line_width += space_width + word_width;
        } else {
            try out.append(arena, try arena.dupe(u8, buffer.items));
            buffer.clearRetainingCapacity();
            try buffer.appendSlice(arena, word);
            line_width = word_width;
        }
        if (end >= line.len) break;
        i = end + 1;
    }
    try out.append(arena, try arena.dupe(u8, buffer.items));
}

const testing = std.testing;

fn prepareForTest(arena: Allocator, raw: []const u8, wrap_width: f32) !PreparedText {
    return prepare(arena, .default, raw, .{
        .size = 16,
        .line_height_factor = 1.5,
    }, wrap_width);
}

test "plain text has one borrowed line" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const prepared = try prepareForTest(state.allocator(), "Hello Bob", 0);
    try testing.expectEqual(@as(usize, 1), prepared.lines.len);
    try testing.expectEqualStrings("Hello Bob", prepared.lines[0]);
    try testing.expectEqual(@as(f32, 24), prepared.height);
}

test "decodes Mermaid and HTML entities" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const prepared = try prepareForTest(
        state.allocator(),
        "#9829; &amp; &#65; &#x2665; #infin; #quot;",
        0,
    );
    try testing.expectEqualStrings("\u{2665} & A \u{2665} \u{221E} \"", prepared.lines[0]);
}

test "unknown entity names stay as written" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const prepared = try prepareForTest(state.allocator(), "a #nope; &unknown; b", 0);
    try testing.expectEqualStrings("a #nope; &unknown; b", prepared.lines[0]);
}

test "line break variants split lines" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const prepared = try prepareForTest(
        state.allocator(),
        "one<br/>two<BR />three<br >four",
        0,
    );
    try testing.expectEqual(@as(usize, 4), prepared.lines.len);
    try testing.expectEqualStrings("one", prepared.lines[0]);
    try testing.expectEqualStrings("two", prepared.lines[1]);
    try testing.expectEqualStrings("three", prepared.lines[2]);
    try testing.expectEqualStrings("four", prepared.lines[3]);
    try testing.expectEqual(@as(f32, 96), prepared.height);
}

test "newlines split and trailing breaks drop the empty tail" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const prepared = try prepareForTest(state.allocator(), "a\nb\r\nc\n", 0);
    try testing.expectEqual(@as(usize, 3), prepared.lines.len);
    try testing.expectEqualStrings("c", prepared.lines[2]);
}

test "empty text is one empty line" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const prepared = try prepareForTest(state.allocator(), "", 0);
    try testing.expectEqual(@as(usize, 1), prepared.lines.len);
    try testing.expectEqual(@as(f32, 0), prepared.width);
}

test "wrapping splits at spaces and keeps long words whole" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const prepared = try prepareForTest(
        state.allocator(),
        "Hello John, how are you doing today? Supercalifragilistic",
        80,
    );
    try testing.expect(prepared.lines.len > 2);
    for (prepared.lines) |line| {
        try testing.expect(line.len > 0);
    }
    try testing.expectEqualStrings(
        "Supercalifragilistic",
        prepared.lines[prepared.lines.len - 1],
    );
}
