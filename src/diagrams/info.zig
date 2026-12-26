//! Info diagram: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0`: `info` or `info showInfo`, optionally
//! followed by `title`, `accTitle:` and `accDescr:` lines. `preprocess.zig`
//! strips frontmatter and comment lines before `renderScene` sees the text.
//!
//! The diagram is a small information card: a fixed "Info" heading, a Mermaid
//! version line and the documentation URL. With `showInfo`, it adds lines
//! naming the diagram type and this renderer, which is the only difference
//! between the two forms.
//!
//! The model borrows `text` or slices allocated in `arena`; keep both alive
//! while the model or a scene built from it is used.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");

/// The Mermaid syntax version this renderer follows.
pub const mermaid_version = "12.1.0";

const heading = "Info";
const base_lines = [_][]const u8{
    "Mermaid v" ++ mermaid_version,
    "https://mermaid.js.org",
};
const show_lines = [_][]const u8{
    "Diagram type: info",
    "Renderer: baskingspot/mermaid",
    "Theme: default",
};

pub const Model = struct {
    /// Optional `title` line; shown as a subtitle above the version line.
    title: ?[]const u8 = null,
    acc_title: ?[]const u8 = null,
    acc_descr: ?[]const u8 = null,
    /// `info showInfo`: show the extra renderer detail lines.
    show_info: bool = false,
};

const LineIterator = struct {
    rest: []const u8,

    fn next(self: *LineIterator) ?[]const u8 {
        if (self.rest.len == 0) return null;
        const end = mem.findScalar(u8, self.rest, '\n') orelse self.rest.len;
        var line = self.rest[0..end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        self.rest = if (end >= self.rest.len) "" else self.rest[end + 1 ..];
        return line;
    }
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var model: Model = .{};
    var lines: LineIterator = .{ .rest = text };
    var header_seen = false;

    while (lines.next()) |raw_line| {
        const trimmed = mem.trim(u8, stripComment(raw_line), " \t");
        if (trimmed.len == 0) continue;
        if (!header_seen) {
            try parseHeader(arena, trimmed, &model);
            header_seen = true;
            continue;
        }
        if (keywordRest(trimmed, "showInfo")) |rest| {
            if (mem.trim(u8, rest, " \t").len == 0) {
                model.show_info = true;
                continue;
            }
        }
        if (keywordRest(trimmed, "title")) |rest| {
            model.title = try normalize(arena, rest);
            continue;
        }
        if (mem.startsWith(u8, trimmed, "accTitle")) {
            const after = mem.trim(u8, trimmed["accTitle".len..], " \t");
            if (after.len > 0 and after[0] == ':') {
                model.acc_title = try normalize(arena, after[1..]);
                continue;
            }
        }
        if (mem.startsWith(u8, trimmed, "accDescr")) {
            const after = mem.trim(u8, trimmed["accDescr".len..], " \t");
            if (after.len > 0 and after[0] == ':') {
                model.acc_descr = try normalize(arena, after[1..]);
                continue;
            }
            if (after.len > 0 and after[0] == '{') {
                model.acc_descr = try parseAccDescrBlock(arena, after[1..], &lines);
                continue;
            }
        }
        return error.InvalidSyntax;
    }
    if (!header_seen) return error.InvalidSyntax;
    return model;
}

fn parseHeader(arena: Allocator, line: []const u8, model: *Model) !void {
    var rest = keywordRest(line, "info") orelse return error.InvalidSyntax;
    while (true) {
        rest = mem.trim(u8, rest, " \t");
        if (rest.len == 0) return;
        if (keywordRest(rest, "showInfo")) |after| {
            model.show_info = true;
            rest = after;
            continue;
        }
        if (keywordRest(rest, "title")) |after| {
            model.title = try normalize(arena, after);
            return;
        }
        return error.InvalidSyntax;
    }
}

fn parseAccDescrBlock(
    arena: Allocator,
    first: []const u8,
    lines: *LineIterator,
) !?[]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    const first_trimmed = mem.trim(u8, first, " \t");
    if (mem.findScalar(u8, first_trimmed, '}')) |close| {
        return normalize(arena, first_trimmed[0..close]);
    }
    if (first_trimmed.len > 0) try appendBlockLine(arena, &buffer, first_trimmed);
    while (lines.next()) |raw_line| {
        const line = mem.trim(u8, stripComment(raw_line), " \t");
        if (mem.findScalar(u8, line, '}')) |close| {
            const tail = mem.trim(u8, line[0..close], " \t");
            if (tail.len > 0) try appendBlockLine(arena, &buffer, tail);
            if (buffer.items.len == 0) return null;
            const descr = try buffer.toOwnedSlice(arena);
            return descr;
        }
        if (line.len > 0) try appendBlockLine(arena, &buffer, line);
    }
    return error.InvalidSyntax;
}

fn appendBlockLine(arena: Allocator, buffer: *std.ArrayList(u8), line: []const u8) !void {
    if (buffer.items.len > 0) try buffer.append(arena, '\n');
    try buffer.appendSlice(arena, line);
}

