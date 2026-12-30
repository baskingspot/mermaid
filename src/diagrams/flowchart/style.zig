//! Flowchart CSS-ish style parsing and paint resolution.
//!
//! Mermaid stores style declarations as raw strings (`fill:#f9f`,
//! `border:1px solid red`, `stroke-dasharray:5 5`). The parser keeps them
//! verbatim; layout resolves classes and styles into a `Style` value and
//! turns that into `scene.Paint` with Mermaid's default palette. Unknown
//! properties are ignored so malformed or future CSS never fails a render.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const scene = @import("../../scene.zig");
const Color = scene.Color;
const theme_mod = @import("../../theme.zig");

pub const Style = struct {
    fill: ?Color,
    fill_none: bool,
    stroke: ?Color,
    stroke_none: bool,
    stroke_width: ?f32,
    /// Null means unspecified; an empty slice means `stroke-dasharray:none`.
    dash: ?[]const f32,
    text_color: ?Color,
    font_size: ?f32,
    opacity: ?f32,

    pub const empty: Style = .{
        .fill = null,
        .fill_none = false,
        .stroke = null,
        .stroke_none = false,
        .stroke_width = null,
        .dash = null,
        .text_color = null,
        .font_size = null,
        .opacity = null,
    };
};

const named_colors: std.StaticStringMap(Color) = .initComptime(.{
    .{ "red", Color{ .r = 0xFF, .g = 0x00, .b = 0x00, .a = 1.0 } },
    .{ "black", Color{ .r = 0x00, .g = 0x00, .b = 0x00, .a = 1.0 } },
    .{ "white", Color{ .r = 0xFF, .g = 0xFF, .b = 0xFF, .a = 1.0 } },
    .{ "blue", Color{ .r = 0x00, .g = 0x00, .b = 0xFF, .a = 1.0 } },
    .{ "green", Color{ .r = 0x00, .g = 0x80, .b = 0x00, .a = 1.0 } },
    .{ "lime", Color{ .r = 0x00, .g = 0xFF, .b = 0x00, .a = 1.0 } },
    .{ "yellow", Color{ .r = 0xFF, .g = 0xFF, .b = 0x00, .a = 1.0 } },
    .{ "orange", Color{ .r = 0xFF, .g = 0xA5, .b = 0x00, .a = 1.0 } },
    .{ "purple", Color{ .r = 0x80, .g = 0x00, .b = 0x80, .a = 1.0 } },
    .{ "pink", Color{ .r = 0xFF, .g = 0xC0, .b = 0xCB, .a = 1.0 } },
    .{ "gray", Color{ .r = 0x80, .g = 0x80, .b = 0x80, .a = 1.0 } },
    .{ "grey", Color{ .r = 0x80, .g = 0x80, .b = 0x80, .a = 1.0 } },
    .{ "silver", Color{ .r = 0xC0, .g = 0xC0, .b = 0xC0, .a = 1.0 } },
    .{ "cyan", Color{ .r = 0x00, .g = 0xFF, .b = 0xFF, .a = 1.0 } },
    .{ "aqua", Color{ .r = 0x00, .g = 0xFF, .b = 0xFF, .a = 1.0 } },
    .{ "magenta", Color{ .r = 0xFF, .g = 0x00, .b = 0xFF, .a = 1.0 } },
    .{ "fuchsia", Color{ .r = 0xFF, .g = 0x00, .b = 0xFF, .a = 1.0 } },
    .{ "navy", Color{ .r = 0x00, .g = 0x00, .b = 0x80, .a = 1.0 } },
    .{ "teal", Color{ .r = 0x00, .g = 0x80, .b = 0x80, .a = 1.0 } },
    .{ "maroon", Color{ .r = 0x80, .g = 0x00, .b = 0x00, .a = 1.0 } },
    .{ "olive", Color{ .r = 0x80, .g = 0x80, .b = 0x00, .a = 1.0 } },
    .{ "brown", Color{ .r = 0xA5, .g = 0x2A, .b = 0x2A, .a = 1.0 } },
    .{ "gold", Color{ .r = 0xFF, .g = 0xD7, .b = 0x00, .a = 1.0 } },
    .{ "indigo", Color{ .r = 0x4B, .g = 0x00, .b = 0x82, .a = 1.0 } },
    .{ "violet", Color{ .r = 0xEE, .g = 0x82, .b = 0xEE, .a = 1.0 } },
    .{ "coral", Color{ .r = 0xFF, .g = 0x7F, .b = 0x50, .a = 1.0 } },
    .{ "salmon", Color{ .r = 0xFA, .g = 0x80, .b = 0x72, .a = 1.0 } },
    .{ "darkred", Color{ .r = 0x8B, .g = 0x00, .b = 0x00, .a = 1.0 } },
    .{ "darkblue", Color{ .r = 0x00, .g = 0x00, .b = 0x8B, .a = 1.0 } },
    .{ "darkgreen", Color{ .r = 0x00, .g = 0x64, .b = 0x00, .a = 1.0 } },
    .{ "lightblue", Color{ .r = 0xAD, .g = 0xD8, .b = 0xE6, .a = 1.0 } },
    .{ "lightgreen", Color{ .r = 0x90, .g = 0xEE, .b = 0x90, .a = 1.0 } },
    .{ "transparent", Color{ .r = 0x00, .g = 0x00, .b = 0x00, .a = 0 } },
});

