//! Serializes a `scene.Scene` to deterministic SVG bytes.
//!
//! No allocator: every byte goes through the caller's `Io.Writer`. Numbers
//! are fixed-point with at most three decimal places, trailing zeros trimmed,
//! and never `-0`. Non-finite geometry fails with `error.InvalidGeometry`.
//! Attribute order is fixed so identical scenes always produce identical
//! bytes.

const std = @import("std");
const Io = std.Io;
const math = std.math;
const testing = std.testing;

const scene = @import("scene.zig");

pub const Error = Io.Writer.Error || error{InvalidGeometry};

/// Root group default; `scene.Text` carries its own `size`.
pub const default_font_size: f32 = 16.0;

/// Largest magnitude (`value * 1000`) that fits `i64` exactly and still has
/// sub-unit precision in an `f32`. Larger magnitudes are integral in `f32`, so
/// they print through the integer path with no fractional digits.
const max_scaled: f64 = 9_000_000_000_000_000.0;

pub fn write(s: *const scene.Scene, writer: *Io.Writer) Error!void {
    if (!s.view_box.isFinite()) return error.InvalidGeometry;
    if (s.view_box.w < 0 or s.view_box.h < 0) return error.InvalidGeometry;

    try writer.writeAll("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"");
    try writeNumber(writer, s.view_box.x);
    try writer.writeByte(' ');
    try writeNumber(writer, s.view_box.y);
    try writer.writeByte(' ');
    try writeNumber(writer, s.view_box.w);
    try writer.writeByte(' ');
    try writeNumber(writer, s.view_box.h);
    try writer.writeAll("\" width=\"");
    try writeNumber(writer, s.view_box.w);
    try writer.writeAll("\" height=\"");
    try writeNumber(writer, s.view_box.h);
    try writer.writeAll("\" role=\"graphics-document document\">");

    if (s.title) |title| {
        try writer.writeAll("<title>");
        try writeEscaped(writer, title);
        try writer.writeAll("</title>");
    }
    if (s.desc) |desc| {
        try writer.writeAll("<desc>");
        try writeEscaped(writer, desc);
        try writer.writeAll("</desc>");
    }
    if (s.background) |background| {
        try writer.writeAll("<rect x=\"");
        try writeNumber(writer, s.view_box.x);
        try writer.writeAll("\" y=\"");
        try writeNumber(writer, s.view_box.y);
        try writer.writeAll("\" width=\"");
        try writeNumber(writer, s.view_box.w);
        try writer.writeAll("\" height=\"");
        try writeNumber(writer, s.view_box.h);
        try writer.writeAll("\" fill=\"");
        try writeColor(writer, background);
        if (background.a != 1.0) {
            try writer.writeAll("\" fill-opacity=\"");
            try writeNumber(writer, background.a);
        }
        try writer.writeAll("\"/>");
    }

    try writer.writeAll("<g font-family=\"");
    try writeEscaped(writer, s.font_family);
    try writer.writeAll("\" font-size=\"");
    try writeNumber(writer, default_font_size);
    try writer.writeAll("\">");
    for (s.items) |*item| {
        try writeItem(writer, item);
    }
    try writer.writeAll("</g></svg>");
}

fn writeItem(writer: *Io.Writer, item: *const scene.Item) Error!void {
    switch (item.*) {
        .rect => |rect| try writeRect(writer, rect.rect, rect.radius, rect.paint),
        .ellipse => |ellipse| try writeEllipse(writer, ellipse.rect, ellipse.paint),
        .path => |path| try writePath(writer, path.ops, path.paint),
        .text => |text| try writeText(writer, text),
    }
}

fn writeRect(
    writer: *Io.Writer,
    rect: scene.Rect,
    radius: f32,
    paint: scene.Paint,
) Error!void {
    try writer.writeAll("<rect x=\"");
    try writeNumber(writer, rect.x);
    try writer.writeAll("\" y=\"");
    try writeNumber(writer, rect.y);
    try writer.writeAll("\" width=\"");
    try writeNumber(writer, rect.w);
    try writer.writeAll("\" height=\"");
    try writeNumber(writer, rect.h);
    if (radius > 0) {
        try writer.writeAll("\" rx=\"");
        try writeNumber(writer, radius);
    }
    try writePaint(writer, paint);
}

fn writeEllipse(writer: *Io.Writer, rect: scene.Rect, paint: scene.Paint) Error!void {
    try writer.writeAll("<ellipse cx=\"");
    try writeNumber(writer, rect.x + rect.w / 2.0);
    try writer.writeAll("\" cy=\"");
    try writeNumber(writer, rect.y + rect.h / 2.0);
    try writer.writeAll("\" rx=\"");
    try writeNumber(writer, rect.w / 2.0);
    try writer.writeAll("\" ry=\"");
    try writeNumber(writer, rect.h / 2.0);
    try writePaint(writer, paint);
}

fn writePath(writer: *Io.Writer, ops: []const scene.PathOp, paint: scene.Paint) Error!void {
    try writer.writeAll("<path d=\"");
    for (ops, 0..) |op, index| {
        if (index > 0) try writer.writeByte(' ');
        switch (op) {
            .move_to => |point| {
                try writer.writeAll("M ");
                try writePoint(writer, point);
            },
            .line_to => |point| {
                try writer.writeAll("L ");
                try writePoint(writer, point);
            },
            .quad_to => |quad| {
                try writer.writeAll("Q ");
                try writePoint(writer, quad.ctrl);
                try writer.writeByte(' ');
                try writePoint(writer, quad.to);
            },
            .cubic_to => |cubic| {
                try writer.writeAll("C ");
                try writePoint(writer, cubic.c1);
                try writer.writeByte(' ');
                try writePoint(writer, cubic.c2);
                try writer.writeByte(' ');
                try writePoint(writer, cubic.to);
            },
            .arc_to => |arc| {
                try writer.writeAll("A ");
                try writeNumber(writer, arc.rx);
                try writer.writeByte(' ');
                try writeNumber(writer, arc.ry);
                try writer.writeByte(' ');
                try writeNumber(writer, arc.x_rotation);
                try writer.writeByte(' ');
                try writer.writeByte(if (arc.large_arc) '1' else '0');
                try writer.writeByte(' ');
                try writer.writeByte(if (arc.sweep) '1' else '0');
                try writer.writeByte(' ');
                try writePoint(writer, arc.to);
            },
            .close => try writer.writeByte('Z'),
        }
    }
    try writePaint(writer, paint);
}

fn writePoint(writer: *Io.Writer, point: scene.Point) Error!void {
    try writeNumber(writer, point.x);
    try writer.writeByte(' ');
    try writeNumber(writer, point.y);
}

fn writeText(writer: *Io.Writer, text: scene.Text) Error!void {
    try writer.writeAll("<text x=\"");
    try writeNumber(writer, text.pos.x);
    try writer.writeAll("\" y=\"");
    try writeNumber(writer, text.pos.y);
    try writer.writeAll("\" font-size=\"");
    try writeNumber(writer, text.size);
    // SVG's default anchor is start and its default baseline is alphabetic;
    // those two are omitted. Our default baseline is middle, which maps to
    // `central` (the em box center, what usvg and browsers center on).
    if (text.anchor != .start) {
        try writer.writeAll("\" text-anchor=\"");
        try writer.writeAll(@tagName(text.anchor));
    }
    if (text.baseline != .alphabetic) {
        try writer.writeAll("\" dominant-baseline=\"");
        try writer.writeAll(baselineName(text.baseline));
    }
    try writer.writeAll("\" fill=\"");
    try writeColor(writer, text.color);
    if (text.color.a != 1.0) {
        try writer.writeAll("\" fill-opacity=\"");
        try writeNumber(writer, text.color.a);
    }
    if (text.weight == .bold) {
        try writer.writeAll("\" font-weight=\"bold");
    }
    try writer.writeAll("\">");
    try writeEscaped(writer, text.text);
    try writer.writeAll("</text>");
}

fn baselineName(baseline: scene.TextBaseline) []const u8 {
    return switch (baseline) {
        .alphabetic => "alphabetic",
        .middle => "central",
        .top => "hanging",
        .bottom => "text-after-edge",
    };
}

/// Writes the paint attributes and closes the element: callers leave the last
/// geometry attribute's quote open, and this writes `" fill=..."/>`.
fn writePaint(writer: *Io.Writer, paint: scene.Paint) Error!void {
    try writer.writeAll("\" fill=\"");
    if (paint.fill) |fill| {
        try writeColor(writer, fill);
        if (fill.a != 1.0) {
            try writer.writeAll("\" fill-opacity=\"");
            try writeNumber(writer, fill.a);
        }
    } else {
        try writer.writeAll("none");
    }
    if (paint.stroke) |stroke| {
        try writer.writeAll("\" stroke=\"");
        try writeColor(writer, stroke);
        if (stroke.a != 1.0) {
            try writer.writeAll("\" stroke-opacity=\"");
            try writeNumber(writer, stroke.a);
        }
        try writer.writeAll("\" stroke-width=\"");
        try writeNumber(writer, paint.stroke_width);
    }
    if (paint.opacity != 1.0) {
        try writer.writeAll("\" opacity=\"");
        try writeNumber(writer, paint.opacity);
    }
    if (paint.dash.len > 0) {
        try writer.writeAll("\" stroke-dasharray=\"");
        for (paint.dash, 0..) |value, index| {
            if (index > 0) try writer.writeByte(' ');
            try writeNumber(writer, value);
        }
    }
    if (paint.line_cap != .butt) {
        try writer.writeAll("\" stroke-linecap=\"");
        try writer.writeAll(@tagName(paint.line_cap));
    }
    if (paint.line_join != .miter) {
        try writer.writeAll("\" stroke-linejoin=\"");
        try writer.writeAll(@tagName(paint.line_join));
    }
    try writer.writeAll("\"/>");
}

fn writeColor(writer: *Io.Writer, color: scene.Color) Error!void {
    const digits = "0123456789abcdef";
    const hex: [7]u8 = .{
        '#',
        digits[color.r >> 4],
        digits[color.r & 0x0f],
        digits[color.g >> 4],
        digits[color.g & 0x0f],
        digits[color.b >> 4],
        digits[color.b & 0x0f],
    };
    try writer.writeAll(&hex);
}

/// Escapes the five XML specials. Scene text is assumed valid UTF-8; every
/// other byte passes through untouched.
pub fn writeEscaped(writer: *Io.Writer, bytes: []const u8) Error!void {
    var start: usize = 0;
    for (bytes, 0..) |byte, index| {
        const replacement: []const u8 = switch (byte) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            '\'' => "&apos;",
            else => continue,
        };
        if (index > start) try writer.writeAll(bytes[start..index]);
        try writer.writeAll(replacement);
        start = index + 1;
    }
    if (start < bytes.len) try writer.writeAll(bytes[start..]);
}