fn normalize(arena: Allocator, raw: []const u8) !?[]const u8 {
    const trimmed = mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return null;
    const value = try collapse(arena, trimmed);
    return value;
}

/// Collapses runs of spaces and tabs to one space; borrows when nothing changes.
fn collapse(arena: Allocator, value: []const u8) ![]const u8 {
    var needs_rewrite = false;
    var i: usize = 0;
    while (i < value.len) {
        if (!isBlank(value[i])) {
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < value.len and isBlank(value[j])) : (j += 1) {}
        if (j - i >= 2) {
            needs_rewrite = true;
            break;
        }
        i = j;
    }
    if (!needs_rewrite) return value;
    const out = try arena.alloc(u8, value.len);
    var n: usize = 0;
    i = 0;
    while (i < value.len) {
        if (!isBlank(value[i])) {
            out[n] = value[i];
            n += 1;
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < value.len and isBlank(value[j])) : (j += 1) {}
        out[n] = ' ';
        n += 1;
        i = j;
    }
    return out[0..n];
}

fn isBlank(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

/// Returns the remainder after `word` when `word` ends at whitespace or the
/// end of the line.
fn keywordRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    if (line.len == word.len) return line[word.len..];
    const next = line[word.len];
    if (next != ' ' and next != '\t') return null;
    return line[word.len..];
}

/// Drops a trailing `%%` comment that is not inside a quoted string.
fn stripComment(line: []const u8) []const u8 {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < line.len) {
        const byte = line[i];
        if (quote != 0) {
            if (byte == '\\') {
                i += 2;
                continue;
            }
            if (byte == quote) quote = 0;
            i += 1;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            quote = byte;
            i += 1;
            continue;
        }
        if (byte == '%' and i + 1 < line.len and line[i + 1] == '%') return line[0..i];
        i += 1;
    }
    return line;
}

const LayoutMetrics = struct {
    heading_size: f32,
    heading_height: f32,
    body_size: f32,
    line_height: f32,
    pad_x: f32 = 22,
    pad_y: f32 = 16,
    gap: f32 = 10,
    margin: f32,
};

fn metricsFor(opts: Options) LayoutMetrics {
    const th = opts.theme;
    const heading_size = th.font_size + 2;
    const body_size = @max(th.font_size - 2, 10);
    return .{
        .heading_size = heading_size,
        .heading_height = heading_size * 1.3,
        .body_size = body_size,
        .line_height = body_size * th.label_line_height,
        .margin = th.diagram_padding,
    };
}

const BodyLines = struct {
    lines: [8][]const u8,
    count: usize,
};

fn collectBody(model: Model) BodyLines {
    var body: BodyLines = .{ .lines = undefined, .count = 0 };
    if (model.title) |title| {
        body.lines[body.count] = title;
        body.count += 1;
    }
    for (base_lines) |line| {
        body.lines[body.count] = line;
        body.count += 1;
    }
    if (model.show_info) {
        for (show_lines) |line| {
            body.lines[body.count] = line;
            body.count += 1;
        }
    }
    return body;
}

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    const m = metricsFor(opts);
    const body = collectBody(model);
    var content_width = opts.measurer.width(heading, m.heading_size, .{ .bold = true });
    for (body.lines[0..body.count]) |line| {
        content_width = @max(content_width, opts.measurer.width(line, m.body_size, .{}));
    }
    const card_width = @max(content_width + m.pad_x * 2, 176 - m.margin * 2);
    const body_height = @as(f32, @floatFromInt(body.count)) * m.line_height;
    const card_height = m.pad_y * 2 + m.heading_height + m.gap + body_height;
    const width = card_width + m.margin * 2;
    const height = card_height + m.margin * 2;

    const items = try arena.alloc(scene.Item, body.count + 3);
    items[0] = .{ .rect = .{
        .rect = .{ .x = m.margin, .y = m.margin, .w = card_width, .h = card_height },
        .radius = th.radius + 3,
        .paint = .{ .fill = th.primary_color, .stroke = th.primary_border },
    } };
    items[1] = .{ .text = .{
        .pos = .{ .x = width / 2, .y = m.margin + m.pad_y + m.heading_height / 2 },
        .text = heading,
        .size = m.heading_size,
        .anchor = .middle,
        .baseline = .middle,
        .weight = .bold,
        .color = th.primary_text,
    } };
    const rule_y = m.margin + m.pad_y + m.heading_height + m.gap / 2;
    const rule_ops = try arena.alloc(scene.PathOp, 2);
    rule_ops[0] = .{ .move_to = .{ .x = m.margin + m.pad_x, .y = rule_y } };
    rule_ops[1] = .{ .line_to = .{ .x = width - m.margin - m.pad_x, .y = rule_y } };
    items[2] = .{ .path = .{
        .ops = rule_ops,
        .paint = .{ .stroke = th.primary_border, .stroke_width = 1 },
    } };
    const body_top = m.margin + m.pad_y + m.heading_height + m.gap;
    for (body.lines[0..body.count], 0..) |line, index| {
        const y = body_top + @as(f32, @floatFromInt(index)) * m.line_height + m.line_height / 2;
        items[3 + index] = .{ .text = .{
            .pos = .{ .x = width / 2, .y = y },
            .text = line,
            .size = m.body_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = th.text_color,
        } };
    }

    return .{
        .view_box = .{ .x = 0, .y = 0, .w = width, .h = height },
        .items = items,
        .background = th.background,
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title orelse heading,
        .desc = model.acc_descr,
    };
}

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

