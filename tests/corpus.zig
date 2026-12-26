//! Corpus test: every docs example preprocesses, detects as its file's kind,
//! and renders deterministically.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const mermaid = @import("mermaid");
const Kind = mermaid.detect.Kind;

const DocFile = struct {
    file: []const u8,
    kind: Kind,
    count: usize,
};

const doc_files = [_]DocFile{
    .{ .file = "agentflow-docs.json", .kind = .agentflow, .count = 12 },
    .{ .file = "architecture-docs.json", .kind = .architecture, .count = 6 },
    .{ .file = "block-docs.json", .kind = .block, .count = 30 },
    .{ .file = "c4-docs.json", .kind = .c4, .count = 6 },
    .{ .file = "class-docs.json", .kind = .class, .count = 38 },
    .{ .file = "cynefin-docs.json", .kind = .cynefin, .count = 3 },
    .{ .file = "er-docs.json", .kind = .er, .count = 25 },
    .{ .file = "eventmodeling-docs.json", .kind = .eventmodeling, .count = 12 },
    .{ .file = "flowchart-docs.json", .kind = .flowchart, .count = 114 },
    .{ .file = "gantt-docs.json", .kind = .gantt, .count = 11 },
    .{ .file = "git-docs.json", .kind = .git, .count = 35 },
    .{ .file = "info-docs.json", .kind = .info, .count = 2 },
    .{ .file = "ishikawa-docs.json", .kind = .ishikawa, .count = 1 },
    .{ .file = "journey-docs.json", .kind = .journey, .count = 1 },
    .{ .file = "kanban-docs.json", .kind = .kanban, .count = 3 },
    .{ .file = "mindmap-docs.json", .kind = .mindmap, .count = 13 },
    .{ .file = "packet-docs.json", .kind = .packet, .count = 4 },
    .{ .file = "pie-docs.json", .kind = .pie, .count = 2 },
    .{ .file = "quadrant-docs.json", .kind = .quadrant, .count = 3 },
    .{ .file = "radar-docs.json", .kind = .radar, .count = 3 },
    .{ .file = "railroad-docs.json", .kind = .railroad, .count = 14 },
    .{ .file = "requirement-docs.json", .kind = .requirement, .count = 9 },
    .{ .file = "sankey-docs.json", .kind = .sankey, .count = 8 },
    .{ .file = "sequence-docs.json", .kind = .sequence, .count = 38 },
    .{ .file = "state-docs.json", .kind = .state, .count = 22 },
    .{ .file = "swimlane-docs.json", .kind = .swimlane, .count = 13 },
    .{ .file = "timeline-docs.json", .kind = .timeline, .count = 14 },
    .{ .file = "treemap-docs.json", .kind = .treemap, .count = 8 },
    .{ .file = "treeview-docs.json", .kind = .treeview, .count = 13 },
    .{ .file = "usecase-docs.json", .kind = .usecase, .count = 24 },
    .{ .file = "venn-docs.json", .kind = .venn, .count = 8 },
    .{ .file = "wardley-docs.json", .kind = .wardley, .count = 19 },
    .{ .file = "xychart-docs.json", .kind = .xychart, .count = 8 },
};

const example_total: usize = 522;

/// Reads one docs JSON file into `arena` and returns its parsed example values.
fn readDocs(arena: mem.Allocator, file: []const u8) ![]const std.json.Value {
    var path_buf: [128]u8 = undefined;
    const path = try mem.print(&path_buf, "corpus/mermaid-12.1.0/docs/{s}", .{file});
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        path,
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    return parsed.array.items;
}

fn isTokenByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// True when `token` appears in `bytes` not touching a word character, so
/// labels such as "information" or "#infin;" do not read as `inf`.
fn containsToken(bytes: []const u8, token: []const u8) bool {
    var start: usize = 0;
    while (mem.find(u8, bytes[start..], token)) |offset| {
        const index = start + offset;
        const before_clean = index == 0 or !isTokenByte(bytes[index - 1]);
        const end = index + token.len;
        const after_clean = end == bytes.len or !isTokenByte(bytes[end]);
        if (before_clean and after_clean) return true;
        start = index + 1;
    }
    return false;
}

