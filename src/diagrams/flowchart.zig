//! Flowchart renderer stub.
//!
//! Worker C owns `diagrams/flowchart/` (model and parser). This stub keeps
//! `render.zig`'s dispatch total and reports `error.UnsupportedDiagram` until
//! the flowchart layout is wired.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Options = @import("../options.zig").Options;
const scene = @import("../scene.zig");

pub fn renderScene(
    arena: Allocator,
    text: []const u8,
    opts: Options,
) !scene.Scene {
    _ = arena;
    _ = text;
    _ = opts;
    return error.UnsupportedDiagram;
}

test "stub returns UnsupportedDiagram" {
    try std.testing.expectError(
        error.UnsupportedDiagram,
        renderScene(std.testing.allocator, "flowchart LR\nA --> B\n", .{}),
    );
}
