//! Diagram type detection for preprocessed Mermaid text.
//!
//! `detect` receives text after frontmatter, directives, and `%%` comment
//! lines are removed and line endings are normalized. It performs no
//! allocation and no map iteration.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

const preprocess = @import("preprocess.zig");

pub const Kind = enum {
    flowchart,
    sequence,
    class,
    state,
    er,
    pie,
    gantt,
    journey,
    mindmap,
    quadrant,
    xychart,
    git,
    timeline,
    sankey,
    requirement,
    c4,
    block,
    packet,
    radar,
    treemap,
    architecture,
    kanban,
    ishikawa,
    railroad,
    swimlane,
    usecase,
    venn,
    wardley,
    cynefin,
    eventmodeling,
    agentflow,
    info,
    treeview,
};

pub const Result = union(enum) {
    diagram: Kind,
    error_diagram,
    malformed_frontmatter,
    unknown,
};

/// Detect the diagram kind from preprocessed text.
pub fn detect(text: []const u8) Result {
    if (isExactError(text)) return .error_diagram;
    const start = trimStartIndex(text);
    const s = text[start..];
    if (mem.startsWith(u8, s, "---")) return .malformed_frontmatter;
    if (detectPrimary(s)) |kind| return .{ .diagram = kind };
    if (detectSecondary(s)) |kind| return .{ .diagram = kind };
    return .unknown;
}

fn detectPrimary(s: []const u8) ?Kind {
    if (mem.startsWith(u8, s, "flowchart-elk")) return .flowchart;
    if (mem.startsWith(u8, s, "mindmap")) return .mindmap;
    if (mem.startsWith(u8, s, "architecture")) return .architecture;
    if (startsWithWordBoundary(s, "agentflow-beta")) return .agentflow;
    if (isC4(s)) return .c4;
    if (mem.startsWith(u8, s, "kanban")) return .kanban;
    if (mem.startsWith(u8, s, "classDiagram")) return .class;
    if (mem.startsWith(u8, s, "erDiagram")) return .er;
    if (mem.startsWith(u8, s, "gantt")) return .gantt;
    if (mem.startsWith(u8, s, "info")) return .info;
    if (mem.startsWith(u8, s, "pie")) return .pie;
    if (mem.startsWith(u8, s, "requirement")) return .requirement;
    if (mem.startsWith(u8, s, "sequenceDiagram")) return .sequence;
    if (startsWithWordBoundary(s, "swimlane-beta")) return .swimlane;
    if (mem.startsWith(u8, s, "graph") or mem.startsWith(u8, s, "flowchart")) return .flowchart;
    return null;
}

fn detectSecondary(s: []const u8) ?Kind {
    if (mem.startsWith(u8, s, "timeline")) return .timeline;
    if (mem.startsWith(u8, s, "gitGraph")) return .git;
    if (mem.startsWith(u8, s, "stateDiagram")) return .state;
    if (mem.startsWith(u8, s, "journey")) return .journey;
    if (mem.startsWith(u8, s, "quadrantChart")) return .quadrant;
    if (mem.startsWith(u8, s, "sankey")) return .sankey;
    if (mem.startsWith(u8, s, "packet")) return .packet;
    if (mem.startsWith(u8, s, "xychart")) return .xychart;
    if (mem.startsWith(u8, s, "block")) return .block;
    if (mem.startsWith(u8, s, "eventmodeling")) return .eventmodeling;
    if (mem.startsWith(u8, s, "treeView-beta")) return .treeview;
    if (mem.startsWith(u8, s, "radar-beta")) return .radar;
    if (isIshikawa(s)) return .ishikawa;
    if (mem.startsWith(u8, s, "treemap")) return .treemap;
    if (isRailroad(s)) return .railroad;
    if (mem.startsWith(u8, s, "venn-beta")) return .venn;
    if (startsWithIgnoreCase(s, "wardley-beta")) return .wardley;
    if (isCynefin(s)) return .cynefin;
    if (isUsecase(s)) return .usecase;
    return null;
}

const c4_headers = [_][]const u8{
    "C4Context",
    "C4Container",
    "C4Component",
    "C4Dynamic",
    "C4Deployment",
};

// Grouped like Pele: Mermaid's published regex leaves the alternation ungrouped,
// so the later C4 variants match anywhere in the text. We require a header at
// the trimmed start, the Pele tightening the brief asks for.
fn isC4(s: []const u8) bool {
    for (c4_headers) |header| {
        if (mem.startsWith(u8, s, header)) return true;
    }
    return false;
}

