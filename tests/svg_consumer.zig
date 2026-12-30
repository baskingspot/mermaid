//! Consumer check for the pinned baskingspot/svg renderer and font.
//!
//! This runs in `just ci` against the released svg, raster, text, and font
//! packages. The check pins the svg release in build.zig.zon and proves
//! mermaid's emitted SVG parses without unsupported features and draws ink
//! through svg's caller-font path with the same controlled DejaVu face the
//! resvg oracle uses.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

const mermaid = @import("mermaid");
const svg = @import("svg");

const FontContext = struct {
    face: svg.Document.Fonts.Face,
};

fn selectFont(
    context: ?*anyopaque,
    _: mem.Allocator,
    _: *const svg.Document.Fonts.Request,
) mem.Allocator.Error!?svg.Document.Fonts.Face {
    const ctx: *const FontContext = @ptrCast(@alignCast(context.?));
    return ctx.face;
}

test "svg consumer: every official output parses and paints with pinned svg+font" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const font_path = testing.environ.getPosix("MERMAID_TEST_FONT") orelse {
        print("MERMAID_TEST_FONT is not set; run inside the dev shell\n", .{});
        return error.TestUnexpectedResult;
    };
    const font_bytes = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        font_path,
        arena,
        .limited(32 << 20),
    );
    var ctx: FontContext = .{ .face = .{ .bytes = font_bytes } };
    const fonts: svg.Document.Fonts = .{ .context = &ctx, .select = selectFont };

    const manifest = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/manifest.json",
        arena,
        .limited(1 << 20),
    );
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, manifest, .{});
    const renders = root.object.get("official_renders") orelse return error.InvalidFixture;
    const diagrams = renders.object.get("diagrams") orelse return error.InvalidFixture;

    var checked: usize = 0;
    for (diagrams.array.items) |entry| {
        const name = entry.string;
        const reference_path = try arena.print("corpus/official/{s}_official.svg", .{name});
        const reference = try Io.Dir.cwd().readFileAlloc(
            testing.io,
            reference_path,
            arena,
            .limited(8 << 20),
        );
        // Skip Mermaid error pages: they are not rendered diagrams.
        if (mem.find(u8, reference, "aria-roledescription=\"error\"") != null) continue;
        const source_path = try arena.print("corpus/official/{s}.mmd", .{name});
        const source = try Io.Dir.cwd().readFileAlloc(
            testing.io,
            source_path,
            arena,
            .limited(1 << 20),
        );
        const rendered = mermaid.render(gpa, source, .{}) catch |err| {
            print("svg consumer {s}: render failed: {s}\n", .{ name, @errorName(err) });
            return err;
        };
        defer gpa.free(rendered);

        {
            var document: svg.Document = svg.Document.parse(gpa, rendered, .{
                .fonts = fonts,
            }) catch |err| {
                print("svg consumer {s}: parse failed: {s}\n", .{ name, @errorName(err) });
                return err;
            };
            defer document.deinit(gpa);
            if (document.unsupported.count() != 0) {
                print("svg consumer {s}: unsupported features {any}\n", .{
                    name, document.unsupported,
                });
                return error.UnsupportedFeature;
            }

            const max_side: f32 = 640;
            const longest = @max(document.width, document.height);
            const scale: f32 = if (longest > max_side) max_side / longest else 1;
            const width: usize = @max(
                1,
                @as(usize, @intFromFloat(@round(document.width * scale))),
            );
            const height: usize = @max(
                1,
                @as(usize, @intFromFloat(@round(document.height * scale))),
            );
            const pixels = try gpa.alloc(u8, width * height * 4);
            defer gpa.free(pixels);
            try document.render(gpa, .{
                .pixels = pixels,
                .width = width,
                .height = height,
                .format = .rgba8,
            });
            // The white background is opaque; any other pixel is painted ink.
            var ink: usize = 0;
            for (0..width * height) |i| {
                const px = pixels[i * 4 ..][0..4];
                if (px[0] != 0xFF or px[1] != 0xFF or px[2] != 0xFF) ink += 1;
            }
            if (ink == 0) {
                print("svg consumer {s}: rendered no ink at {d}x{d}\n", .{
                    name, width, height,
                });
                return error.BlankRender;
            }
        }
        checked += 1;
    }
    try testing.expectEqual(@as(usize, 75), checked);
    print("svg consumer: {d} official files parsed and painted by pinned svg\n", .{checked});
}

test "svg consumer: transparent custom theme output has no unsupported features" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const font_path = testing.environ.getPosix("MERMAID_TEST_FONT") orelse {
        print("MERMAID_TEST_FONT is not set; run inside the dev shell\n", .{});
        return error.TestUnexpectedResult;
    };
    const font_bytes = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        font_path,
        arena,
        .limited(32 << 20),
    );
    var font_ctx: FontContext = .{ .face = .{ .bytes = font_bytes } };
    const fonts: svg.Document.Fonts = .{ .context = &font_ctx, .select = selectFont };

    var th = mermaid.theme.Theme.default;
    th.show_background = false;
    th.background = .{ .r = 0x1D, .g = 0x1F, .b = 0x21, .a = 1.0 };
    th.primary_color = .{ .r = 0x1F, .g = 0x20, .b = 0x20, .a = 1.0 };
    th.primary_border = .{ .r = 0xCC, .g = 0xCC, .b = 0xCC, .a = 1.0 };
    th.primary_text = .{ .r = 0xCC, .g = 0xCC, .b = 0xCC, .a = 1.0 };
    th.line_color = .{ .r = 0xCC, .g = 0xCC, .b = 0xCC, .a = 1.0 };
    th.text_color = .{ .r = 0xCC, .g = 0xCC, .b = 0xCC, .a = 1.0 };

    const source = "flowchart LR\n  A[Read] --> B[Detect]\n  B --> C[Layout]\n";
    const rendered = try mermaid.render(gpa, source, .{ .theme = th });
    defer gpa.free(rendered);
    try testing.expect(mem.find(u8, rendered, "fill=\"#ffffff\"") == null);
    try testing.expectStringStartsWith(rendered, "<svg ");

    var document: svg.Document = try .parse(gpa, rendered, .{ .fonts = fonts });
    defer document.deinit(gpa);
    if (document.unsupported.count() != 0) {
        print("svg consumer transparent theme: unsupported features {any}\n", .{
            document.unsupported,
        });
        return error.UnsupportedFeature;
    }
    try testing.expect(document.width > 0 and document.height > 0);
}
