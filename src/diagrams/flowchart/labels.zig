//! Flowchart label decoding, line splitting, and greedy wrapping.
//!
//! Labels are decoded from Mermaid's plain/quoted/markdown forms into display
//! lines. Every line is an arena-owned or borrowed slice valid while the arena
//! and the source text live. Measurement goes through the caller's
//! `TextMeasurer`; no allocator is needed for measurement itself.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const options_mod = @import("../../options.zig");
const Options = options_mod.Options;
const text = @import("../../text.zig");
const model = @import("model.zig");

/// Greedy wrap width for labels, matching Mermaid's 200px HTML label cap.
pub const wrap_width: f32 = 200.0;

pub const Label = struct {
    lines: []const []const u8,
    max_w: f32,
    line_h: f32,
    font_size: f32,

    pub const empty: Label = .{
        .lines = &.{},
        .max_w = 0,
        .line_h = 24,
        .font_size = 16,
    };

    pub fn lineCount(self: Label) u32 {
        return @intCast(self.lines.len);
    }
};

/// Decode `raw` into wrapped display lines. Markdown labels drop their outer
/// backticks and `**` emphasis markers; `<br>`, `<br/>`, `<br />` and real
/// newlines split lines. Empty lines are dropped so no empty text item is
/// emitted.
pub fn prepare(
    arena: Allocator,
    raw: []const u8,
    label_type: model.LabelType,
    font_size: f32,
    line_height: f32,
    measurer: text.TextMeasurer,
) !Label {
    const size: f32 = if (std.math.isFinite(font_size) and font_size > 0)
        font_size
    else
        16;
    const height_factor = if (std.math.isFinite(line_height) and line_height > 0)
        line_height
    else
        1.5;
    const line_h = size * height_factor;
    const clean = if (label_type == .markdown) try cleanMarkdown(arena, raw) else raw;
    var lines: std.ArrayList([]const u8) = .empty;
    var segment_start: usize = 0;
    var i: usize = 0;
    while (i < clean.len) {
        var break_len: usize = 1;
        var is_break = clean[i] == '\n' or clean[i] == '\r';
        if (clean[i] == '<') {
            if (brTagLength(clean[i..])) |len| {
                is_break = true;
                break_len = len;
            }
        }
        if (is_break) {
            try wrapSegment(arena, clean[segment_start..i], size, measurer, &lines);
            i += break_len;
            segment_start = i;
        } else {
            i += 1;
        }
    }
    if (segment_start < clean.len) {
        try wrapSegment(arena, clean[segment_start..], size, measurer, &lines);
    }
    const owned = try lines.toOwnedSlice(arena);
    var max_w: f32 = 0;
    for (owned) |line| {
        const w = measurer.width(line, size, .{});
        if (w > max_w) max_w = w;
    }
    return .{
        .lines = owned,
        .max_w = max_w,
        .line_h = line_h,
        .font_size = size,
    };
}

/// Length of a `<br>`, `<br/>`, or `<br />` tag at the start of `bytes`,
/// case-insensitive for the tag name, or null when there is none.
fn brTagLength(bytes: []const u8) ?usize {
    if (bytes.len < 4 or bytes[0] != '<') return null;
    if (std.ascii.toLower(bytes[1]) != 'b' or std.ascii.toLower(bytes[2]) != 'r') return null;
    var i: usize = 3;
    while (i < bytes.len and (bytes[i] == ' ' or bytes[i] == '\t')) : (i += 1) {}
    if (i < bytes.len and bytes[i] == '/') i += 1;
    while (i < bytes.len and (bytes[i] == ' ' or bytes[i] == '\t')) : (i += 1) {}
    if (i < bytes.len and bytes[i] == '>') return i + 1;
    return null;
}

/// Strip outer backticks and `**` pairs from a markdown label. Returns the
/// original slice when nothing changes.
fn cleanMarkdown(arena: Allocator, raw: []const u8) ![]const u8 {
    var start: usize = 0;
    var end: usize = raw.len;
    while (start < end and (raw[start] == ' ' or raw[start] == '\t')) : (start += 1) {}
    while (end > start and (raw[end - 1] == ' ' or raw[end - 1] == '\t')) : (end -= 1) {}
    if (end > start + 1 and raw[start] == '`' and raw[end - 1] == '`') {
        start += 1;
        end -= 1;
    }
    const body = raw[start..end];
    if (mem.find(u8, body, "**") == null) return body;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < body.len) {
        if (i + 1 < body.len and body[i] == '*' and body[i + 1] == '*') {
            i += 2;
            continue;
        }
        try out.append(arena, body[i]);
        i += 1;
    }
    return out.items;
}