/// Parse and apply Mermaid style declaration strings in order. Later
/// declarations override earlier ones.
pub fn parse(arena: Allocator, decls: []const []const u8, base_font_size: f32) !Style {
    var result: Style = .empty;
    try apply(arena, &result, decls, base_font_size);
    return result;
}

pub fn apply(
    arena: Allocator,
    out: *Style,
    decls: []const []const u8,
    base_font_size: f32,
) !void {
    for (decls) |decl| {
        try applyString(arena, out, decl, base_font_size);
    }
}

/// Split one raw style string on top-level `;` and `,` (commas inside
/// `rgb(...)` stay intact) and apply each declaration.
fn applyString(
    arena: Allocator,
    out: *Style,
    raw: []const u8,
    base_font_size: f32,
) !void {
    var depth: u32 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= raw.len) : (i += 1) {
        const at_end = i == raw.len;
        const byte: u8 = if (at_end) 0 else raw[i];
        if (!at_end and byte == '(') depth += 1;
        if (!at_end and byte == ')' and depth > 0) depth -= 1;
        const separator = at_end or (depth == 0 and (byte == ';' or byte == ','));
        if (!separator) continue;
        const segment = mem.trim(u8, raw[start..i], " \t\r\n");
        if (segment.len > 0) try applyDeclaration(arena, out, segment, base_font_size);
        start = i + 1;
    }
}

fn applyDeclaration(
    arena: Allocator,
    out: *Style,
    decl: []const u8,
    base_font_size: f32,
) !void {
    const colon = mem.findScalar(u8, decl, ':') orelse return;
    const prop = mem.trim(u8, decl[0..colon], " \t");
    const value = mem.trim(u8, decl[colon + 1 ..], " \t");
    if (prop.len == 0 or value.len == 0) return;
    if (std.ascii.eqlIgnoreCase(prop, "fill") or std.ascii.eqlIgnoreCase(prop, "background")) {
        applyFill(out, value);
    } else if (std.ascii.eqlIgnoreCase(prop, "stroke") or std.ascii.eqlIgnoreCase(prop, "border")) {
        applyStroke(out, value);
    } else if (std.ascii.eqlIgnoreCase(prop, "stroke-width") or
        std.ascii.eqlIgnoreCase(prop, "border-width"))
    {
        if (parseLength(value)) |width| out.stroke_width = width;
    } else if (std.ascii.eqlIgnoreCase(prop, "stroke-dasharray")) {
        out.dash = try parseDash(arena, value);
    } else if (std.ascii.eqlIgnoreCase(prop, "color")) {
        if (parseColor(value)) |color| out.text_color = color;
    } else if (std.ascii.eqlIgnoreCase(prop, "font-size")) {
        const size = parseFontSize(value, base_font_size) orelse return;
        out.font_size = size;
    } else if (std.ascii.eqlIgnoreCase(prop, "opacity")) {
        const number = std.fmt.parseFloat(f32, stripImportant(value)) catch return;
        if (std.math.isFinite(number)) out.opacity = std.math.clamp(number, 0.0, 1.0);
    }
}

