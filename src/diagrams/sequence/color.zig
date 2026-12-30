//! CSS color parsing for sequence `box` fills and `rect` frame colors.
//!
//! Supports `#rgb`, `#rrggbb`, `rgb()`/`rgba()`, `hsl()`/`hsla()` in comma and
//! space/slash forms, and a table of common CSS named colors. Returns null
//! for `transparent`, unknown names, and malformed values so callers can
//! fall back to theme colors. No allocation, no global state.

const std = @import("std");
const ascii = std.ascii;
const math = std.math;
const mem = std.mem;

const scene = @import("../../scene.zig");
const Color = scene.Color;

fn hex(rgb: u24) Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
        .a = 1.0,
    };
}

const named: std.StaticStringMap(u24) = .initComptime(.{
    .{ "aliceblue", 0xF0F8FF },
    .{ "aqua", 0x00FFFF },
    .{ "beige", 0xF5F5DC },
    .{ "black", 0x000000 },
    .{ "blue", 0x0000FF },
    .{ "brown", 0xA52A2A },
    .{ "coral", 0xFF7F50 },
    .{ "crimson", 0xDC143C },
    .{ "cyan", 0x00FFFF },
    .{ "darkblue", 0x00008B },
    .{ "darkgray", 0xA9A9A9 },
    .{ "darkgreen", 0x006400 },
    .{ "darkgrey", 0xA9A9A9 },
    .{ "darkred", 0x8B0000 },
    .{ "fuchsia", 0xFF00FF },
    .{ "gainsboro", 0xDCDCDC },
    .{ "gold", 0xFFD700 },
    .{ "gray", 0x808080 },
    .{ "green", 0x008000 },
    .{ "grey", 0x808080 },
    .{ "indigo", 0x4B0082 },
    .{ "ivory", 0xFFFFF0 },
    .{ "khaki", 0xF0E68C },
    .{ "lavender", 0xE6E6FA },
    .{ "lightblue", 0xADD8E6 },
    .{ "lightgray", 0xD3D3D3 },
    .{ "lightgreen", 0x90EE90 },
    .{ "lightgrey", 0xD3D3D3 },
    .{ "lightpink", 0xFFB6C1 },
    .{ "lightyellow", 0xFFFFE0 },
    .{ "lime", 0x00FF00 },
    .{ "magenta", 0xFF00FF },
    .{ "maroon", 0x800000 },
    .{ "navy", 0x000080 },
    .{ "olive", 0x808000 },
    .{ "orange", 0xFFA500 },
    .{ "orchid", 0xDA70D6 },
    .{ "pink", 0xFFC0CB },
    .{ "plum", 0xDDA0DD },
    .{ "purple", 0x800080 },
    .{ "rebeccapurple", 0x663399 },
    .{ "red", 0xFF0000 },
    .{ "salmon", 0xFA8072 },
    .{ "silver", 0xC0C0C0 },
    .{ "skyblue", 0x87CEEB },
    .{ "steelblue", 0x4682B4 },
    .{ "tan", 0xD2B48C },
    .{ "teal", 0x008080 },
    .{ "tomato", 0xFF6347 },
    .{ "turquoise", 0x40E0D0 },
    .{ "violet", 0xEE82EE },
    .{ "wheat", 0xF5DEB3 },
    .{ "white", 0xFFFFFF },
    .{ "whitesmoke", 0xF5F5F5 },
    .{ "yellow", 0xFFFF00 },
});

pub fn parse(raw: []const u8) ?Color {
    const input = mem.trim(u8, raw, " \t\r\n");
    if (input.len == 0) return null;
    if (input[0] == '#') return parseHex(input[1..]);
    if (mem.findScalar(u8, input, '(')) |open| {
        if (input[input.len - 1] != ')') return null;
        const inner = input[open + 1 .. input.len - 1];
        const name = input[0..open];
        if (ascii.eqlIgnoreCase(name, "rgb") or ascii.eqlIgnoreCase(name, "rgba")) {
            return parseRgb(inner);
        }
        if (ascii.eqlIgnoreCase(name, "hsl") or ascii.eqlIgnoreCase(name, "hsla")) {
            return parseHsl(inner);
        }
        return null;
    }
    var lower_buf: [32]u8 = undefined;
    if (input.len > lower_buf.len) return null;
    for (input, 0..) |byte, i| lower_buf[i] = ascii.toLower(byte);
    const lower = lower_buf[0..input.len];
    if (mem.eql(u8, lower, "transparent")) return null;
    const rgb = named.get(lower) orelse return null;
    return hex(rgb);
}

fn parseHex(digits: []const u8) ?Color {
    if (digits.len == 3) {
        const r = hexDigit(digits[0]) orelse return null;
        const g = hexDigit(digits[1]) orelse return null;
        const b = hexDigit(digits[2]) orelse return null;
        return .{ .r = r * 17, .g = g * 17, .b = b * 17, .a = 1.0 };
    }
    if (digits.len == 6) {
        const r = hexPair(digits[0], digits[1]) orelse return null;
        const g = hexPair(digits[2], digits[3]) orelse return null;
        const b = hexPair(digits[4], digits[5]) orelse return null;
        return .{ .r = r, .g = g, .b = b, .a = 1.0 };
    }
    return null;
}