/// Formats a coordinate with at most three decimal places. Ties round away
/// from zero like `@round`. NaN and infinities are geometry errors.
pub fn writeNumber(writer: *Io.Writer, value: f32) Error!void {
    if (!math.isFinite(value)) return error.InvalidGeometry;
    const v: f64 = value;
    if (v == 0) {
        try writer.writeByte('0');
        return;
    }
    // Rounding in f64 cannot overflow for any finite f32.
    const rounded = @round(v * 1000.0);
    if (@abs(rounded) <= max_scaled) {
        const scaled: i64 = @intFromFloat(rounded);
        try writeScaled(writer, scaled);
        return;
    }
    // Above max_scaled an f32 has no fractional part; print it as a decimal
    // integer without scientific notation.
    try writer.print("{d}", .{value});
}

fn writeScaled(writer: *Io.Writer, scaled: i64) Error!void {
    if (scaled == 0) {
        try writer.writeByte('0');
        return;
    }
    const negative = scaled < 0;
    const magnitude: u64 = @intCast(if (negative) -scaled else scaled);
    const whole = magnitude / 1000;
    const frac: u32 = @intCast(magnitude % 1000);
    if (negative) try writer.writeByte('-');
    try writeDecimal(writer, whole);
    if (frac == 0) return;
    const digits: [3]u8 = .{
        '0' + @as(u8, @intCast(frac / 100)),
        '0' + @as(u8, @intCast((frac / 10) % 10)),
        '0' + @as(u8, @intCast(frac % 10)),
    };
    const end: usize = if (frac % 10 != 0) 3 else if (frac % 100 != 0) 2 else 1;
    try writer.writeByte('.');
    try writer.writeAll(digits[0..end]);
}

