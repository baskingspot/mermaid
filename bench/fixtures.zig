//! Fixture loading shared by the benchmark rows. Everything here runs in
//! benchmark setup (before the first `b.loop()`), so I/O and parsing of the
//! JSON files stay outside the timed window. Fixtures are read from the
//! repository root; a missing file prints the path and fails the row.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const mermaid = @import("mermaid");
const testingx = @import("testingx");

/// Fixed writer capacity for every render/write row. The largest docs
/// example, the ten official charts, and the 500-node flowchart all fit;
/// overflow fails the row instead of silently truncating.
pub const render_buffer_bytes: usize = 1 << 20;

const fixture_limit: usize = 4 << 20;

pub fn readFile(b: *testingx.B, arena: Allocator, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(b.io, path, arena, .limited(fixture_limit)) catch |err| {
        std.debug.print("bench: cannot read fixture {s}: {s}\n", .{ path, @errorName(err) });
        return err;
    };
}

/// Reads `corpus/official/<name>.mmd`.
pub fn loadOfficial(b: *testingx.B, arena: Allocator, name: []const u8) ![]const u8 {
    var path_buf: [128]u8 = undefined;
    const path = try mem.print(&path_buf, "corpus/official/{s}.mmd", .{name});
    return readFile(b, arena, path);
}

/// Reads `corpus/mermaid-12.1.0/docs/<name>-docs.json` and returns its
/// example sources. The strings borrow the JSON buffer in `arena`.
pub fn loadDocs(b: *testingx.B, arena: Allocator, name: []const u8) ![]const []const u8 {
    var path_buf: [160]u8 = undefined;
    const path = try mem.print(&path_buf, "corpus/mermaid-12.1.0/docs/{s}-docs.json", .{name});
    const bytes = try readFile(b, arena, path);
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| {
        std.debug.print("bench: invalid docs JSON {s}: {s}\n", .{ path, @errorName(err) });
        return err;
    };
    const array = switch (parsed) {
        .array => |a| a,
        else => {
            std.debug.print("bench: docs JSON {s} is not an array\n", .{path});
            return error.InvalidFixture;
        },
    };
    const examples = try arena.alloc([]const u8, array.items.len);
    for (array.items, 0..) |value, i| {
        examples[i] = switch (value) {
            .string => |s| s,
            else => {
                std.debug.print("bench: docs JSON {s} entry {d} is not a string\n", .{ path, i });
                return error.InvalidFixture;
            },
        };
    }
    return examples;
}

/// True for a module that is still a placeholder. Widened to `anyerror` so
/// the check compiles whether or not the current module set names the error.
pub fn isUnsupported(err: anyerror) bool {
    return err == error.UnsupportedDiagram;
}

/// Renders `source` once in setup to decide whether a row can run.
/// `error.UnsupportedDiagram` means the module is still a stub, so the row
/// skips cleanly; every other error is a real failure and is reported with
/// the row's fixture label.
pub fn probeRenderable(
    arena: Allocator,
    buffer: []u8,
    label: []const u8,
    source: []const u8,
) !bool {
    var writer: Io.Writer = .fixed(buffer);
    const result = mermaid.renderTo(arena, &writer, source, .{});
    result catch |err| {
        if (isUnsupported(err)) return false;
        std.debug.print(
            "bench: {s}: render failed during setup: {s}\n",
            .{ label, @errorName(err) },
        );
        return err;
    };
    return true;
}