fn applyFill(out: *Style, value: []const u8) void {
    if (std.ascii.eqlIgnoreCase(stripImportant(value), "none")) {
        out.fill = null;
        out.fill_none = true;
        return;
    }
    if (parseColor(value)) |color| {
        out.fill = color;
        out.fill_none = false;
    }
}

fn applyStroke(out: *Style, value: []const u8) void {
    const clean = stripImportant(value);
    if (std.ascii.eqlIgnoreCase(clean, "none")) {
        out.stroke = null;
        out.stroke_none = true;
        return;
    }
    // `rgb(...)`/`rgba(...)` values contain spaces; peel out the color first.
    var rgb_start: usize = 0;
    while (rgb_start + 4 <= clean.len) : (rgb_start += 1) {
        if (std.ascii.startsWithIgnoreCase(clean[rgb_start..], "rgb(") or
            std.ascii.startsWithIgnoreCase(clean[rgb_start..], "rgba(")) break;
    }
    if (rgb_start + 4 <= clean.len and
        (std.ascii.startsWithIgnoreCase(clean[rgb_start..], "rgb(") or
            std.ascii.startsWithIgnoreCase(clean[rgb_start..], "rgba(")))
    {
        if (parseColor(clean[rgb_start..])) |color| {
            out.stroke = color;
            out.stroke_none = false;
        }
        var prefix = mem.tokenizeAny(u8, clean[0..rgb_start], " \t");
        while (prefix.next()) |token| {
            if (parseLength(token)) |width| out.stroke_width = width;
        }
        return;
    }
    if (parseColor(clean)) |color| {
        out.stroke = color;
        out.stroke_none = false;
        return;
    }
    var tokens = mem.tokenizeAny(u8, clean, " \t");
    while (tokens.next()) |token| {
        if (std.ascii.eqlIgnoreCase(token, "none")) {
            out.stroke = null;
            out.stroke_none = true;
            continue;
        }
        if (parseLength(token)) |width| {
            out.stroke_width = width;
            continue;
        }
        if (parseColor(token)) |color| {
            out.stroke = color;
            out.stroke_none = false;
        }
    }
}

fn stripImportant(value: []const u8) []const u8 {
    var clean = mem.trim(u8, value, " \t\r\n");
    if (clean.len >= 10 and std.ascii.eqlIgnoreCase(clean[clean.len - 10 ..], "!important")) {
        clean = mem.trim(u8, clean[0 .. clean.len - 10], " \t");
    }
    return clean;
}

fn parseDash(arena: Allocator, value: []const u8) !?[]const f32 {
    const clean = stripImportant(value);
    if (std.ascii.eqlIgnoreCase(clean, "none")) return &.{};
    var numbers: std.ArrayList(f32) = .empty;
    var tokens = mem.tokenizeAny(u8, clean, " \t,");
    while (tokens.next()) |token| {
        const number = std.fmt.parseFloat(f32, token) catch continue;
        if (!std.math.isFinite(number) or number < 0) continue;
        try numbers.append(arena, @min(number, 10_000.0));
    }
    if (numbers.items.len == 0) return null;
    const values = try numbers.toOwnedSlice(arena);
    return values;
}

fn parseFontSize(value: []const u8, base: f32) ?f32 {
    var clean = stripImportant(value);
    if (clean.len == 0) return null;
    var size: f32 = undefined;
    if (clean[clean.len - 1] == '%') {
        const pct = std.fmt.parseFloat(f32, clean[0 .. clean.len - 1]) catch return null;
        if (!std.math.isFinite(pct)) return null;
        size = base * pct / 100.0;
    } else {
        if (clean.len > 2 and std.ascii.eqlIgnoreCase(clean[clean.len - 2 ..], "px")) {
            clean = clean[0 .. clean.len - 2];
        }
        size = std.fmt.parseFloat(f32, clean) catch return null;
        if (!std.math.isFinite(size) or size <= 0) return null;
    }
    return std.math.clamp(size, 1.0, 512.0);
}

