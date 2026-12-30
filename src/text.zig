//! Deterministic text width measurement.
//!
//! The default measurer reproduces Pele's Arial advance-table fallback:
//! `obsidianmd/pele` at commit `3a2f075ee0c3d914f0fad3545fc0f193693975ac`,
//! `src/text/measurer.ts` and `src/text/metrics.ts` (MIT). It needs no font
//! files, no allocator, and no global mutable state, so identical inputs
//! always produce identical widths. Callers with exact font metrics can
//! supply their own function through `TextMeasurer`.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Style = packed struct {
    bold: bool = false,
    italic: bool = false,
    mono: bool = false,
    sub: bool = false,
    sup: bool = false,
    underline: bool = false,
    _pad: u2 = 0,
};

/// Advance widths in thousandths of an em for printable ASCII 32..126, from
/// Arial. Uncoded code points fall back to `fallback_width` (Pele's 580).
const regular_widths = [_]u16{
    278, 278, 355,  556, 556, 889, 667, 191, 333, 333,
    389, 584, 278,  333, 278, 278, 556, 556, 556, 556,
    556, 556, 556,  556, 556, 556, 278, 278, 584, 584,
    584, 556, 1015, 667, 667, 722, 722, 667, 611, 778,
    722, 278, 500,  667, 556, 833, 722, 778, 667, 778,
    722, 667, 611,  722, 667, 944, 667, 667, 611, 278,
    278, 278, 469,  556, 333, 556, 556, 500, 556, 556,
    278, 556, 556,  222, 222, 500, 222, 833, 556, 556,
    556, 556, 333,  500, 278, 556, 500, 722, 500, 500,
    500, 334, 260,  334, 584,
};

const bold_widths = [_]u16{
    278, 333, 474, 556, 556, 889, 722, 238, 333, 333,
    389, 584, 278, 333, 278, 278, 556, 556, 556, 556,
    556, 556, 556, 556, 556, 556, 333, 333, 584, 584,
    584, 611, 975, 722, 722, 722, 722, 667, 611, 778,
    722, 278, 556, 722, 611, 833, 722, 778, 667, 778,
    722, 667, 611, 722, 667, 944, 667, 667, 611, 333,
    278, 333, 584, 556, 333, 556, 611, 556, 611, 556,
    333, 611, 611, 278, 278, 556, 278, 889, 611, 611,
    611, 611, 389, 556, 333, 611, 556, 778, 556, 556,
    500, 389, 280, 389, 584,
};

const mono_width: u32 = 600;
const wide_width: u32 = 1000;
const fallback_width: u32 = 580;
const del_width: u32 = 580;
const mono_wide_width: u32 = 1200;

/// CSS `font-size="smaller"` divisor for sub- and superscript text.
const smaller: f32 = 1.2;

// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const TextMeasurer = struct {
    ctx: ?*anyopaque = null,
    measureFn: *const fn (ctx: ?*anyopaque, text: []const u8, size: f32, style: Style) f32 =
        defaultMeasure,

    pub const default: TextMeasurer = .{};

    pub fn width(self: TextMeasurer, text: []const u8, size: f32, style: Style) f32 {
        return self.measureFn(self.ctx, text, size, style);
    }
};

/// Width of `text` in pixels at `size`, using the Arial table fallback.
/// Zero padding, no allocation, and linear in `text.len`.
pub fn defaultMeasure(
    _: ?*anyopaque,
    text: []const u8,
    size: f32,
    style: Style,
) f32 {
    const units = measureUnits(text, style);
    const eff: f32 = if (style.sub or style.sup) size / smaller else size;
    return @as(f32, @floatFromInt(units)) * eff / 1000.0;
}

fn measureUnits(text: []const u8, style: Style) u32 {
    if (style.mono) return measureUnitsMode(text, true, false);
    if (style.bold) return measureUnitsMode(text, false, true);
    return measureUnitsMode(text, false, false);
}