fn writeDecimal(writer: *Io.Writer, value: u64) Error!void {
    var digits: [20]u8 = undefined;
    var index: usize = digits.len;
    var n = value;
    while (true) {
        index -= 1;
        digits[index] = '0' + @as(u8, @intCast(n % 10));
        n /= 10;
        if (n == 0) break;
    }
    try writer.writeAll(digits[index..]);
}

fn render(s: *const scene.Scene, buffer: []u8) ![]const u8 {
    var writer: Io.Writer = .fixed(buffer);
    try write(s, &writer);
    return writer.buffered();
}

fn numberText(value: f32, buffer: []u8) ![]const u8 {
    var writer: Io.Writer = .fixed(buffer);
    try writeNumber(&writer, value);
    return writer.buffered();
}

test "number formatting" {
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("0", try numberText(0, &buffer));
    try testing.expectEqualStrings("0", try numberText(-0.0, &buffer));
    try testing.expectEqualStrings("100", try numberText(100, &buffer));
    try testing.expectEqualStrings("1.5", try numberText(1.5, &buffer));
    try testing.expectEqualStrings("0.001", try numberText(0.001, &buffer));
    try testing.expectEqualStrings("123.457", try numberText(123.4567, &buffer));
    try testing.expectEqualStrings("-2.5", try numberText(-2.5, &buffer));
    try testing.expectEqualStrings("0", try numberText(0.0004, &buffer));
    try testing.expectEqualStrings("0", try numberText(-0.0004, &buffer));
    try testing.expectEqualStrings("0.25", try numberText(0.25, &buffer));
    try testing.expectEqualStrings("0.005", try numberText(0.005, &buffer));
    try testing.expectEqualStrings("2", try numberText(1.9999, &buffer));
    try testing.expectEqualStrings("-12.346", try numberText(-12.3456, &buffer));
    try testing.expectEqualStrings("42.688", try numberText(42.688, &buffer));
    try testing.expectEqualStrings(
        "100000000000000000000",
        try numberText(1e20, &buffer),
    );
    try testing.expectError(error.InvalidGeometry, numberText(math.nan(f32), &buffer));
    try testing.expectError(error.InvalidGeometry, numberText(math.inf(f32), &buffer));
    try testing.expectError(error.InvalidGeometry, numberText(-math.inf(f32), &buffer));
}