fn wrapSegment(
    arena: Allocator,
    raw_segment: []const u8,
    font_size: f32,
    measurer: text.TextMeasurer,
    lines: *std.ArrayList([]const u8),
) !void {
    const segment = mem.trim(u8, raw_segment, " \t\r");
    if (segment.len == 0) return;
    if (measurer.width(segment, font_size, .{}) <= wrap_width) {
        try lines.append(arena, segment);
        return;
    }
    var cursor: usize = 0;
    while (cursor < segment.len) {
        while (cursor < segment.len and isSpace(segment[cursor])) : (cursor += 1) {}
        if (cursor >= segment.len) break;
        const word_end = findWordEnd(segment, cursor);
        const word = segment[cursor..word_end];
        if (measurer.width(word, font_size, .{}) > wrap_width) {
            cursor = try splitLongWord(
                arena,
                segment,
                cursor,
                word_end,
                font_size,
                measurer,
                lines,
            );
            continue;
        }
        // Try to extend the current line with as many following words as fit.
        var line_end = word_end;
        var probe = word_end;
        while (probe < segment.len) {
            var next = probe;
            while (next < segment.len and isSpace(segment[next])) : (next += 1) {}
            if (next >= segment.len) break;
            const next_end = findWordEnd(segment, next);
            const candidate = segment[cursor..next_end];
            if (measurer.width(candidate, font_size, .{}) > wrap_width) break;
            line_end = next_end;
            probe = next_end;
        }
        try lines.append(arena, segment[cursor..line_end]);
        cursor = line_end;
    }
}

/// Split a single word that is wider than the wrap width on UTF-8 code points.
fn splitLongWord(
    arena: Allocator,
    segment: []const u8,
    start: usize,
    word_end: usize,
    font_size: f32,
    measurer: text.TextMeasurer,
    lines: *std.ArrayList([]const u8),
) !usize {
    var chunk_start = start;
    var index = start;
    var accum: f32 = 0;
    while (index < word_end) {
        const seq_len = std.unicode.utf8ByteSequenceLength(segment[index]) catch 1;
        const len: usize = @min(seq_len, word_end - index);
        const piece = segment[index .. index + len];
        const w = measurer.width(piece, font_size, .{});
        if (accum + w > wrap_width and index > chunk_start) {
            try lines.append(arena, segment[chunk_start..index]);
            chunk_start = index;
            accum = 0;
        }
        accum += w;
        index += len;
    }
    if (chunk_start < word_end) try lines.append(arena, segment[chunk_start..word_end]);
    return word_end;
}

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn findWordEnd(segment: []const u8, start: usize) usize {
    var i = start;
    while (i < segment.len and !isSpace(segment[i])) : (i += 1) {}
    return i;
}

test "plain label splits on br and newline" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opts: Options = .{};
    const label = try prepare(arena, "A<br>B<br/>C<br />D\nE", .text, 16, 1.5, opts.measurer);
    try testing.expectEqual(@as(usize, 5), label.lines.len);
    try testing.expectEqualStrings("A", label.lines[0]);
    try testing.expectEqualStrings("E", label.lines[4]);
    try testing.expectEqual(@as(f32, 24), label.line_h);
}

test "markdown strips backticks and bold markers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opts: Options = .{};
    const label = try prepare(
        arena,
        "The **cat**\n  in the hat",
        .markdown,
        16,
        1.5,
        opts.measurer,
    );
    try testing.expectEqual(@as(usize, 2), label.lines.len);
    try testing.expectEqualStrings("The cat", label.lines[0]);
    try testing.expectEqualStrings("in the hat", label.lines[1]);
}

test "long labels wrap on spaces and split oversized words" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opts: Options = .{};
    var long: std.ArrayList(u8) = .empty;
    for (0..20) |_| try long.appendSlice(arena, "word ");
    const label = try prepare(arena, long.items, .text, 16, 1.5, opts.measurer);
    try testing.expect(label.lines.len > 1);
    for (label.lines) |line| {
        try testing.expect(opts.measurer.width(line, 16, .{}) <= wrap_width + 0.01);
    }
    const chunk = try prepare(
        arena,
        "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz",
        .text,
        16,
        1.5,
        opts.measurer,
    );
    try testing.expect(chunk.lines.len >= 2);
    // Every character survives the split.
    var total: usize = 0;
    for (chunk.lines) |line| total += line.len;
    try testing.expectEqual(@as(usize, 78), total);
}