fn parseLength(token: []const u8) ?f32 {
    var clean = stripImportant(token);
    if (clean.len == 0) return null;
    if (clean.len > 2 and std.ascii.eqlIgnoreCase(clean[clean.len - 2 ..], "px")) {
        clean = clean[0 .. clean.len - 2];
    }
    const number = std.fmt.parseFloat(f32, clean) catch return null;
    if (!std.math.isFinite(number) or number < 0) return null;
    return @min(number, 200.0);
}

fn hexNibble(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

/// Parse `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`, `rgb(...)`, `rgba(...)`, or
/// a basic CSS color name.
pub fn parseColor(raw: []const u8) ?Color {
    const token = stripImportant(raw);
    if (token.len == 0) return null;
    if (token[0] == '#') return parseHexColor(token[1..]);
    if (std.ascii.startsWithIgnoreCase(token, "rgb(") or
        std.ascii.startsWithIgnoreCase(token, "rgba("))
    {
        return parseRgbColor(token);
    }
    if (token.len > 24) return null;
    var lower: [24]u8 = undefined;
    for (token, 0..) |byte, index| lower[index] = std.ascii.toLower(byte);
    return named_colors.get(lower[0..token.len]);
}

fn parseHexColor(digits: []const u8) ?Color {
    switch (digits.len) {
        3, 4 => {
            const r = hexNibble(digits[0]) orelse return null;
            const g = hexNibble(digits[1]) orelse return null;
            const b = hexNibble(digits[2]) orelse return null;
            const a: u8 = if (digits.len == 4) (hexNibble(digits[3]) orelse return null) else 15;
            const alpha: f32 = @as(f32, @floatFromInt(a * 17)) / 255.0;
            return .{ .r = r * 17, .g = g * 17, .b = b * 17, .a = alpha };
        },
        6, 8 => {
            const r = hexByte2(digits[0], digits[1]) orelse return null;
            const g = hexByte2(digits[2], digits[3]) orelse return null;
            const b = hexByte2(digits[4], digits[5]) orelse return null;
            const a: u8 = if (digits.len == 8)
                (hexByte2(digits[6], digits[7]) orelse return null)
            else
                255;
            return .{ .r = r, .g = g, .b = b, .a = @as(f32, @floatFromInt(a)) / 255.0 };
        },
        else => return null,
    }
}

fn hexByte2(high: u8, low: u8) ?u8 {
    const h = hexNibble(high) orelse return null;
    const l = hexNibble(low) orelse return null;
    return h * 16 + l;
}

fn parseRgbColor(token: []const u8) ?Color {
    const open = mem.findScalar(u8, token, '(') orelse return null;
    const close = mem.findScalar(u8, token[open..], ')') orelse return null;
    const inner = token[open + 1 .. open + close];
    var parts: [4][]const u8 = undefined;
    var count: usize = 0;
    var tokens = mem.tokenizeAny(u8, inner, " \t,");
    while (tokens.next()) |part| {
        if (count >= 4) return null;
        parts[count] = part;
        count += 1;
    }
    if (count < 3) return null;
    const r = parseChannel(parts[0]) orelse return null;
    const g = parseChannel(parts[1]) orelse return null;
    const b = parseChannel(parts[2]) orelse return null;
    var a: f32 = 1.0;
    if (count == 4) {
        const raw = parts[3];
        if (raw.len > 0 and raw[raw.len - 1] == '%') {
            const pct = std.fmt.parseFloat(f32, raw[0 .. raw.len - 1]) catch return null;
            a = pct / 100.0;
        } else {
            a = std.fmt.parseFloat(f32, raw) catch return null;
        }
        if (!std.math.isFinite(a)) return null;
        a = std.math.clamp(a, 0.0, 1.0);
    }
    return .{ .r = r, .g = g, .b = b, .a = a };
}

fn parseChannel(raw: []const u8) ?u8 {
    if (raw.len == 0) return null;
    if (raw[raw.len - 1] == '%') {
        const pct = std.fmt.parseFloat(f32, raw[0 .. raw.len - 1]) catch return null;
        if (!std.math.isFinite(pct)) return null;
        return @intFromFloat(std.math.clamp(pct * 2.55, 0.0, 255.0));
    }
    const number = std.fmt.parseFloat(f32, raw) catch return null;
    if (!std.math.isFinite(number)) return null;
    return @intFromFloat(std.math.clamp(number, 0.0, 255.0));
}

pub fn nodePaint(t: theme_mod.Theme, style: Style) scene.Paint {
    return .{
        .fill = if (style.fill_none) null else (style.fill orelse t.primary_color),
        .stroke = if (style.stroke_none) null else (style.stroke orelse t.primary_border),
        .stroke_width = style.stroke_width orelse t.stroke_width,
        .dash = style.dash orelse &.{},
        .opacity = style.opacity orelse 1.0,
    };
}

pub fn clusterPaint(t: theme_mod.Theme, style: Style) scene.Paint {
    return .{
        .fill = if (style.fill_none) null else (style.fill orelse t.secondary_color),
        .stroke = if (style.stroke_none) null else (style.stroke orelse t.secondary_border),
        .stroke_width = style.stroke_width orelse t.stroke_width,
        .dash = style.dash orelse &.{},
        .opacity = style.opacity orelse 1.0,
    };
}

pub fn fontSize(t: theme_mod.Theme, style: Style) f32 {
    const size = style.font_size orelse t.font_size;
    return if (std.math.isFinite(size) and size > 0) size else t.font_size;
}

pub fn textColor(style: Style, fallback: Color) Color {
    return style.text_color orelse fallback;
}

test "parse declarations" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var style = try parse(arena, &.{
        "fill:#f9f,stroke:#333,stroke-width:4px",
        "color:#fff;stroke-dasharray:5 5",
        "font-size:50%",
    }, 16);
    try testing.expect(style.fill != null);
    try testing.expectEqual(@as(u8, 0xFF), style.fill.?.r);
    try testing.expectEqual(@as(u8, 0x99), style.fill.?.g);
    try testing.expectEqual(@as(u8, 0xFF), style.fill.?.b);
    try testing.expectEqual(@as(u8, 0x33), style.stroke.?.r);
    try testing.expectEqual(@as(f32, 4), style.stroke_width.?);
    try testing.expectEqual(@as(u8, 0xFF), style.text_color.?.r);
    try testing.expectEqual(@as(usize, 2), style.dash.?.len);
    try testing.expectEqual(@as(f32, 8), style.font_size.?);
    try apply(arena, &style, &.{"fill:none"}, 16);
    try testing.expect(style.fill_none);
    try testing.expect(style.fill == null);
}

