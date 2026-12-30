//! Examples for the guide, compiled as a consumer of the mermaid package.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const mermaid = @import("mermaid");

const pipeline_source =
    "flowchart LR\n" ++
    "  A[Read] --> B[Detect]\n" ++
    "  B --> C[Layout]\n" ++
    "  C --> D[Write]\n";

test "render a diagram" {
    const bytes = try mermaid.render(testing.allocator, pipeline_source, .{});
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "<svg "));
    try testing.expect(std.mem.find(u8, bytes, ">Read</text>") != null);
    try testing.expect(std.mem.find(u8, bytes, ">Write</text>") != null);
}

test "write to a writer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try mermaid.renderTo(arena_state.allocator(), &out.writer, pipeline_source, .{});
    const bytes = out.written();
    try testing.expect(std.mem.startsWith(u8, bytes, "<svg "));
    try testing.expect(std.mem.endsWith(u8, bytes, "</svg>"));

    const owned = try mermaid.render(testing.allocator, pipeline_source, .{});
    defer testing.allocator.free(owned);
    try testing.expectEqualStrings(owned, out.written());
}

test "set options" {
    var th = mermaid.theme.Theme.default;
    th.show_background = false;
    try testing.expect(th.sceneBackground() == null);
    const opts: mermaid.Options = .{
        .theme = th,
        .limits = .{ .max_source_bytes = 1024, .max_edges = 100 },
    };
    try testing.expectEqual(@as(usize, 1024), opts.limits.max_source_bytes);
    try testing.expectEqual(@as(usize, 100), opts.limits.max_edges);
    const bytes = try mermaid.render(testing.allocator, "pie\n\"Only\" : 1\n", opts);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "<svg "));
    try testing.expect(std.mem.find(u8, bytes, ">Only</text>") != null);
    try testing.expect(std.mem.find(u8, bytes, "fill=\"#ffffff\"") == null);
}

test "handle errors" {
    try testing.expectError(
        error.UnknownDiagram,
        mermaid.render(testing.allocator, "not a diagram", .{}),
    );
    try testing.expectError(
        error.MalformedFrontMatter,
        mermaid.render(testing.allocator, "---\ntitle: open\n", .{}),
    );
    try testing.expectError(
        error.ErrorDiagram,
        mermaid.render(testing.allocator, "error", .{}),
    );
    try testing.expectError(
        error.SourceTooLong,
        mermaid.render(testing.allocator, pipeline_source, .{
            .limits = .{ .max_source_bytes = 8 },
        }),
    );
    try testing.expectError(
        error.OutputTooLong,
        mermaid.render(testing.allocator, pipeline_source, .{
            .limits = .{ .max_output_bytes = 16 },
        }),
    );
}

test "preprocess the source" {
    const source =
        "---\n" ++
        "title: Pipeline\n" ++
        "---\n" ++
        "%% hidden comment\n" ++
        "flowchart LR\n" ++
        "A-->B\n";
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const pre = try mermaid.preprocess.run(arena_state.allocator(), source);
    try testing.expectEqualStrings("Pipeline", pre.title.?);
    try testing.expectEqualStrings("flowchart LR\nA-->B\n", pre.text);
    try testing.expect(std.mem.find(u8, pre.with_comments, "%% hidden comment") != null);
    try testing.expectEqual(@as(usize, 3), pre.frontmatter_line_offset);

    const pre_limited = try mermaid.preprocess.runWithLimit(
        arena_state.allocator(),
        source,
        source.len,
    );
    try testing.expectEqualStrings(pre.text, pre_limited.text);
    try testing.expectError(
        error.SourceTooLong,
        mermaid.preprocess.runWithLimit(arena_state.allocator(), source, 4),
    );
}

test "detect the type" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const pre = try mermaid.preprocess.run(arena_state.allocator(), pipeline_source);
    const kind = switch (mermaid.detect.detect(pre.text)) {
        .diagram => |value| value,
        else => return error.UnknownDiagram,
    };
    try testing.expectEqual(mermaid.detect.Kind.flowchart, kind);
}

fn measureHalf(_: ?*anyopaque, text: []const u8, size: f32, _: mermaid.text.Style) f32 {
    return @as(f32, @floatFromInt(text.len)) * size * 0.5;
}

test "supply a measurer" {
    const measurer: mermaid.text.TextMeasurer = .{ .measureFn = measureHalf };
    const opts: mermaid.Options = .{ .measurer = measurer };
    try testing.expectEqual(@as(f32, 40), measurer.width("Hello", 16, .{}));
    const bytes = try mermaid.render(testing.allocator, pipeline_source, opts);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "<svg "));
}

test "default metrics" {
    const measurer = mermaid.text.TextMeasurer.default;
    try testing.expectEqual(@as(f32, 61.344), measurer.width("Decision", 16, .{}));
    try testing.expectEqual(
        @as(f32, 51.12),
        measurer.width("Decision", 16, .{ .sub = true }),
    );
    try testing.expectEqual(
        @as(f32, 76.8),
        measurer.width("Decision", 16, .{ .mono = true }),
    );
}

test "build a scene and write SVG" {
    const box: mermaid.scene.Rect = .{ .x = 0, .y = 0, .w = 120, .h = 48 };
    const items = [_]mermaid.scene.Item{
        .{ .rect = .{
            .rect = box,
            .radius = 5,
            .paint = .{
                .fill = .{ .r = 0xEC, .g = 0xEC, .b = 0xFF, .a = 1.0 },
                .stroke = .{ .r = 0x93, .g = 0x70, .b = 0xDB, .a = 1.0 },
            },
        } },
        .{ .text = .{ .pos = .{ .x = 60, .y = 24 }, .text = "scene" } },
    };
    var sc: mermaid.scene.Scene = .init(box);
    sc.items = &items;
    sc.background = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF, .a = 1.0 };
    sc.title = "Example";

    var buffer: [2048]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    try mermaid.svg.write(&sc, &writer);
    const bytes = writer.buffered();
    try testing.expect(std.mem.startsWith(u8, bytes, "<svg "));
    try testing.expect(std.mem.find(u8, bytes, "<title>Example</title>") != null);
    try testing.expect(std.mem.find(u8, bytes, ">scene</text>") != null);
}

test "use a diagram module" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const sc = try mermaid.diagrams.pie.renderScene(
        arena_state.allocator(),
        "pie\n\"Dogs\" : 3\n",
        .{},
    );
    try testing.expect(sc.items.len > 0);
}
