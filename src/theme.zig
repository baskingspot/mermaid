//! Mermaid's default theme as a value struct.
//!
//! Palette values follow `mermaid@12.1.0` (`packages/mermaid/src/themes/
//! theme-default.js` and `theme-base.js`) at commit
//! `21f72f07ea22c0af48a3149c550654e80d8e40cb`. Measurements are CSS pixels at
//! the default 16 px font size. No allocator; every field is a value.

const std = @import("std");
const testing = std.testing;

const scene = @import("scene.zig");
const Color = scene.Color;

fn hex(rgb: u24) Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
        .a = 1.0,
    };
}

// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Theme = struct {
    background: Color = hex(0xFFFFFF),
    /// When false, `Scene.background` is null and the root background
    /// rectangle is omitted. `background` still paints cutouts and gaps.
    show_background: bool = true,
    primary_color: Color = hex(0xECECFF),
    primary_border: Color = hex(0x9370DB),
    primary_text: Color = hex(0x333333),
    secondary_color: Color = hex(0xFFFFDE),
    secondary_border: Color = hex(0xAAAA33),
    /// `tertiaryColor = adjust(primaryColor, { h: -160 })` from `theme-base.js`:
    /// #ECECFF is hsl(240, 100%, 96.27%), so hsl(80, 100%, 96.27%) = #F9FFEC.
    tertiary: Color = hex(0xF9FFEC),
    line_color: Color = hex(0x333333),
    text_color: Color = hex(0x333333),
    /// `rgba(232, 232, 232, 0.5)`; the SVG style block uses the 50% `labelBkg`.
    label_background: Color = .{ .r = 0xE8, .g = 0xE8, .b = 0xE8, .a = 0.5 },
    note_bkg: Color = hex(0xFFF5AD),
    note_border: Color = hex(0xAAAA33),
    actor_bkg: Color = hex(0xECECFF),
    actor_border: Color = hex(0x9370DB),
    actor_text: Color = hex(0x000000),
    actor_line: Color = hex(0x9370DB),
    activation_bkg: Color = hex(0xF4F4F4),
    activation_border: Color = hex(0x666666),
    sequence_number_color: Color = hex(0xFFFFFF),
    alt_background: Color = hex(0xF0F0F0),
    state_start: Color = hex(0x333333),
    state_end: Color = hex(0x9370DB),
    @"error": Color = hex(0x552222),

    font_family: []const u8 = "\"trebuchet ms\", verdana, arial, sans-serif",
    font_size: f32 = 16,
    radius: f32 = 5,
    stroke_width: f32 = 1.0,
    diagram_padding: f32 = 8,
    node_spacing: f32 = 50,
    rank_spacing: f32 = 50,
    actor_margin: f32 = 50,
    actor_width: f32 = 150,
    actor_height: f32 = 65,
    message_margin: f32 = 35,
    note_margin: f32 = 10,
    wrapping_width: f32 = 120,
    label_line_height: f32 = 1.5,

    pub const default: Theme = .{};

    pub fn sceneBackground(self: Theme) ?Color {
        return if (self.show_background) self.background else null;
    }
};

pub const default: Theme = .{};

test "default theme values match Mermaid 12.1.0" {
    const t = default;
    try testing.expectEqual(@as(u8, 0xEC), t.primary_color.r);
    try testing.expectEqual(@as(u8, 0xFF), t.primary_color.b);
    try testing.expectEqual(@as(u8, 0x93), t.primary_border.r);
    try testing.expectEqual(@as(u8, 0xDB), t.primary_border.b);
    try testing.expectEqual(@as(u8, 0xFF), t.background.r);
    try testing.expect(t.show_background);
    try testing.expectEqual(t.background, t.sceneBackground().?);
    var transparent = t;
    transparent.show_background = false;
    try testing.expect(transparent.sceneBackground() == null);
    try testing.expectEqual(@as(u8, 0xDE), t.secondary_color.b);
    try testing.expectEqual(@as(u8, 0x33), t.secondary_border.b);
    try testing.expectEqual(@as(u8, 0xF9), t.tertiary.r);
    try testing.expectEqual(@as(u8, 0xEC), t.tertiary.b);
    try testing.expectEqual(@as(f32, 0.5), t.label_background.a);
    try testing.expectEqual(@as(u8, 0xAD), t.note_bkg.b);
    try testing.expectEqual(@as(u8, 0x00), t.actor_text.r);
    try testing.expectEqual(@as(u8, 0x66), t.activation_border.r);
    try testing.expectEqual(@as(u8, 0x55), t.@"error".r);
    try testing.expectEqual(@as(u8, 0x22), t.@"error".g);
    try testing.expectEqualStrings(
        "\"trebuchet ms\", verdana, arial, sans-serif",
        t.font_family,
    );
    try testing.expectEqual(@as(f32, 16), t.font_size);
    try testing.expectEqual(@as(f32, 5), t.radius);
    try testing.expectEqual(@as(f32, 8), t.diagram_padding);
    try testing.expectEqual(@as(f32, 120), t.wrapping_width);
    try testing.expectEqual(@as(f32, 1.5), t.label_line_height);
}