test "border shorthand and rgb colors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const style = try parse(arena, &.{
        "background:#0f0",
        "border:1.5px solid rgb(255, 0, 0)",
        "opacity:0.5",
        "unknown:whatever",
    }, 16);
    try testing.expectEqual(@as(u8, 0x00), style.fill.?.r);
    try testing.expectEqual(@as(u8, 0xFF), style.fill.?.g);
    try testing.expectEqual(@as(f32, 1.5), style.stroke_width.?);
    try testing.expectEqual(@as(u8, 255), style.stroke.?.r);
    try testing.expectEqual(@as(f32, 0.5), style.opacity.?);
    try testing.expectEqual(@as(u8, 0xAA), parseColor("#abc").?.r);
    try testing.expectEqual(@as(u8, 0x00), parseColor("red").?.g);
    try testing.expect(parseColor("notacolor") == null);
}

test "malformed values are ignored" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const style = try parse(arena, &.{
        "stroke-width:abc",
        "stroke-dasharray:5 5,bad",
        "5",
        "stroke-dashoffset: 900",
        "animation: dash 25s linear infinite",
        "font-size:bogus",
        "opacity:not",
        "fill:nope",
    }, 16);
    try testing.expect(style.fill == null);
    try testing.expect(!style.fill_none);
    try testing.expect(style.dash != null);
    try testing.expectEqual(@as(usize, 2), style.dash.?.len);
}

test "paint defaults follow theme" {
    const t: theme_mod.Theme = .{};
    const paint = nodePaint(t, .empty);
    try testing.expectEqual(t.primary_color.r, paint.fill.?.r);
    try testing.expectEqual(t.primary_border.b, paint.stroke.?.b);
    try testing.expectEqual(@as(f32, 1), paint.stroke_width);
}
