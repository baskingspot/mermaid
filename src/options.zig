//! Rendering options: text measurement, theme, and hard limits.
//!
//! `Options` is a plain value struct passed by copy to every render entry
//! point; it owns no memory.

const std = @import("std");

const text = @import("text.zig");
const theme = @import("theme.zig");

pub const Limits = struct {
    /// Pele's source cap: inputs larger than this are rejected before parsing.
    max_source_bytes: usize = 50_000,
    /// Output cap enforced by the SVG writer path.
    max_output_bytes: usize = 4_000_000,
    max_edges: usize = 5000,
};

pub const Options = struct {
    measurer: text.TextMeasurer = .{},
    theme: theme.Theme = .{},
    limits: Limits = .{},
};

test "defaults" {
    const opts: Options = .{};
    try std.testing.expectEqual(@as(usize, 50_000), opts.limits.max_source_bytes);
    try std.testing.expectEqual(@as(usize, 4_000_000), opts.limits.max_output_bytes);
    try std.testing.expectEqual(@as(usize, 5000), opts.limits.max_edges);
    try std.testing.expectEqual(@as(f32, 16), opts.theme.font_size);
    try std.testing.expectEqual(@as(f32, 61.344), opts.measurer.width("Decision", 16, .{}));
}