/// Keeps the table, bold, and mono choices comptime so the inner loop has one
/// branch per byte. Non-ASCII sequences are decoded and classified like Pele's
/// UTF-16 code units: an astral code point is one wide surrogate plus one
/// zero-width surrogate, so it counts as a single wide glyph.
fn measureUnitsMode(text: []const u8, comptime mono: bool, comptime bold: bool) u32 {
    const table = if (bold) &bold_widths else &regular_widths;
    const fallback_unit: u32 = if (mono) mono_width else fallback_width;
    const wide_unit: u32 = if (mono) mono_wide_width else wide_width;
    var units: u32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len) : (i += 1) {
            const byte = text[i];
            if (byte >= 0x80) break;
            if (byte < 0x20) continue;
            if (byte == 0x7f) {
                units += if (mono) mono_width else del_width;
                continue;
            }
            units += if (mono) mono_width else table[byte - 0x20];
        }
        if (i == text.len) break;
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            units += fallback_unit;
            continue;
        };
        const len: usize = seq_len;
        if (i + len > text.len) {
            i += 1;
            units += fallback_unit;
            continue;
        }
        const decoded: ?u21 = switch (seq_len) {
            2 => std.unicode.utf8Decode2(.{ text[i], text[i + 1] }) catch null,
            3 => std.unicode.utf8Decode3(.{ text[i], text[i + 1], text[i + 2] }) catch null,
            4 => std.unicode.utf8Decode4(.{
                text[i],
                text[i + 1],
                text[i + 2],
                text[i + 3],
            }) catch null,
            else => null,
        };
        const cp = decoded orelse {
            i += 1;
            units += fallback_unit;
            continue;
        };
        i += len;
        if (isZeroWidth(cp)) continue;
        units += if (cp >= 0x10000 or isWide(cp)) wide_unit else fallback_unit;
    }
    return units;
}

fn isZeroWidth(cp: u21) bool {
    return cp == 0xAD or
        (cp >= 0x300 and cp <= 0x36F) or
        (cp >= 0x200B and cp <= 0x200F) or
        (cp >= 0xFE00 and cp <= 0xFE0F) or
        cp == 0xFEFF;
}

fn isWide(cp: u21) bool {
    return (cp >= 0x1100 and cp <= 0x115F) or
        (cp >= 0x2E80 and cp <= 0xA4CF) or
        (cp >= 0xAC00 and cp <= 0xD7A3) or
        (cp >= 0xF900 and cp <= 0xFAFF) or
        (cp >= 0xFE30 and cp <= 0xFE4F) or
        (cp >= 0xFF00 and cp <= 0xFF60) or
        (cp >= 0xFFE0 and cp <= 0xFFE6);
}

fn measure(text: []const u8, size: f32, style: Style) f32 {
    return defaultMeasure(null, text, size, style);
}

test "empty and single space" {
    try testing.expectEqual(@as(f32, 0), measure("", 16, .{}));
    try testing.expectEqual(@as(f32, 4.448), measure(" ", 16, .{}));
}

test "short ASCII regular" {
    // D e c i s i o n = 722 + 556 + 500 + 222 + 500 + 222 + 556 + 556 = 3834.
    try testing.expectEqual(@as(f32, 61.344), measure("Decision", 16, .{}));
}

test "long ASCII regular" {
    const line = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWX";
    try testing.expectEqual(@as(usize, 60), line.len);
    // 34621 units.
    try testing.expectEqual(@as(f32, 553.936), measure(line, 16, .{}));
}

test "bold uses the bold table" {
    // D e c i s i o n bold = 722 + 556 + 556 + 278 + 556 + 278 + 611 + 611.
    try testing.expectEqual(@as(f32, 66.688), measure("Decision", 16, .{ .bold = true }));
}

test "mono ignores the ASCII table" {
    try testing.expectEqual(@as(f32, 76.8), measure("Decision", 16, .{ .mono = true }));
}

test "italic and underline do not change widths" {
    const plain = measure("Decision", 16, .{});
    try testing.expectEqual(plain, measure("Decision", 16, .{ .italic = true }));
    try testing.expectEqual(plain, measure("Decision", 16, .{ .underline = true }));
}