fn startsWithWordBoundary(s: []const u8, prefix: []const u8) bool {
    if (!mem.startsWith(u8, s, prefix)) return false;
    if (s.len == prefix.len) return true;
    return !isWordChar(s[prefix.len]);
}

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    if (s.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

fn isIshikawa(s: []const u8) bool {
    const prefix = "ishikawa";
    if (!startsWithIgnoreCase(s, prefix)) return false;
    if (s.len == prefix.len) return true;
    return !isWordChar(s[prefix.len]);
}

fn isRailroad(s: []const u8) bool {
    if (startsWithIgnoreCase(s, "railroad-beta")) return true;
    if (startsWithIgnoreCase(s, "railroad-ebnf-beta")) return true;
    if (startsWithIgnoreCase(s, "railroad-abnf-beta")) return true;
    if (startsWithIgnoreCase(s, "railroad-peg-beta")) return true;
    return false;
}

fn isCynefin(s: []const u8) bool {
    const prefix = "cynefin-beta";
    if (!mem.startsWith(u8, s, prefix)) return false;
    if (s.len == prefix.len) return true;
    const next = s[prefix.len];
    return std.ascii.isWhitespace(next) or next == ':';
}

fn isUsecase(s: []const u8) bool {
    const prefix = "usecase-beta";
    if (!mem.startsWith(u8, s, prefix)) return false;
    if (s.len == prefix.len) return true;
    return std.ascii.isWhitespace(s[prefix.len]);
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isExactError(text: []const u8) bool {
    const start: usize = trimStartIndex(text);
    var end = text.len;
    while (end > start and std.ascii.isWhitespace(text[end - 1])) end -= 1;
    return std.ascii.eqlIgnoreCase(text[start..end], "error");
}

fn trimStartIndex(text: []const u8) usize {
    var i: usize = 0;
    if (text.len >= 3 and text[0] == 0xEF and text[1] == 0xBB and text[2] == 0xBF) i = 3;
    while (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
    return i;
}

fn expectKind(text: []const u8, kind: Kind) !void {
    switch (detect(text)) {
        .diagram => |actual| try testing.expectEqual(kind, actual),
        else => return error.TestUnexpectedResult,
    }
}

fn expectTag(text: []const u8, tag: std.meta.Tag(Result)) !void {
    try testing.expectEqual(tag, std.meta.activeTag(detect(text)));
}

test "detect recognizes every kind and header variant" {
    const cases = [_]struct { text: []const u8, kind: Kind }{
        .{ .text = "flowchart-elk TD\nA-->B", .kind = .flowchart },
        .{ .text = "flowchart LR\nA-->B", .kind = .flowchart },
        .{ .text = "graph TD\nA-->B", .kind = .flowchart },
        .{ .text = "sequenceDiagram\nAlice->>Bob: hi", .kind = .sequence },
        .{ .text = "classDiagram\nclass A", .kind = .class },
        .{ .text = "classDiagram-v2\nclass A", .kind = .class },
        .{ .text = "stateDiagram\n[*] --> A", .kind = .state },
        .{ .text = "stateDiagram-v2\n[*] --> A", .kind = .state },
        .{ .text = "erDiagram\nA ||--o{ B : has", .kind = .er },
        .{ .text = "pie\n\"A\" : 1", .kind = .pie },
        .{ .text = "piece", .kind = .pie },
        .{ .text = "gantt\ntitle X", .kind = .gantt },
        .{ .text = "journey\ntitle X", .kind = .journey },
        .{ .text = "mindmap\n  root", .kind = .mindmap },
        .{ .text = "quadrantChart\n  x-axis a --> b", .kind = .quadrant },
        .{ .text = "xychart\n  bar [1, 2]", .kind = .xychart },
        .{ .text = "xychart-beta\n  bar [1, 2]", .kind = .xychart },
        .{ .text = "gitGraph\n  commit", .kind = .git },
        .{ .text = "gitGraph:\n  commit", .kind = .git },
        .{ .text = "timeline\n  title X", .kind = .timeline },
        .{ .text = "sankey\nA,B,1", .kind = .sankey },
        .{ .text = "sankey-beta\nA,B,1", .kind = .sankey },
        .{ .text = "requirementDiagram\n  x", .kind = .requirement },
        .{ .text = "requirement\n  x", .kind = .requirement },
        .{ .text = "C4Context\n  x", .kind = .c4 },
        .{ .text = "C4Container\n  x", .kind = .c4 },
        .{ .text = "C4Component\n  x", .kind = .c4 },
        .{ .text = "C4Dynamic\n  x", .kind = .c4 },
        .{ .text = "C4Deployment\n  x", .kind = .c4 },
        .{ .text = "block\n  columns 1", .kind = .block },
        .{ .text = "block-beta\n  columns 1", .kind = .block },
        .{ .text = "packet\n  0-15: \"A\"", .kind = .packet },
        .{ .text = "packet-beta\n  0-15: \"A\"", .kind = .packet },
        .{ .text = "radar-beta\n  axis a", .kind = .radar },
        .{ .text = "treemap\n  \"A\"", .kind = .treemap },
        .{ .text = "treemap-beta\n  \"A\"", .kind = .treemap },
        .{ .text = "architecture\n  group a", .kind = .architecture },
        .{ .text = "architecture-beta\n  group a", .kind = .architecture },
        .{ .text = "kanban\n  Todo", .kind = .kanban },
        .{ .text = "ishikawa-beta\n  A", .kind = .ishikawa },
        .{ .text = "ISHIKAWA\n  A", .kind = .ishikawa },
        .{ .text = "railroad-beta\n  A", .kind = .railroad },
        .{ .text = "railroad-ebnf-beta\n  A", .kind = .railroad },
        .{ .text = "railroad-abnf-beta\n  A", .kind = .railroad },
        .{ .text = "railroad-peg-beta\n  A", .kind = .railroad },
        .{ .text = "RAILROAD-EBNF-BETA\n  A", .kind = .railroad },
        .{ .text = "swimlane-beta LR\n  A", .kind = .swimlane },
        .{ .text = "usecase-beta\n  A", .kind = .usecase },
        .{ .text = "venn-beta\n  set A", .kind = .venn },
        .{ .text = "wardley-beta\n  A", .kind = .wardley },
        .{ .text = "WARDLEY-BETA\n  A", .kind = .wardley },
        .{ .text = "cynefin-beta\n  A", .kind = .cynefin },
        .{ .text = "cynefin-beta: x", .kind = .cynefin },
        .{ .text = "eventmodeling\n  A", .kind = .eventmodeling },
        .{ .text = "agentflow-beta TB\n  A", .kind = .agentflow },
        .{ .text = "info", .kind = .info },
        .{ .text = "info showInfo", .kind = .info },
        .{ .text = "information", .kind = .info },
        .{ .text = "treeView-beta\n  A", .kind = .treeview },
        .{ .text = "\n\t flowchart LR\nA-->B", .kind = .flowchart },
        .{ .text = "  C4Container\n  x", .kind = .c4 },
    };
    for (cases) |case| try expectKind(case.text, case.kind);
}

test "detect matches prefix quirks and word boundaries" {
    try expectKind("graphics", .flowchart);
    try expectKind("sequenceDiagramFoo", .sequence);
    try expectKind("requirementFoo", .requirement);
    try expectKind("blockx", .block);
    try expectKind("packetx", .packet);
    try expectKind("xychartx", .xychart);
    try expectKind("sankeyx", .sankey);
    try expectKind("treemap-beta", .treemap);
    try expectKind("ishikawa-beta2", .ishikawa);
    try expectKind("ishikawa!", .ishikawa);
    try expectKind("agentflow-beta-x", .agentflow);
    try expectKind("swimlane-beta-x", .swimlane);
    try expectKind("wardley-betax", .wardley);
    try expectKind("cynefin-beta\t", .cynefin);
    try expectKind("usecase-beta ", .usecase);
    try expectKind("usecase-beta\n", .usecase);
    try expectKind("usecase-beta", .usecase);
    try expectTag("ishikawax", .unknown);
    try expectTag("agentflow-betas", .unknown);
    try expectTag("swimlane-betas", .unknown);
    try expectTag("usecase-beta:", .unknown);
    try expectTag("usecase-betax", .unknown);
    try expectTag("cynefin-beta2", .unknown);
    try expectTag("CYNEFIN-BETA", .unknown);
    try expectTag("radar", .unknown);
    try expectTag("treeView", .unknown);
    try expectTag("treeview-beta", .unknown);
    try expectTag("VENN-BETA", .unknown);
    try expectTag("hello C4Container", .unknown);
    try expectTag("c4context", .unknown);
    try expectKind("flowchart2", .flowchart);
}

test "detect handles pseudo diagram types and unknown text" {
    try expectTag("error", .error_diagram);
    try expectTag(" ERROR \n", .error_diagram);
    try expectTag("error\nflowchart LR", .unknown);
    try expectTag("---", .malformed_frontmatter);
    try expectTag("  \n ---\ntitle: x", .malformed_frontmatter);
    try expectTag("---\nflowchart LR", .malformed_frontmatter);
    try expectTag("", .unknown);
    try expectTag("   \n\t", .unknown);
    try expectTag("not a diagram", .unknown);
    try expectKind("\xEF\xBB\xBFflowchart LR", .flowchart);
    try expectTag("\xEF\xBB\xBFerror", .error_diagram);
}

test "detect flags unclosed frontmatter left by preprocess" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const source = "---\ntitle: Broken\nflowchart LR\n";
    const pre = try preprocess.run(arena_state.allocator(), source);
    try expectTag(pre.text, .malformed_frontmatter);
}

const DocFile = struct {
    file: []const u8,
    kind: Kind,
};

const doc_files = [_]DocFile{
    .{ .file = "agentflow-docs.json", .kind = .agentflow },
    .{ .file = "architecture-docs.json", .kind = .architecture },
    .{ .file = "block-docs.json", .kind = .block },
    .{ .file = "c4-docs.json", .kind = .c4 },
    .{ .file = "class-docs.json", .kind = .class },
    .{ .file = "cynefin-docs.json", .kind = .cynefin },
    .{ .file = "er-docs.json", .kind = .er },
    .{ .file = "eventmodeling-docs.json", .kind = .eventmodeling },
    .{ .file = "flowchart-docs.json", .kind = .flowchart },
    .{ .file = "gantt-docs.json", .kind = .gantt },
    .{ .file = "git-docs.json", .kind = .git },
    .{ .file = "info-docs.json", .kind = .info },
    .{ .file = "ishikawa-docs.json", .kind = .ishikawa },
    .{ .file = "journey-docs.json", .kind = .journey },
    .{ .file = "kanban-docs.json", .kind = .kanban },
    .{ .file = "mindmap-docs.json", .kind = .mindmap },
    .{ .file = "packet-docs.json", .kind = .packet },
    .{ .file = "pie-docs.json", .kind = .pie },
    .{ .file = "quadrant-docs.json", .kind = .quadrant },
    .{ .file = "radar-docs.json", .kind = .radar },
    .{ .file = "railroad-docs.json", .kind = .railroad },
    .{ .file = "requirement-docs.json", .kind = .requirement },
    .{ .file = "sankey-docs.json", .kind = .sankey },
    .{ .file = "sequence-docs.json", .kind = .sequence },
    .{ .file = "state-docs.json", .kind = .state },
    .{ .file = "swimlane-docs.json", .kind = .swimlane },
    .{ .file = "timeline-docs.json", .kind = .timeline },
    .{ .file = "treemap-docs.json", .kind = .treemap },
    .{ .file = "treeview-docs.json", .kind = .treeview },
    .{ .file = "usecase-docs.json", .kind = .usecase },
    .{ .file = "venn-docs.json", .kind = .venn },
    .{ .file = "wardley-docs.json", .kind = .wardley },
    .{ .file = "xychart-docs.json", .kind = .xychart },
};

test "corpus: all 522 docs examples preprocess and detect" {
    const gpa = testing.allocator;
    var total: usize = 0;
    for (doc_files) |entry| {
        var path_buf: [128]u8 = undefined;
        const path = try mem.print(&path_buf, "corpus/mermaid-12.1.0/docs/{s}", .{entry.file});
        const bytes = try Io.Dir.cwd().readFileAlloc(
            testing.io,
            path,
            gpa,
            .limited(1 << 20),
        );
        defer gpa.free(bytes);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
        const items = parsed.array.items;
        try testing.expect(items.len > 0);
        for (items) |item| {
            const source = item.string;
            const pre = try preprocess.run(arena, source);
            switch (detect(pre.text)) {
                .diagram => |kind| try testing.expectEqual(entry.kind, kind),
                else => return error.TestUnexpectedResult,
            }
            total += 1;
        }
    }
    try testing.expectEqual(@as(usize, 522), total);
}
