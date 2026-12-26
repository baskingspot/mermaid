//! architecture diagram placeholder; implemented by a separate change.
const std = @import("std");
const scene = @import("../scene.zig");
const Options = @import("../options.zig").Options;

pub fn renderScene(arena: std.mem.Allocator, text: []const u8, opts: Options) !scene.Scene {
    _ = arena;
    _ = text;
    _ = opts;
    return error.UnsupportedDiagram;
}