test "XML escaping" {
    var buffer: [128]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    try writeEscaped(&writer, "a & b < c > d \" e ' f");
    try testing.expectEqualStrings(
        "a &amp; b &lt; c &gt; d &quot; e &apos; f",
        writer.buffered(),
    );
    var plain: Io.Writer = .fixed(&buffer);
    try writeEscaped(&plain, "plain ünïcode 日本語");
    try testing.expectEqualStrings("plain ünïcode 日本語", plain.buffered());
}

test "minimal scene" {
    const s: scene.Scene = .{
        .view_box = .{ .x = 0, .y = 0, .w = 100, .h = 50 },
        .items = &.{},
        .background = null,
        .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
        .title = null,
        .desc = null,
    };
    var buffer: [1024]u8 = undefined;
    const svg = try render(&s, &buffer);
    try testing.expectEqualStrings(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 100 50\" " ++
            "width=\"100\" height=\"50\" role=\"graphics-document document\">" ++
            "<g font-family=\"&quot;trebuchet ms&quot;, verdana, arial, sans-serif\" " ++
            "font-size=\"16\"></g></svg>",
        svg,
    );
}

test "root title, desc, background, and negative viewBox origin" {
    const s: scene.Scene = .{
        .view_box = .{ .x = -50, .y = -10, .w = 450, .h = 259 },
        .background = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF, .a = 1.0 },
        .title = "A & B <c>",
        .desc = "it's \"quoted\"",
        .items = &.{},
        .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
    };
    var buffer: [1024]u8 = undefined;
    const svg = try render(&s, &buffer);
    try testing.expectStringStartsWith(
        svg,
        "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"-50 -10 450 259\" " ++
            "width=\"450\" height=\"259\" role=\"graphics-document document\">",
    );
    try testing.expect(std.mem.find(u8, svg, "<title>A &amp; B &lt;c&gt;</title>") != null);
    try testing.expect(std.mem.find(
        u8,
        svg,
        "<desc>it&apos;s &quot;quoted&quot;</desc>",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        svg,
        "<rect x=\"-50\" y=\"-10\" width=\"450\" height=\"259\" fill=\"#ffffff\"/>",
    ) != null);
}