fn hexDigit(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

fn hexPair(hi: u8, lo: u8) ?u8 {
    const high = hexDigit(hi) orelse return null;
    const low = hexDigit(lo) orelse return null;
    return high * 16 + low;
}

const Arg = struct {
    value: f32,
    percent: bool,
};

const Args = struct {
    values: [4]Arg = undefined,
    count: usize = 0,
};

fn parseArgs(inner: []const u8) ?Args {
    var args: Args = .{};
    var i: usize = 0;
    while (i < inner.len) {
        const byte = inner[i];
        if (byte == ',' or byte == '/' or byte == ' ' or byte == '\t' or byte == '\n') {
            i += 1;
            continue;
        }
        const start = i;
        while (i < inner.len) : (i += 1) {
            const c = inner[i];
            if (c == ',' or c == '/' or c == ' ' or c == '\t' or c == '\n') break;
        }
        if (args.count >= args.values.len) return null;
        args.values[args.count] = parseToken(inner[start..i]) orelse return null;
        args.count += 1;
    }
    if (args.count < 3 or args.count > 4) return null;
    return args;
}

fn parseToken(token: []const u8) ?Arg {
    if (token.len == 0) return null;
    var text = token;
    var percent = false;
    if (text[text.len - 1] == '%') {
        percent = true;
        text = text[0 .. text.len - 1];
    }
    const value = std.fmt.parseFloat(f32, text) catch return null;
    if (!math.isFinite(value)) return null;
    return .{ .value = value, .percent = percent };
}

fn alphaOf(option: ?Arg) f32 {
    const arg = option orelse return 1;
    const raw = if (arg.percent) arg.value / 100.0 else arg.value;
    return math.clamp(raw, 0, 1);
}

fn parseRgb(inner: []const u8) ?Color {
    const args = parseArgs(inner) orelse return null;
    return .{
        .r = channel(args.values[0]),
        .g = channel(args.values[1]),
        .b = channel(args.values[2]),
        .a = if (args.count == 4) alphaOf(args.values[3]) else 1,
    };
}

fn channel(arg: Arg) u8 {
    const raw = if (arg.percent) arg.value * 255.0 / 100.0 else arg.value;
    const clamped = math.clamp(raw, 0, 255);
    return @intFromFloat(@round(clamped));
}

fn parseHsl(inner: []const u8) ?Color {
    const args = parseArgs(inner) orelse return null;
    const alpha = if (args.count == 4) alphaOf(args.values[3]) else 1;
    const hue = normalizeHue(args.values[0].value);
    const sat = math.clamp(args.values[1].value / 100.0, 0, 1);
    const light = math.clamp(args.values[2].value / 100.0, 0, 1);
    const rgb = hslToRgb(hue, sat, light);
    return .{ .r = rgb[0], .g = rgb[1], .b = rgb[2], .a = alpha };
}

fn normalizeHue(value: f32) f32 {
    const wrapped = @mod(value, 360.0);
    return if (wrapped < 0) wrapped + 360.0 else wrapped;
}

fn hslToRgb(hue: f32, sat: f32, light: f32) [3]u8 {
    const c = (1.0 - @abs(2.0 * light - 1.0)) * sat;
    const h_sector = hue / 60.0;
    const x = c * (1.0 - @abs(@mod(h_sector, 2.0) - 1.0));
    const m = light - c / 2.0;
    var r: f32 = 0;
    var g: f32 = 0;
    var b: f32 = 0;
    if (h_sector < 1) {
        r = c;
        g = x;
    } else if (h_sector < 2) {
        r = x;
        g = c;
    } else if (h_sector < 3) {
        g = c;
        b = x;
    } else if (h_sector < 4) {
        g = x;
        b = c;
    } else if (h_sector < 5) {
        r = x;
        b = c;
    } else {
        r = c;
        b = x;
    }
    return .{ fromUnit(r + m), fromUnit(g + m), fromUnit(b + m) };
}

fn fromUnit(value: f32) u8 {
    return @intFromFloat(@round(math.clamp(value, 0, 1) * 255.0));
}

const testing = std.testing;

test "hex colors" {
    try testing.expectEqual(Color{ .r = 0xFF, .g = 0x00, .b = 0x88, .a = 1.0 }, parse("#f08").?);
    try testing.expectEqual(Color{ .r = 0xEC, .g = 0xEC, .b = 0xFF, .a = 1.0 }, parse("#ECECFF").?);
    try testing.expect(parse("#12") == null);
    try testing.expect(parse("#zzzzzz") == null);
}

test "rgb and rgba" {
    const c = parse("rgb(191, 223, 255)").?;
    try testing.expectEqual(@as(u8, 191), c.r);
    try testing.expectEqual(@as(u8, 223), c.g);
    try testing.expectEqual(@as(u8, 255), c.b);
    try testing.expectEqual(@as(f32, 1), c.a);
    const rgba = parse("rgba(10, 20, 30, 0.5)").?;
    try testing.expectEqual(@as(u8, 10), rgba.r);
    try testing.expectEqual(@as(f32, 0.5), rgba.a);
    const modern = parse("rgb(10 20 30 / 50%)").?;
    try testing.expectEqual(@as(u8, 30), modern.b);
    try testing.expectEqual(@as(f32, 0.5), modern.a);
    try testing.expect(parse("rgb(1, 2)") == null);
}

test "hsl and named colors" {
    const c = parse("hsl(120, 50%, 50%)").?;
    try testing.expectEqual(@as(u8, 64), c.r);
    try testing.expectEqual(@as(u8, 191), c.g);
    try testing.expectEqual(@as(u8, 64), c.b);
    const purple = parse("Purple").?;
    try testing.expectEqual(@as(u8, 0x80), purple.r);
    try testing.expectEqual(@as(u8, 0x00), purple.g);
    try testing.expectEqual(@as(u8, 0x80), purple.b);
    try testing.expect(parse("transparent") == null);
    try testing.expect(parse("notacolor") == null);
}