fn renderSvg(source: []const u8, opts: Options, buffer: []u8) ![]const u8 {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const sc = try renderScene(arena_state.allocator(), source, opts);
    var writer: std.Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    return writer.buffered();
}

test "parse docs examples" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs_json = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "corpus/mermaid-12.1.0/docs/info-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const items = parsed.array.items;
    try std.testing.expectEqual(@as(usize, 2), items.len);

    const plain = try parse(arena, items[0].string);
    try std.testing.expect(!plain.show_info);
    try std.testing.expect(plain.title == null);
    const shown = try parse(arena, items[1].string);
    try std.testing.expect(shown.show_info);
    try std.testing.expect(shown.title == null);
}

test "parse title and accessibility lines" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try parse(
        arena,
        "%% comment\n" ++
            "info showInfo title   My   Info\n" ++
            "accTitle: Info Title\n" ++
            "accDescr {\n" ++
            "  line one\n" ++
            "  line two\n" ++
            "}\n",
    );
    try std.testing.expect(model.show_info);
    try std.testing.expectEqualStrings("My Info", model.title.?);
    try std.testing.expectEqualStrings("Info Title", model.acc_title.?);
    try std.testing.expectEqualStrings("line one\nline two", model.acc_descr.?);

    const next_line = try parse(arena, "info\tshowInfo\n");
    try std.testing.expect(next_line.show_info);
    const descr = try parse(arena, "info\naccDescr: one  line\n");
    try std.testing.expectEqualStrings("one line", descr.acc_descr.?);
    const block_one_line = try parse(arena, "info\naccDescr { single }\n");
    try std.testing.expectEqualStrings("single", block_one_line.acc_descr.?);
}

test "parse errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "info unsupported\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "info showInfo extra\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "info\nbogus\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "info\naccDescr {\n  open\n"));
}

test "render docs examples, showInfo variant differs" {
    var first: [4096]u8 = undefined;
    var second: [4096]u8 = undefined;
    var plain: [4096]u8 = undefined;
    const shown = try renderSvg("info showInfo\n", .{}, &first);
    const again = try renderSvg("info showInfo\n", .{}, &second);
    const base = try renderSvg("info\n", .{}, &plain);
    var plain_again_buf: [4096]u8 = undefined;
    const base_again = try renderSvg("info\n", .{}, &plain_again_buf);
    try std.testing.expectEqualStrings(shown, again);
    try std.testing.expectEqualStrings(base, base_again);
    try std.testing.expect(mem.find(u8, shown, ">Info</text>") != null);
    try std.testing.expect(mem.find(u8, shown, ">Mermaid v12.1.0</text>") != null);
    try std.testing.expect(mem.find(u8, shown, ">Diagram type: info</text>") != null);
    try std.testing.expect(mem.find(u8, shown, ">Renderer: baskingspot/mermaid</text>") != null);
    try std.testing.expect(mem.find(u8, base, ">Info</text>") != null);
    try std.testing.expect(mem.find(u8, base, ">Mermaid v12.1.0</text>") != null);
    try std.testing.expect(mem.find(u8, base, "Diagram type") == null);
    try std.testing.expect(mem.find(u8, shown, "NaN") == null);
    try std.testing.expect(mem.find(u8, shown, "-0\"") == null);
}

test "scene is finite and inside the view box" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sc = try renderScene(arena, "info showInfo\n", .{});
    const box = sc.view_box;
    try std.testing.expect(box.isFinite());
    try std.testing.expect(box.w > 0);
    try std.testing.expect(box.h > 0);
    try std.testing.expectEqualStrings("Info", sc.title.?);
    for (sc.items) |item| {
        switch (item) {
            .rect => |rect| {
                try std.testing.expect(rect.rect.isFinite());
                try std.testing.expect(rect.rect.x >= box.x);
                try std.testing.expect(rect.rect.y >= box.y);
                try std.testing.expect(rect.rect.x + rect.rect.w <= box.x + box.w);
                try std.testing.expect(rect.rect.y + rect.rect.h <= box.y + box.h);
            },
            .text => |t| {
                try std.testing.expect(t.pos.isFinite());
                try std.testing.expect(t.pos.x >= box.x);
                try std.testing.expect(t.pos.x <= box.x + box.w);
                try std.testing.expect(t.pos.y >= box.y);
                try std.testing.expect(t.pos.y <= box.y + box.h);
            },
            .path => |path| {
                for (path.ops) |op| {
                    switch (op) {
                        .move_to => |p| try std.testing.expect(p.isFinite()),
                        .line_to => |p| try std.testing.expect(p.isFinite()),
                        else => {},
                    }
                }
            },
            .ellipse => |ellipse| try std.testing.expect(ellipse.rect.isFinite()),
        }
    }
}