test "background alpha emits fill-opacity" {
    const s: scene.Scene = .{
        .view_box = .{ .x = 0, .y = 0, .w = 10, .h = 10 },
        .background = .{ .r = 0xE8, .g = 0xE8, .b = 0xE8, .a = 0.5 },
        .items = &.{},
        .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
        .title = null,
        .desc = null,
    };
    var buffer: [512]u8 = undefined;
    const svg = try render(&s, &buffer);
    try testing.expect(std.mem.find(
        u8,
        svg,
        "fill=\"#e8e8e8\" fill-opacity=\"0.5\"/>",
    ) != null);
}

test "rect with radius and paint attributes" {
    const s: scene.Scene = .{
        .view_box = .{ .x = 0, .y = 0, .w = 100, .h = 100 },
        .items = &.{.{
            .rect = .{
                .rect = .{ .x = 10, .y = 20, .w = 30, .h = 40 },
                .radius = 5,
                .paint = .{
                    .fill = .{ .r = 0xEC, .g = 0xEC, .b = 0xFF, .a = 1.0 },
                    .stroke = .{ .r = 0x93, .g = 0x70, .b = 0xDB, .a = 0.75 },
                    .stroke_width = 2.5,
                    .dash = &.{ 3, 2 },
                    .opacity = 0.5,
                    .line_cap = .round,
                    .line_join = .bevel,
                },
            },
        }},
        .background = null,
        .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
        .title = null,
        .desc = null,
    };
    var buffer: [1024]u8 = undefined;
    const svg = try render(&s, &buffer);
    try testing.expect(std.mem.find(
        u8,
        svg,
        "<rect x=\"10\" y=\"20\" width=\"30\" height=\"40\" rx=\"5\" fill=\"#ececff\" " ++
            "stroke=\"#9370db\" stroke-opacity=\"0.75\" stroke-width=\"2.5\" " ++
            "opacity=\"0.5\" stroke-dasharray=\"3 2\" stroke-linecap=\"round\" " ++
            "stroke-linejoin=\"bevel\"/>",
    ) != null);
}

test "rect without radius or paint defaults" {
    const s: scene.Scene = .{
        .view_box = .{ .x = 0, .y = 0, .w = 100, .h = 100 },
        .items = &.{.{
            .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 } },
        }},
        .background = null,
        .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
        .title = null,
        .desc = null,
    };
    var buffer: [512]u8 = undefined;
    const svg = try render(&s, &buffer);
    try testing.expect(std.mem.find(
        u8,
        svg,
        "<rect x=\"0\" y=\"0\" width=\"10\" height=\"10\" fill=\"none\"/>",
    ) != null);
}