test "sub and sup divide the size by 1.2" {
    const sub = measure("A", 16, .{ .sub = true });
    const sup = measure("A", 16, .{ .sup = true });
    try testing.expectEqual(@as(f32, 8.893333), sub);
    try testing.expectEqual(sub, sup);
    try testing.expectEqual(@as(f32, 51.12), measure("Decision", 16, .{ .sub = true }));
    // 12 / 1.2 is exactly 10, so the arithmetic stays exact.
    try testing.expectEqual(@as(f32, 2.78), measure("I", 12, .{ .sub = true }));
}

test "size scales linearly" {
    try testing.expectEqual(@as(f32, 42.688), measure("AV", 32, .{}));
    try testing.expectEqual(@as(f32, 0), measure("Decision", 0, .{}));
}

test "CJK, full-width, and astral code points are wide" {
    try testing.expectEqual(@as(f32, 48), measure("日本語", 16, .{}));
    try testing.expectEqual(@as(f32, 16), measure("Ａ", 16, .{}));
    try testing.expectEqual(@as(f32, 16), measure("😀", 16, .{}));
    try testing.expectEqual(@as(f32, 19.2), measure("😀", 16, .{ .mono = true }));
}

test "combining marks, joiners, and variation selectors are zero width" {
    try testing.expectEqual(@as(f32, 8.896), measure("e\u{301}", 16, .{}));
    try testing.expectEqual(@as(f32, 0), measure("\u{200B}", 16, .{}));
    try testing.expectEqual(@as(f32, 0), measure("\u{FE0F}", 16, .{}));
    try testing.expectEqual(@as(f32, 0), measure("\u{FEFF}", 16, .{}));
    try testing.expectEqual(@as(f32, 0), measure("\u{AD}", 16, .{}));
}

test "accented UTF-8 falls back to 580 units" {
    try testing.expectEqual(@as(f32, 9.28), measure("é", 16, .{}));
}

test "mixed UTF-8 line" {
    // "日本語 😀 é": 3 wide + space + astral + space + fallback.
    const line = "日本語 😀 é";
    try testing.expectEqual(@as(f32, 82.176), measure(line, 16, .{}));
    // Mono: 3*1200 + 600 + 1200 + 600 + 600 = 6600.
    try testing.expectEqual(@as(f32, 105.6), measure(line, 16, .{ .mono = true }));
}

test "control characters are zero width, DEL keeps Pele's fallback" {
    // a=556, b=556, c=500; tab and newline are skipped.
    try testing.expectEqual(@as(f32, 25.792), measure("a\tb\nc", 16, .{}));
    try testing.expectEqual(@as(f32, 9.28), measure("\x7f", 16, .{}));
    try testing.expectEqual(@as(f32, 9.6), measure("\x7f", 16, .{ .mono = true }));
}

test "invalid UTF-8 counts as one fallback glyph" {
    try testing.expectEqual(@as(f32, 9.28), measure("\xff", 16, .{}));
    try testing.expectEqual(@as(f32, 9.28), measure("\xe6", 16, .{}));
    try testing.expectEqual(@as(f32, 9.6), measure("\xff", 16, .{ .mono = true }));
}

test "measurer seam calls the supplied function with its context" {
    const State = struct {
        calls: u32 = 0,
    };
    const Fake = struct {
        fn measure(
            ctx: ?*anyopaque,
            text: []const u8,
            size: f32,
            style: Style,
        ) f32 {
            const state: *State = @ptrCast(@alignCast(ctx.?));
            state.calls += 1;
            const bold: f32 = if (style.bold) 2 else 1;
            return @as(f32, @floatFromInt(text.len)) * size * bold;
        }
    };
    var state: State = .{};
    const m: TextMeasurer = .{ .ctx = @ptrCast(&state), .measureFn = Fake.measure };
    try testing.expectEqual(@as(f32, 55), m.width("hello world", 5, .{}));
    try testing.expectEqual(@as(f32, 110), m.width("hello world", 5, .{ .bold = true }));
    try testing.expectEqual(@as(u32, 2), state.calls);
    // The default value still measures with the Pele table.
    try testing.expectEqual(@as(f32, 61.344), TextMeasurer.default.width("Decision", 16, .{}));
    try testing.expectEqual(@as(u8, 1), @sizeOf(Style));
}
