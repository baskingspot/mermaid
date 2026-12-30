//! The mermaid bench suite: text measurement and SVG writer micro rows,
//! per-diagram parse/layout/write phase rows, the official and docs corpus
//! rows, and generated scaling inputs. Run with `just bench-smoke` for a
//! one-shot check or `just bench -- --benchtime=500ms --count=3 --benchmem`
//! for a baseline.

const std = @import("std");
const Io = std.Io;

const mermaid = @import("mermaid");
const testingx = @import("testingx");

const phase_bench = @import("phase_bench.zig");
const render_bench = @import("render_bench.zig");
const scaling_bench = @import("scaling_bench.zig");

const pie_docs_1 = "pie title Pets adopted by volunteers\n" ++
    "    \"Dogs\" : 386\n" ++
    "    \"Cats\" : 85\n" ++
    "    \"Rats\" : 15\n";

const pie_docs_2 = "---\n" ++
    "config:\n" ++
    "  pie:\n" ++
    "    textPosition: 0.5\n" ++
    "    donutHole: 0.2\n" ++
    "    highlightSlice: Potassium\n" ++
    "  themeVariables:\n" ++
    "    pieOuterStrokeWidth: \"5px\"\n" ++
    "---\n" ++
    "pie showData\n" ++
    "    title Key elements in Product X\n" ++
    "    \"Calcium\" : 42.96\n" ++
    "    \"Potassium\" : 50.05\n" ++
    "    \"Magnesium\" : 10.01\n" ++
    "    \"Iron\" :  5\n";

const sixty_ascii = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWX";
const utf8_mix = "日本語 😀 é";

const bench_ops = [_]mermaid.scene.PathOp{
    .{ .move_to = .{ .x = 0, .y = 0 } },
    .{ .line_to = .{ .x = 10, .y = 5 } },
    .{ .quad_to = .{ .ctrl = .{ .x = 15, .y = 10 }, .to = .{ .x = 20, .y = 5 } } },
    .close,
};

const svg_items = [_]mermaid.scene.Item{
    .{ .rect = .{
        .rect = .{ .x = 0, .y = 0, .w = 100, .h = 60 },
        .radius = 5,
        .paint = .{
            .fill = .{ .r = 0xEC, .g = 0xEC, .b = 0xFF, .a = 1.0 },
            .stroke = .{ .r = 0x93, .g = 0x70, .b = 0xDB, .a = 1.0 },
        },
    } },
    .{ .ellipse = .{
        .rect = .{ .x = 10, .y = 10, .w = 20, .h = 20 },
        .paint = .{ .fill = .{ .r = 0xFF, .g = 0xFF, .b = 0xDE, .a = 1.0 } },
    } },
    .{ .path = .{
        .ops = &bench_ops,
        .paint = .{
            .stroke = .{ .r = 0x33, .g = 0x33, .b = 0x33, .a = 1.0 },
            .dash = &.{ 3, 2 },
        },
    } },
    .{ .text = .{ .pos = .{ .x = 50, .y = 30 }, .text = "Benchmark label" } },
};

const svg_scene: mermaid.scene.Scene = .{
    .view_box = .{ .x = 0, .y = 0, .w = 200, .h = 120 },
    .background = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF, .a = 1.0 },
    .items = &svg_items,
    .font_family = "\"trebuchet ms\", verdana, arial, sans-serif",
    .title = "bench",
    .desc = null,
};

const escaped_sample = "Alpha & Beta <Gamma> \"Delta\" 'x'";

pub fn benchmarkMain(b: *testingx.B) !void {
    try b.add("Text/width/short", benchTextShort);
    try b.add("Text/width/60ascii", benchText60Ascii);
    try b.add("Text/width/utf8", benchTextUtf8);
    try b.add("Text/width/bold", benchTextBold);
    try b.add("Text/width/mono", benchTextMono);
    try b.add("Svg/write", benchSvgWrite);
    try b.add("Svg/writeNumber", benchSvgWriteNumber);
    try b.add("Svg/writeEscaped", benchSvgWriteEscaped);
    try b.add("Render/pie/docs1", benchRenderPieDocs1);
    try b.add("Render/pie/docs2", benchRenderPieDocs2);
    try render_bench.register(b);
    try scaling_bench.register(b);
    try phase_bench.register(b);
}

fn benchTextShort(b: *testingx.B) !void {
    var sink: f32 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const line = b.blackBox("Decision");
        sink += mermaid.text.TextMeasurer.default.width(line, 16, .{});
    }
}

fn benchText60Ascii(b: *testingx.B) !void {
    var sink: f32 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const line = b.blackBox(sixty_ascii);
        sink += mermaid.text.TextMeasurer.default.width(line, 16, .{});
    }
}

fn benchTextUtf8(b: *testingx.B) !void {
    var sink: f32 = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        const line = b.blackBox(utf8_mix);
        sink += mermaid.text.TextMeasurer.default.width(line, 16, .{});
    }
}

fn benchTextBold(b: *testingx.B) !void {
    var sink: f32 = 0;
    defer b.keepAlive(sink);
    const style: mermaid.text.Style = .{ .bold = true };
    while (try b.loop()) {
        const line = b.blackBox("Decision");
        sink += mermaid.text.TextMeasurer.default.width(line, 16, style);
    }
}

fn benchTextMono(b: *testingx.B) !void {
    var sink: f32 = 0;
    defer b.keepAlive(sink);
    const style: mermaid.text.Style = .{ .mono = true };
    while (try b.loop()) {
        const line = b.blackBox("Decision");
        sink += mermaid.text.TextMeasurer.default.width(line, 16, style);
    }
}

fn benchSvgWrite(b: *testingx.B) !void {
    var buffer: [8192]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    const sc = b.blackBox(&svg_scene);
    while (try b.loop()) {
        var writer: Io.Writer = .fixed(&buffer);
        try mermaid.svg.write(sc, &writer);
        sink +%= writer.end;
    }
}

fn benchSvgWriteNumber(b: *testingx.B) !void {
    var buffer: [64]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    const value = b.blackBox(@as(f32, 123.456));
    while (try b.loop()) {
        var writer: Io.Writer = .fixed(&buffer);
        try mermaid.svg.writeNumber(&writer, value);
        sink +%= writer.end;
    }
}

fn benchSvgWriteEscaped(b: *testingx.B) !void {
    var buffer: [256]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    const text = b.blackBox(escaped_sample);
    while (try b.loop()) {
        var writer: Io.Writer = .fixed(&buffer);
        try mermaid.svg.writeEscaped(&writer, text);
        sink +%= writer.end;
    }
}

fn benchRenderPieDocs1(b: *testingx.B) !void {
    try benchRenderPie(b, pie_docs_1);
}

fn benchRenderPieDocs2(b: *testingx.B) !void {
    try benchRenderPie(b, pie_docs_2);
}

fn benchRenderPie(b: *testingx.B, source: []const u8) !void {
    var buffer: [32 * 1024]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    b.setBytes(@intCast(source.len));
    const hidden = b.blackBox(source);
    while (try b.loop()) {
        var arena_state: std.heap.ArenaAllocator = .init(b.allocator);
        defer arena_state.deinit();
        var writer: Io.Writer = .fixed(&buffer);
        try mermaid.renderTo(arena_state.allocator(), &writer, hidden, .{});
        sink +%= writer.end;
    }
}