test "ellipse is inscribed in its rect" {
    const s: scene.Scene = .{
        .view_box = .{ .x = 0, .y = 0, .w = 100, .h = 100 },
        .items = &.{.{
            .ellipse = .{
                .rect = .{ .x = 10, .y = 20, .w = 40, .h = 20 },
                .paint = .{
                    .fill = .{ .r = 0x11, .g = 0x22, .b = 0x33, .a = 1.0 },
                    .stroke = .{ .r = 0x44, .g = 0x55, .b = 0x66, .a = 1.0 },
                },
            },
        }},
        .background = null,
        .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
        .title = null,
        .desc = null,
    };
    var buffer: [512]u8 = undefined;
    const svg = try render(&s, &buffer);
    try testing.expect(std.mem.find(
        u8,
        svg,
        "<ellipse cx=\"30\" cy=\"30\" rx=\"20\" ry=\"10\" fill=\"#112233\" " ++
            "stroke=\"#445566\" stroke-width=\"1\"/>",
    ) != null);
}

test "path emits every op" {
    const s: scene.Scene = .{
        .view_box = .{ .x = 0, .y = 0, .w = 100, .h = 100 },
        .items = &.{.{
            .path = .{
                .ops = &.{
                    .{ .move_to = .{ .x = 0, .y = -10 } },
                    .{ .line_to = .{ .x = 10.5, .y = 3 } },
                    .{ .quad_to = .{ .ctrl = .{ .x = 1, .y = 2 }, .to = .{ .x = 3, .y = 4 } } },
                    .{ .cubic_to = .{
                        .c1 = .{ .x = 1, .y = 2 },
                        .c2 = .{ .x = 3, .y = 4 },
                        .to = .{ .x = 5, .y = 6 },
                    } },
                    .{ .arc_to = .{
                        .rx = 5,
                        .ry = 5,
                        .x_rotation = 0,
                        .large_arc = true,
                        .sweep = false,
                        .to = .{ .x = 10, .y = 10 },
                    } },
                    .{ .arc_to = .{
                        .rx = 5,
                        .ry = 6,
                        .x_rotation = 30,
                        .large_arc = false,
                        .sweep = true,
                        .to = .{ .x = 20, .y = 30 },
                    } },
                    .close,
                },
                .paint = .{
                    .fill = .{ .r = 0xEC, .g = 0xEC, .b = 0xFF, .a = 1.0 },
                    .stroke = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF, .a = 1.0 },
                },
            },
        }},
        .background = null,
        .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
        .title = null,
        .desc = null,
    };
    var buffer: [1024]u8 = undefined;
    const svg = try render(&s, &buffer);
    try testing.expect(std.mem.find(
        u8,
        svg,
        "<path d=\"M 0 -10 L 10.5 3 Q 1 2 3 4 C 1 2 3 4 5 6 " ++
            "A 5 5 0 1 0 10 10 A 5 6 30 0 1 20 30 Z\" " ++
            "fill=\"#ececff\" stroke=\"#ffffff\" stroke-width=\"1\"/>",
    ) != null);
}

test "text defaults and escaping" {
    const s: scene.Scene = .{
        .view_box = .{ .x = 0, .y = 0, .w = 100, .h = 100 },
        .items = &.{.{
            .text = .{
                .pos = .{ .x = 50, .y = 20 },
                .text = "a & b <c>",
            },
        }},
        .background = null,
        .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
        .title = null,
        .desc = null,
    };
    var buffer: [512]u8 = undefined;
    const svg = try render(&s, &buffer);
    try testing.expect(std.mem.find(
        u8,
        svg,
        "<text x=\"50\" y=\"20\" font-size=\"16\" text-anchor=\"middle\" " ++
            "dominant-baseline=\"central\" fill=\"#333333\">a &amp; b &lt;c&gt;</text>",
    ) != null);
}