/// True when `bytes` holds a negative-zero numeric literal such as `-0` or
/// `-0.0`. Values like `-0.5` and `-0.05` are negative but not zero.
fn hasNegativeZero(bytes: []const u8) bool {
    var i: usize = 0;
    while (i + 2 <= bytes.len) : (i += 1) {
        if (bytes[i] != '-') continue;
        if (bytes[i + 1] != '0') continue;
        if (i > 0 and isTokenByte(bytes[i - 1])) continue;
        var end = i + 2;
        while (end < bytes.len and bytes[end] == '0') end += 1;
        if (end < bytes.len and bytes[end] == '.') {
            end += 1;
            while (end < bytes.len and bytes[end] == '0') end += 1;
        }
        const nonzero_next = end < bytes.len and
            (std.ascii.isDigit(bytes[end]) or bytes[end] == '.');
        if (!nonzero_next) return true;
    }
    return false;
}

fn hasNonFiniteOrNegativeZero(bytes: []const u8) bool {
    return containsToken(bytes, "NaN") or
        containsToken(bytes, "Infinity") or
        containsToken(bytes, "inf") or
        hasNegativeZero(bytes);
}

fn expectValidSvg(bytes: []const u8) !void {
    try testing.expectStringStartsWith(bytes, "<svg ");
    try testing.expectStringEndsWith(bytes, "</svg>");
    try testing.expect(mem.find(u8, bytes, "viewBox=\"") != null);
    try testing.expect(!hasNonFiniteOrNegativeZero(bytes));
}

/// Preprocesses, detects, and renders one example. The example arena lives
/// for this call only so memory stays bounded across the corpus.
fn checkExample(
    gpa: mem.Allocator,
    entry: DocFile,
    index: usize,
    source: []const u8,
) !void {
    var example_arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer example_arena_state.deinit();
    const pre = mermaid.preprocess.run(example_arena_state.allocator(), source) catch |err| {
        std.debug.print(
            "corpus preprocess failed: {s}[{d}] kind={s} error={s}\n",
            .{ entry.file, index, @tagName(entry.kind), @errorName(err) },
        );
        return err;
    };
    switch (mermaid.detect.detect(pre.text)) {
        .diagram => |actual| {
            if (actual != entry.kind) {
                std.debug.print(
                    "corpus detect mismatch: {s}[{d}] expected={s} actual={s}\n",
                    .{ entry.file, index, @tagName(entry.kind), @tagName(actual) },
                );
                return error.TestUnexpectedResult;
            }
        },
        else => {
            std.debug.print(
                "corpus detect failed: {s}[{d}] kind={s}\n",
                .{ entry.file, index, @tagName(entry.kind) },
            );
            return error.TestUnexpectedResult;
        },
    }

    const rendered = mermaid.render(gpa, source, .{}) catch |err| {
        std.debug.print(
            "corpus render failed: {s}[{d}] kind={s} error={s}\n",
            .{ entry.file, index, @tagName(entry.kind), @errorName(err) },
        );
        return err;
    };
    defer gpa.free(rendered);
    expectValidSvg(rendered) catch |err| {
        std.debug.print(
            "corpus invalid svg: {s}[{d}] kind={s} error={s}\n",
            .{ entry.file, index, @tagName(entry.kind), @errorName(err) },
        );
        return err;
    };

    const again = try mermaid.render(gpa, source, .{});
    defer gpa.free(again);
    if (!mem.eql(u8, rendered, again)) {
        std.debug.print(
            "corpus nondeterministic: {s}[{d}] kind={s}\n",
            .{ entry.file, index, @tagName(entry.kind) },
        );
        return error.TestUnexpectedResult;
    }
}

test "corpus: every docs example preprocesses, detects, and renders" {
    const gpa = testing.allocator;
    var rendered_counts: [doc_files.len]usize = @splat(0);

    for (doc_files, 0..) |entry, file_index| {
        var file_arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer file_arena_state.deinit();
        const items = try readDocs(file_arena_state.allocator(), entry.file);
        try testing.expectEqual(entry.count, items.len);
        for (items, 0..) |item, index| {
            try checkExample(gpa, entry, index, item.string);
            rendered_counts[file_index] += 1;
        }
    }

    var total_rendered: usize = 0;
    var summary: std.Io.Writer.Allocating = .init(gpa);
    defer summary.deinit();
    for (doc_files, 0..) |entry, i| {
        const rendered_count = rendered_counts[i];
        try testing.expectEqual(entry.count, rendered_count);
        total_rendered += rendered_count;
        try summary.writer.print("{s}={d}/{d} ", .{
            @tagName(entry.kind),
            rendered_count,
            entry.count,
        });
    }
    std.debug.print("corpus: {d} rendered; {s}\n", .{
        total_rendered,
        summary.written(),
    });
    try testing.expectEqual(example_total, total_rendered);
}