test "text anchor, baseline, weight, and alpha" {
    const s: scene.Scene = .{
        .view_box = .{ .x = 0, .y = 0, .w = 100, .h = 100 },
        .items = &.{
            .{ .text = .{
                .pos = .{ .x = 0, .y = 10 },
                .text = "start",
                .anchor = .start,
                .baseline = .alphabetic,
                .size = 12,
                .color = .{ .r = 0x00, .g = 0x00, .b = 0x00, .a = 0.25 },
            } },
            .{ .text = .{
                .pos = .{ .x = 100, .y = 20 },
                .text = "end",
                .anchor = .end,
                .baseline = .top,
                .weight = .bold,
                .color = .{ .r = 0xAB, .g = 0xCD, .b = 0xEF, .a = 1.0 },
            } },
            .{ .text = .{
                .pos = .{ .x = 5, .y = 30 },
                .text = "bottom",
                .anchor = .middle,
                .baseline = .bottom,
            } },
        },
        .background = null,
        .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
        .title = null,
        .desc = null,
    };
    var buffer: [1024]u8 = undefined;
    const svg = try render(&s, &buffer);
    try testing.expect(std.mem.find(
        u8,
        svg,
        "<text x=\"0\" y=\"10\" font-size=\"12\" fill=\"#000000\" " ++
            "fill-opacity=\"0.25\">start</text>",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        svg,
        "<text x=\"100\" y=\"20\" font-size=\"16\" text-anchor=\"end\" " ++
            "dominant-baseline=\"hanging\" fill=\"#abcdef\" font-weight=\"bold\">end</text>",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        svg,
        "<text x=\"5\" y=\"30\" font-size=\"16\" text-anchor=\"middle\" " ++
            "dominant-baseline=\"text-after-edge\" fill=\"#333333\">bottom</text>",
    ) != null);
}

test "invalid geometry errors" {
    var buffer: [512]u8 = undefined;
    const bad_view: scene.Scene = .{
        .view_box = .{ .x = 0, .y = 0, .w = math.nan(f32), .h = 10 },
        .items = &.{},
        .background = null,
        .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
        .title = null,
        .desc = null,
    };
    try testing.expectError(error.InvalidGeometry, render(&bad_view, &buffer));
    const negative_view: scene.Scene = .{
        .view_box = .{ .x = 0, .y = 0, .w = -1, .h = 10 },
        .items = &.{},
        .background = null,
        .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
        .title = null,
        .desc = null,
    };
    try testing.expectError(error.InvalidGeometry, render(&negative_view, &buffer));
    const bad_item: scene.Scene = .{
        .view_box = .{ .x = 0, .y = 0, .w = 10, .h = 10 },
        .items = &.{.{
            .rect = .{ .rect = .{ .x = 0, .y = 0, .w = math.inf(f32), .h = 1 } },
        }},
        .background = null,
        .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
        .title = null,
        .desc = null,
    };
    try testing.expectError(error.InvalidGeometry, render(&bad_item, &buffer));
}

test "deterministic bytes" {
    const ops = [_]scene.PathOp{
        .{ .move_to = .{ .x = 0, .y = 0 } },
        .{ .line_to = .{ .x = 10, .y = 10 } },
        .close,
    };
    const s: scene.Scene = .{
        .view_box = .{ .x = 0, .y = 0, .w = 200, .h = 100 },
        .background = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF, .a = 1.0 },
        .items = &.{
            .{ .rect = .{ .rect = .{ .x = 1, .y = 2, .w = 3, .h = 4 }, .paint = .{
                .fill = .{ .r = 1, .g = 2, .b = 3, .a = 1.0 },
            } } },
            .{ .ellipse = .{ .rect = .{ .x = 5, .y = 6, .w = 7, .h = 8 } } },
            .{ .path = .{
                .ops = &ops,
                .paint = .{
                    .stroke = .{ .r = 0x33, .g = 0x33, .b = 0x33, .a = 1.0 },
                    .dash = &.{2},
                },
            } },
            .{ .text = .{ .pos = .{ .x = 10, .y = 20 }, .text = "hello" } },
        },
        .title = "t",
        .desc = "d",
        .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
    };
    var first: [2048]u8 = undefined;
    var second: [2048]u8 = undefined;
    const a = try render(&s, &first);
    const b = try render(&s, &second);
    try testing.expectEqualStrings(a, b);
}
