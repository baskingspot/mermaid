//! Architecture-beta diagram module: parser, model, layout, and `renderScene`.
//!
//! Syntax follows `mermaid@12.1.0` `architecture-beta` (Langium grammar):
//! `group`, `service`, and `junction` declarations with optional icons, labels,
//! and `in <group>` parents; `align row|column` hints; and anchor-directed
//! edges `<id>:<side> -- <side>:<id>` with optional `-->`/`<--` arrowheads,
//! inline `-[label]-` labels, and `{group}` boundary suffixes.
//!
//! Placement uses a deterministic hierarchical grid driven by edge ports and
//! align hints, mirroring Mermaid's spatial-map model: an edge `a:R -- L:b`
//! puts `b` to the right of `a`, nested groups are sized around their members,
//! and disconnected components are shelf-packed. Edges route orthogonally
//! between the specified anchor sides with explicit arrowhead paths. Every
//! allocation lives in `arena`; the model borrows `text` and the scene borrows
//! arena storage.

const std = @import("std");
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg = @import("../svg.zig");
const theme = @import("../theme.zig");

const service_height: f32 = 52;
const service_min_width: f32 = 120;
const service_pad_x: f32 = 10;
const icon_size: f32 = 22;
const icon_gap: f32 = 8;
const junction_size: f32 = 12;
const grid_gap_x: f32 = 56;
const grid_gap_y: f32 = 78;
const group_pad: f32 = 16;
const group_header: f32 = 28;
const group_header_pad: f32 = 10;
const group_min_width: f32 = 140;
const group_empty_height: f32 = 48;
const edge_stub: f32 = 18;
const edge_detour: f32 = 24;
const edge_stroke: f32 = 1.5;
const arrow_head_len: f32 = 9;
const arrow_head_half: f32 = 4;
const label_size_delta: f32 = 2;
const edge_label_size_delta: f32 = 3;
const line_height_factor: f32 = 1.35;
const title_size_delta: f32 = 2;
const margin_min: f32 = 14;
const slide_step_limit: i32 = 100000;

pub const Side = enum { left, right, top, bottom };

pub const Group = struct {
    id: []const u8,
    icon: ?[]const u8 = null,
    title: ?[]const u8 = null,
    parent: ?u32 = null,
};

pub const NodeKind = enum { service, junction };

pub const Node = struct {
    id: []const u8,
    kind: NodeKind,
    icon: ?[]const u8 = null,
    title: ?[]const u8 = null,
    parent: ?u32 = null,
};

pub const Edge = struct {
    lhs: u32,
    rhs: u32,
    lhs_side: Side,
    rhs_side: Side,
    lhs_into: bool,
    rhs_into: bool,
    label: ?[]const u8,

    pub fn init(lhs: u32, rhs: u32, lhs_side: Side, rhs_side: Side) Edge {
        return .{
            .lhs = lhs,
            .rhs = rhs,
            .lhs_side = lhs_side,
            .rhs_side = rhs_side,
            .lhs_into = false,
            .rhs_into = false,
            .label = null,
        };
    }
};

pub const Align = struct {
    row: bool,
    members: []const u32,
};

pub const DeclItem = union(enum) {
    node: u32,
    group: u32,
};

pub const Model = struct {
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    groups: []const Group,
    nodes: []const Node,
    edges: []const Edge,
    aligns: []const Align,
    decl_order: []const DeclItem,

    pub const empty: Model = .{
        .title = null,
        .acc_title = null,
        .acc_descr = null,
        .groups = &.{},
        .nodes = &.{},
        .edges = &.{},
        .aligns = &.{},
        .decl_order = &.{},
    };
};

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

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

const Cursor = struct {
    s: []const u8,
    i: usize = 0,

    fn skipSpaces(self: *Cursor) void {
        while (self.i < self.s.len and (self.s[self.i] == ' ' or self.s[self.i] == '\t')) {
            self.i += 1;
        }
    }

    fn atEnd(self: *Cursor) bool {
        self.skipSpaces();
        return self.i >= self.s.len;
    }

    fn peek(self: *Cursor) ?u8 {
        self.skipSpaces();
        if (self.i >= self.s.len) return null;
        return self.s[self.i];
    }

    fn parseId(self: *Cursor) ![]const u8 {
        self.skipSpaces();
        const start = self.i;
        if (self.i >= self.s.len) return error.InvalidSyntax;
        const first = self.s[self.i];
        if (!isIdStart(first)) return error.InvalidSyntax;
        self.i += 1;
        while (self.i < self.s.len and isIdChar(self.s[self.i])) self.i += 1;
        return self.s[start..self.i];
    }

    fn parseIcon(self: *Cursor) !?[]const u8 {
        if (self.peek() != '(') return null;
        self.i += 1;
        const start = self.i;
        while (self.i < self.s.len and self.s[self.i] != ')') self.i += 1;
        if (self.i >= self.s.len) return error.InvalidSyntax;
        const value = mem.trim(u8, self.s[start..self.i], " \t");
        self.i += 1;
        return if (value.len == 0) null else value;
    }

    fn parseLabel(self: *Cursor, arena: Allocator) !?[]const u8 {
        if (self.peek() != '[') return null;
        self.i += 1;
        self.skipSpaces();
        var value: []const u8 = undefined;
        if (self.i < self.s.len and (self.s[self.i] == '"' or self.s[self.i] == '\'')) {
            const quote = self.s[self.i];
            self.i += 1;
            const start = self.i;
            while (self.i < self.s.len) {
                if (self.s[self.i] == '\\' and self.i + 1 < self.s.len) {
                    self.i += 2;
                    continue;
                }
                if (self.s[self.i] == quote) break;
                self.i += 1;
            }
            if (self.i >= self.s.len) return error.InvalidSyntax;
            value = self.s[start..self.i];
            self.i += 1;
            self.skipSpaces();
            if (self.i >= self.s.len or self.s[self.i] != ']') return error.InvalidSyntax;
            self.i += 1;
            value = try unescapeLabel(arena, value);
        } else {
            const start = self.i;
            while (self.i < self.s.len and self.s[self.i] != ']') self.i += 1;
            if (self.i >= self.s.len) return error.InvalidSyntax;
            value = mem.trim(u8, self.s[start..self.i], " \t");
            self.i += 1;
        }
        const trimmed = mem.trim(u8, value, " \t");
        return if (trimmed.len == 0) null else trimmed;
    }

    fn expectChar(self: *Cursor, byte: u8) !void {
        self.skipSpaces();
        if (self.i >= self.s.len or self.s[self.i] != byte) return error.InvalidSyntax;
        self.i += 1;
    }

    fn acceptWord(self: *Cursor, word: []const u8) bool {
        self.skipSpaces();
        if (!mem.startsWith(u8, self.s[self.i..], word)) return false;
        const after = self.i + word.len;
        if (after < self.s.len and isIdChar(self.s[after])) return false;
        self.i = after;
        return true;
    }
};

const EntryKind = enum { node, group };
const Entry = struct { kind: EntryKind, index: u32 };

const Parser = struct {
    arena: Allocator,
    lines: LineIterator,
    groups: std.ArrayList(Group) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    aligns: std.ArrayList(Align) = .empty,
    decl_order: std.ArrayList(DeclItem) = .empty,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    header_seen: bool = false,
    model: Model = .empty,

    fn run(self: *Parser) !void {
        while (self.lines.next()) |raw_line| {
            const line = mem.trim(u8, stripComment(raw_line), " \t\r");
            if (line.len == 0) continue;
            if (!self.header_seen) {
                try self.parseHeader(line);
                continue;
            }
            if (try self.other(line)) continue;
            if (keywordRest(line, "group")) |rest| {
                try self.parseGroup(rest);
                continue;
            }
            if (keywordRest(line, "service")) |rest| {
                try self.parseService(rest);
                continue;
            }
            if (keywordRest(line, "junction")) |rest| {
                try self.parseJunction(rest);
                continue;
            }
            if (keywordRest(line, "align")) |rest| {
                try self.parseAlign(rest);
                continue;
            }
            try self.parseEdge(line);
        }
        if (!self.header_seen) return error.InvalidSyntax;
    }

    fn parseHeader(self: *Parser, line: []const u8) !void {
        var rest: []const u8 = "";
        if (mem.startsWith(u8, line, "architecture-beta")) {
            rest = line["architecture-beta".len..];
            if (rest.len > 0 and !isSpace(rest[0])) return error.InvalidSyntax;
        } else if (mem.startsWith(u8, line, "architecture")) {
            rest = line["architecture".len..];
            if (rest.len > 0 and !isSpace(rest[0])) return error.InvalidSyntax;
        } else {
            return error.InvalidSyntax;
        }
        self.header_seen = true;
        const trailing = mem.trim(u8, rest, " \t");
        if (trailing.len == 0) return;
        const title_rest = keywordRest(trailing, "title") orelse return error.InvalidSyntax;
        self.model.title = try nonEmpty(self.arena, title_rest);
    }

    fn other(self: *Parser, line: []const u8) !bool {
        if (keywordColonRest(line, "accTitle")) |rest| {
            self.model.acc_title = try nonEmpty(self.arena, stripColon(rest));
            return true;
        }
        if (keywordColonRest(line, "accDescr")) |rest| {
            if (rest.len > 0 and rest[0] == '{') {
                self.model.acc_descr = try self.parseDescrBlock(rest[1..]);
            } else {
                self.model.acc_descr = try nonEmpty(self.arena, stripColon(rest));
            }
            return true;
        }
        if (keywordRest(line, "title")) |rest| {
            self.model.title = try nonEmpty(self.arena, rest);
            return true;
        }
        return false;
    }

    fn parseDescrBlock(self: *Parser, first: []const u8) !?[]const u8 {
        var buffer: std.ArrayList(u8) = .empty;
        if (mem.findScalar(u8, first, '}')) |close| {
            const result = try nonEmpty(self.arena, mem.trim(u8, first[0..close], " \t"));
            return result;
        }
        try appendBlockLine(self.arena, &buffer, mem.trim(u8, first, " \t"));
        while (self.lines.next()) |raw_line| {
            const line = mem.trim(u8, stripComment(raw_line), " \t\r");
            if (mem.findScalar(u8, line, '}')) |close| {
                try appendBlockLine(self.arena, &buffer, mem.trim(u8, line[0..close], " \t"));
                if (buffer.items.len == 0) return null;
                const result = try buffer.toOwnedSlice(self.arena);
                return result;
            }
            try appendBlockLine(self.arena, &buffer, line);
        }
        return error.InvalidSyntax;
    }

    fn parseGroup(self: *Parser, rest: []const u8) !void {
        var cursor: Cursor = .{ .s = rest };
        const id = try cursor.parseId();
        try validateId(id);
        const icon = try cursor.parseIcon();
        const title = try cursor.parseLabel(self.arena);
        const parent = try self.parseParent(&cursor);
        if (!cursor.atEnd()) return error.InvalidSyntax;
        try self.ensureUnique(id);
        const index: u32 = @intCast(self.groups.items.len);
        try self.groups.append(self.arena, .{
            .id = id,
            .icon = icon,
            .title = title,
            .parent = parent,
        });
        try self.entries.put(self.arena, id, .{ .kind = .group, .index = index });
        try self.decl_order.append(self.arena, .{ .group = index });
    }

    fn parseService(self: *Parser, rest: []const u8) !void {
        var cursor: Cursor = .{ .s = rest };
        const id = try cursor.parseId();
        try validateId(id);
        const icon = try cursor.parseIcon();
        const title = try cursor.parseLabel(self.arena);
        const parent = try self.parseParent(&cursor);
        if (!cursor.atEnd()) return error.InvalidSyntax;
        try self.ensureUnique(id);
        const index: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.arena, .{
            .id = id,
            .kind = .service,
            .icon = icon,
            .title = title,
            .parent = parent,
        });
        try self.entries.put(self.arena, id, .{ .kind = .node, .index = index });
        try self.decl_order.append(self.arena, .{ .node = index });
    }

    fn parseJunction(self: *Parser, rest: []const u8) !void {
        var cursor: Cursor = .{ .s = rest };
        const id = try cursor.parseId();
        try validateId(id);
        const parent = try self.parseParent(&cursor);
        if (!cursor.atEnd()) return error.InvalidSyntax;
        try self.ensureUnique(id);
        const index: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.arena, .{
            .id = id,
            .kind = .junction,
            .parent = parent,
        });
        try self.entries.put(self.arena, id, .{ .kind = .node, .index = index });
        try self.decl_order.append(self.arena, .{ .node = index });
    }

    fn parseParent(self: *Parser, cursor: *Cursor) !?u32 {
        if (cursor.atEnd()) return null;
        if (!cursor.acceptWord("in")) return error.InvalidSyntax;
        const parent_id = try cursor.parseId();
        const entry = self.entries.get(parent_id) orelse return error.UnknownGroup;
        if (entry.kind != .group) return error.InvalidParent;
        return entry.index;
    }

    fn ensureUnique(self: *Parser, id: []const u8) !void {
        if (self.entries.contains(id)) return error.DuplicateId;
    }

    fn parseAlign(self: *Parser, rest: []const u8) !void {
        var cursor: Cursor = .{ .s = rest };
        const direction = try cursor.parseId();
        const row = if (mem.eql(u8, direction, "row"))
            true
        else if (mem.eql(u8, direction, "column"))
            false
        else
            return error.InvalidSyntax;
        var members: std.ArrayList(u32) = .empty;
        while (!cursor.atEnd()) {
            const id = try cursor.parseId();
            const entry = self.entries.get(id) orelse return error.UnknownAlignMember;
            if (entry.kind != .node) return error.UnknownAlignMember;
            for (members.items) |existing| {
                if (existing == entry.index) return error.DuplicateAlignMember;
            }
            try members.append(self.arena, entry.index);
        }
        if (members.items.len < 2) return error.InvalidAlign;
        try self.aligns.append(self.arena, .{
            .row = row,
            .members = try members.toOwnedSlice(self.arena),
        });
    }

    fn parseEdge(self: *Parser, line: []const u8) !void {
        var cursor: Cursor = .{ .s = line };
        const lhs_id = try cursor.parseId();
        const lhs_group = try parseGroupSuffix(&cursor);
        try cursor.expectChar(':');
        const lhs_side = try parseSide(&cursor);
        const lhs_into = parseInto(&cursor);
        cursor.skipSpaces();
        const label = try parseEdgeLabel(self.arena, &cursor);
        cursor.skipSpaces();
        const rhs_into = parseInto(&cursor);
        cursor.skipSpaces();
        const rhs_side = try parseSide(&cursor);
        try cursor.expectChar(':');
        const rhs_id = try cursor.parseId();
        const rhs_group = try parseGroupSuffix(&cursor);
        if (!cursor.atEnd()) return error.InvalidSyntax;

        const lhs = try self.edgeNode(lhs_id);
        const rhs = try self.edgeNode(rhs_id);
        if (lhs_group or rhs_group) {
            const lhs_parent = self.nodes.items[lhs].parent;
            const rhs_parent = self.nodes.items[rhs].parent;
            if (sameOptional(lhs_parent, rhs_parent)) return error.InvalidGroupTraversal;
        }
        try self.edges.append(self.arena, .{
            .lhs = lhs,
            .rhs = rhs,
            .lhs_side = lhs_side,
            .rhs_side = rhs_side,
            .lhs_into = lhs_into,
            .rhs_into = rhs_into,
            .label = label,
        });
    }

    fn edgeNode(self: *Parser, id: []const u8) !u32 {
        const entry = self.entries.get(id) orelse return error.UnknownNode;
        if (entry.kind == .group) return error.InvalidEdgeGroup;
        return entry.index;
    }

    fn finish(self: *Parser) !Model {
        var model = self.model;
        model.groups = try self.groups.toOwnedSlice(self.arena);
        model.nodes = try self.nodes.toOwnedSlice(self.arena);
        model.edges = try self.edges.toOwnedSlice(self.arena);
        model.aligns = try self.aligns.toOwnedSlice(self.arena);
        model.decl_order = try self.decl_order.toOwnedSlice(self.arena);
        return model;
    }
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var parser: Parser = .{ .arena = arena, .lines = .{ .rest = text } };
    try parser.run();
    return parser.finish();
}

fn parseGroupSuffix(cursor: *Cursor) !bool {
    cursor.skipSpaces();
    if (cursor.i >= cursor.s.len or cursor.s[cursor.i] != '{') return false;
    const start = cursor.i + 1;
    const end = mem.findScalarPos(u8, cursor.s, start, '}') orelse return error.InvalidSyntax;
    const word = mem.trim(u8, cursor.s[start..end], " \t");
    if (!mem.eql(u8, word, "group")) return error.InvalidSyntax;
    cursor.i = end + 1;
    return true;
}

fn parseSide(cursor: *Cursor) !Side {
    cursor.skipSpaces();
    if (cursor.i >= cursor.s.len) return error.InvalidSyntax;
    const byte = cursor.s[cursor.i];
    cursor.i += 1;
    return switch (byte) {
        'L' => .left,
        'R' => .right,
        'T' => .top,
        'B' => .bottom,
        else => error.InvalidSyntax,
    };
}

fn parseInto(cursor: *Cursor) bool {
    cursor.skipSpaces();
    if (cursor.i >= cursor.s.len) return false;
    const byte = cursor.s[cursor.i];
    if (byte != '<' and byte != '>') return false;
    cursor.i += 1;
    return true;
}

fn parseEdgeLabel(arena: Allocator, cursor: *Cursor) !?[]const u8 {
    if (cursor.i >= cursor.s.len or cursor.s[cursor.i] != '-') return error.InvalidSyntax;
    if (cursor.i + 1 < cursor.s.len and cursor.s[cursor.i + 1] == '-') {
        cursor.i += 2;
        return null;
    }
    cursor.i += 1;
    cursor.skipSpaces();
    if (cursor.i >= cursor.s.len or cursor.s[cursor.i] != '[') return error.InvalidSyntax;
    const label = try cursor.parseLabel(arena);
    cursor.skipSpaces();
    if (cursor.i >= cursor.s.len or cursor.s[cursor.i] != '-') return error.InvalidSyntax;
    cursor.i += 1;
    return label;
}

fn validateId(id: []const u8) !void {
    const reserved = [_][]const u8{ "align", "row", "column", "group", "service", "junction" };
    for (reserved) |word| {
        if (mem.eql(u8, id, word)) return error.InvalidSyntax;
    }
}

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn isIdStart(byte: u8) bool {
    return (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or
        (byte >= '0' and byte <= '9') or byte == '_';
}

fn isIdChar(byte: u8) bool {
    return isIdStart(byte) or byte == '-';
}

fn sameOptional(a: ?u32, b: ?u32) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return a.? == b.?;
}

fn unescapeLabel(arena: Allocator, raw: []const u8) ![]const u8 {
    if (mem.findScalar(u8, raw, '\\') == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
            try out.append(arena, raw[i]);
        } else {
            try out.append(arena, raw[i]);
        }
    }
    const result = try out.toOwnedSlice(arena);
    return result;
}

fn stripComment(line: []const u8) []const u8 {
    var quote: u8 = 0;
    var in_label = false;
    var i: usize = 0;
    while (i < line.len) {
        const byte = line[i];
        if (quote != 0) {
            if (byte == quote) quote = 0;
            i += 1;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            quote = byte;
            i += 1;
            continue;
        }
        if (byte == '[') in_label = true;
        if (byte == ']') in_label = false;
        if (!in_label and byte == '%' and i + 1 < line.len and line[i + 1] == '%') {
            return line[0..i];
        }
        i += 1;
    }
    return line;
}

fn keywordRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    if (line.len == word.len) return "";
    const next = line[word.len];
    if (next != ' ' and next != '\t') return null;
    return mem.trim(u8, line[word.len..], " \t");
}

fn keywordColonRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    if (line.len == word.len) return "";
    const next = line[word.len];
    if (next != ' ' and next != '\t' and next != ':') return null;
    return mem.trim(u8, line[word.len..], " \t");
}

fn stripColon(rest: []const u8) []const u8 {
    const trimmed = mem.trim(u8, rest, " \t");
    if (trimmed.len > 0 and trimmed[0] == ':') return mem.trim(u8, trimmed[1..], " \t");
    return trimmed;
}

fn nonEmpty(arena: Allocator, value: []const u8) !?[]const u8 {
    const trimmed = mem.trim(u8, value, " \t");
    if (trimmed.len == 0) return null;
    const copy = try arena.dupe(u8, trimmed);
    return copy;
}

fn appendBlockLine(arena: Allocator, buffer: *std.ArrayList(u8), line: []const u8) !void {
    if (line.len == 0) return;
    if (buffer.items.len > 0) try buffer.append(arena, '\n');
    try buffer.appendSlice(arena, line);
}

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------

const Link = struct {
    a: u32,
    b: u32,
    node_a: u32,
    node_b: u32,
    side_a: Side,
    side_b: Side,
};

const EdgeLabel = struct {
    text: []const u8 = "",
    rect: scene.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    size: f32 = 13,
    line_h: f32 = 17.5,

    fn empty(self: *const EdgeLabel) bool {
        return self.text.len == 0;
    }
};

const Bounds = struct {
    min_x: f32 = math.inf(f32),
    min_y: f32 = math.inf(f32),
    max_x: f32 = -math.inf(f32),
    max_y: f32 = -math.inf(f32),

    fn includePoint(self: *Bounds, p: scene.Point) void {
        self.min_x = @min(self.min_x, p.x);
        self.min_y = @min(self.min_y, p.y);
        self.max_x = @max(self.max_x, p.x);
        self.max_y = @max(self.max_y, p.y);
    }

    fn includeRect(self: *Bounds, r: scene.Rect) void {
        self.includePoint(.{ .x = r.x, .y = r.y });
        self.includePoint(.{ .x = r.x + r.w, .y = r.y + r.h });
    }

    fn empty(self: *const Bounds) bool {
        return self.min_x > self.max_x;
    }
};

const Layouter = struct {
    arena: Allocator,
    m: *const Model,
    opts: Options,
    th: theme.Theme,
    n_nodes: u32 = 0,
    n_groups: u32 = 0,
    root: u32 = 0,

    parent_container: []u32 = &.{},
    item_w: []i32 = &.{},
    item_h: []i32 = &.{},
    rel_x: []i32 = &.{},
    rel_y: []i32 = &.{},
    placed: []bool = &.{},
    child_start: []u32 = &.{},
    child_items: []u32 = &.{},
    links: []Link = &.{},
    adj_start: []u32 = &.{},
    adj_links: []u32 = &.{},
    depth: []u32 = &.{},
    abs_x: []i32 = &.{},
    abs_y: []i32 = &.{},
    root_w: i32 = 0,
    root_h: i32 = 0,

    node_rect: []scene.Rect = &.{},
    node_label: [][]const u8 = &.{},
    group_rect: []scene.Rect = &.{},
    edge_points: [][]const scene.Point = &.{},
    edge_labels: []EdgeLabel = &.{},
};

pub fn layout(arena: Allocator, model: *const Model, opts: Options) !scene.Scene {
    if (model.edges.len > opts.limits.max_edges) return error.TooManyEdges;
    var l: Layouter = .{
        .arena = arena,
        .m = model,
        .opts = opts,
        .th = opts.theme,
        .n_nodes = @intCast(model.nodes.len),
        .n_groups = @intCast(model.groups.len),
    };
    l.root = l.n_groups;
    try initGrid(&l);
    try buildLinks(&l);
    try layoutAllContainers(&l);
    computeAbsolute(&l);
    try computePixelRects(&l);
    try routeEdges(&l);
    const result = try emit(&l);
    return result;
}

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, &model, opts);
}

fn initGrid(l: *Layouter) !void {
    const total: usize = @as(usize, l.n_nodes) + @as(usize, l.n_groups);
    const containers: usize = @as(usize, l.n_groups) + 1;
    l.parent_container = try l.arena.alloc(u32, total);
    l.item_w = try l.arena.alloc(i32, total);
    l.item_h = try l.arena.alloc(i32, total);
    l.rel_x = try l.arena.alloc(i32, total);
    l.rel_y = try l.arena.alloc(i32, total);
    l.placed = try l.arena.alloc(bool, total);
    l.abs_x = try l.arena.alloc(i32, total);
    l.abs_y = try l.arena.alloc(i32, total);

    for (0..total) |item| {
        const value: u32 = @intCast(item);
        l.parent_container[item] = if (value < l.n_nodes)
            (l.m.nodes[value].parent orelse l.root)
        else
            (l.m.groups[value - l.n_nodes].parent orelse l.root);
        l.item_w[item] = 1;
        l.item_h[item] = 1;
        l.rel_x[item] = 0;
        l.rel_y[item] = 0;
        l.placed[item] = false;
    }

    l.child_start = try l.arena.alloc(u32, containers + 1);
    @memset(l.child_start, 0);
    for (l.m.decl_order) |decl| {
        const item = declItemId(l, decl);
        l.child_start[l.parent_container[item] + 1] += 1;
    }
    for (0..containers) |c| l.child_start[c + 1] += l.child_start[c];
    l.child_items = try l.arena.alloc(u32, total);
    const cursor: []u32 = try l.arena.alloc(u32, containers);
    @memcpy(cursor, l.child_start[0..containers]);
    for (l.m.decl_order) |decl| {
        const item = declItemId(l, decl);
        const parent = l.parent_container[item];
        l.child_items[cursor[parent]] = item;
        cursor[parent] += 1;
    }

    l.depth = try l.arena.alloc(u32, containers);
    l.depth[l.root] = 0;
    for (0..l.n_groups) |g| {
        const parent = l.m.groups[g].parent orelse l.root;
        if (parent != l.root and parent >= g) return error.InvalidModel;
        l.depth[g] = l.depth[parent] + 1;
    }
}

fn declItemId(l: *const Layouter, decl: DeclItem) u32 {
    return switch (decl) {
        .node => |index| index,
        .group => |index| l.n_nodes + index,
    };
}

fn nodeParentContainer(l: *const Layouter, node: u32) u32 {
    return l.m.nodes[node].parent orelse l.root;
}

fn containerParent(l: *const Layouter, container: u32) u32 {
    if (container == l.root) return l.root;
    return l.m.groups[container].parent orelse l.root;
}

fn lcaContainer(l: *const Layouter, node_a: u32, node_b: u32) u32 {
    var ca = nodeParentContainer(l, node_a);
    var cb = nodeParentContainer(l, node_b);
    while (l.depth[ca] > l.depth[cb]) ca = containerParent(l, ca);
    while (l.depth[cb] > l.depth[ca]) cb = containerParent(l, cb);
    while (ca != cb) {
        ca = containerParent(l, ca);
        cb = containerParent(l, cb);
    }
    return ca;
}

fn directChildItem(l: *const Layouter, container: u32, node: u32) u32 {
    var item: u32 = node;
    while (l.parent_container[item] != container) {
        const parent = l.parent_container[item];
        item = l.n_nodes + parent;
    }
    return item;
}

fn appendPairLink(
    l: *Layouter,
    links: *std.ArrayList(Link),
    node_a: u32,
    node_b: u32,
    side_a: Side,
    side_b: Side,
) !void {
    if (node_a == node_b) return;
    const container = lcaContainer(l, node_a, node_b);
    const item_a = directChildItem(l, container, node_a);
    const item_b = directChildItem(l, container, node_b);
    if (item_a == item_b) return;
    try links.append(l.arena, .{
        .a = item_a,
        .b = item_b,
        .node_a = node_a,
        .node_b = node_b,
        .side_a = side_a,
        .side_b = side_b,
    });
}

fn buildLinks(l: *Layouter) !void {
    var links: std.ArrayList(Link) = .empty;
    for (l.m.aligns) |hint| {
        for (hint.members[1..], 0..) |member, index| {
            const previous = hint.members[index];
            if (hint.row) {
                try appendPairLink(l, &links, previous, member, .right, .left);
            } else {
                try appendPairLink(l, &links, previous, member, .bottom, .top);
            }
        }
    }
    for (l.m.edges) |edge| {
        if (edge.lhs_side == edge.rhs_side) continue;
        try appendPairLink(l, &links, edge.lhs, edge.rhs, edge.lhs_side, edge.rhs_side);
    }
    for (l.m.edges) |edge| {
        if (edge.lhs_side != edge.rhs_side) continue;
        try appendPairLink(l, &links, edge.lhs, edge.rhs, edge.lhs_side, edge.rhs_side);
    }
    l.links = try links.toOwnedSlice(l.arena);
    try buildAdjacency(l);
}

fn buildAdjacency(l: *Layouter) !void {
    const total: usize = @as(usize, l.n_nodes) + @as(usize, l.n_groups);
    l.adj_start = try l.arena.alloc(u32, total + 1);
    @memset(l.adj_start, 0);
    for (l.links) |link| {
        l.adj_start[link.a + 1] += 1;
        l.adj_start[link.b + 1] += 1;
    }
    for (0..total) |item| l.adj_start[item + 1] += l.adj_start[item];
    const total_degree = l.adj_start[total];
    l.adj_links = try l.arena.alloc(u32, total_degree);
    const cursor: []u32 = try l.arena.alloc(u32, total);
    @memcpy(cursor, l.adj_start[0..total]);
    for (l.links, 0..) |link, index| {
        l.adj_links[cursor[link.a]] = @intCast(index);
        cursor[link.a] += 1;
        l.adj_links[cursor[link.b]] = @intCast(index);
        cursor[link.b] += 1;
    }
}

fn layoutAllContainers(l: *Layouter) !void {
    var group_index: u32 = l.n_groups;
    while (group_index > 0) {
        group_index -= 1;
        try layoutContainer(l, group_index);
    }
    try layoutContainer(l, l.root);
}

fn childrenOf(l: *const Layouter, container: u32) []const u32 {
    return l.child_items[l.child_start[container]..l.child_start[container + 1]];
}

fn layoutContainer(l: *Layouter, container: u32) !void {
    const children = childrenOf(l, container);
    if (children.len == 0) {
        if (container != l.root) {
            l.item_w[l.n_nodes + container] = 1;
            l.item_h[l.n_nodes + container] = 1;
        }
        return;
    }
    var component_items: std.ArrayList(u32) = .empty;
    var component_starts: std.ArrayList(u32) = .empty;
    try component_starts.append(l.arena, 0);
    for (children) |first| {
        if (l.placed[first]) continue;
        try placeComponent(l, children, first, &component_items);
        try component_starts.append(l.arena, @intCast(component_items.items.len));
    }
    try packComponents(l, component_items.items, component_starts.items);
    var extent_w: i32 = 0;
    var extent_h: i32 = 0;
    for (children) |item| {
        extent_w = @max(extent_w, l.rel_x[item] + l.item_w[item]);
        extent_h = @max(extent_h, l.rel_y[item] + l.item_h[item]);
    }
    if (container == l.root) {
        l.root_w = extent_w;
        l.root_h = extent_h;
    } else {
        l.item_w[l.n_nodes + container] = @max(extent_w, 1);
        l.item_h[l.n_nodes + container] = @max(extent_h, 1);
    }
}

fn placeComponent(
    l: *Layouter,
    children: []const u32,
    first: u32,
    component_items: *std.ArrayList(u32),
) !void {
    var head: usize = component_items.items.len;
    l.placed[first] = true;
    l.rel_x[first] = 0;
    l.rel_y[first] = 0;
    try component_items.append(l.arena, first);
    while (head < component_items.items.len) {
        const from = component_items.items[head];
        head += 1;
        var ai = l.adj_start[from];
        const end = l.adj_start[from + 1];
        while (ai < end) : (ai += 1) {
            const link = l.links[l.adj_links[ai]];
            const to = if (link.a == from) link.b else link.a;
            if (l.placed[to]) continue;
            try placeViaLink(l, children, from, to, link, component_items);
        }
    }
}

const Slide = struct {
    bx: i32,
    by: i32,
    dir_x: i32,
    dir_y: i32,
    perpendicular: bool,
};

fn anchorOffset(l: *const Layouter, node: u32, item: u32) struct { x: i32, y: i32 } {
    var x: i32 = 0;
    var y: i32 = 0;
    var cur: u32 = node;
    while (cur != item) {
        x += l.rel_x[cur];
        y += l.rel_y[cur];
        const parent = l.parent_container[cur];
        cur = l.n_nodes + parent;
    }
    return .{ .x = x, .y = y };
}

fn desiredPlacement(l: *const Layouter, from: u32, to: u32, link: Link) Slide {
    const forward = link.a == from;
    const sp = if (forward) link.side_a else link.side_b;
    const sq = if (forward) link.side_b else link.side_a;
    const from_node = if (forward) link.node_a else link.node_b;
    const to_node = if (forward) link.node_b else link.node_a;
    const from_offset = anchorOffset(l, from_node, from);
    const to_offset = anchorOffset(l, to_node, to);
    const nx = sideDx(sp);
    const ny = sideDy(sp);
    const sx = sideDx(sq);
    const sy = sideDy(sq);
    const fw = l.item_w[from];
    const fh = l.item_h[from];
    const tw = l.item_w[to];
    const th = l.item_h[to];
    const fx = l.rel_x[from];
    const fy = l.rel_y[from];
    const cross_x = fx + from_offset.x - to_offset.x;
    const cross_y = fy + from_offset.y - to_offset.y;
    if (sp == sq) {
        const dir_x: i32 = if (nx == 0) 1 else 0;
        const dir_y: i32 = 1 - dir_x;
        return .{
            .bx = if (dir_x > 0) fx + fw else if (dir_x < 0) fx - tw else cross_x,
            .by = if (dir_y > 0) fy + fh else if (dir_y < 0) fy - th else cross_y,
            .dir_x = dir_x,
            .dir_y = dir_y,
            .perpendicular = false,
        };
    }
    if (nx + sx == 0 and ny + sy == 0) {
        if (nx != 0) {
            return .{
                .bx = if (nx > 0) fx + fw else fx - tw,
                .by = cross_y,
                .dir_x = 0,
                .dir_y = 1,
                .perpendicular = true,
            };
        }
        return .{
            .bx = cross_x,
            .by = if (ny > 0) fy + fh else fy - th,
            .dir_x = 1,
            .dir_y = 0,
            .perpendicular = true,
        };
    }
    const shift_x = -sx;
    const shift_y = -sy;
    if (nx != 0) {
        return .{
            .bx = if (nx > 0) fx + fw else fx - tw,
            .by = cross_y + shift_y,
            .dir_x = nx,
            .dir_y = ny,
            .perpendicular = false,
        };
    }
    return .{
        .bx = cross_x + shift_x,
        .by = if (ny > 0) fy + fh else fy - th,
        .dir_x = nx,
        .dir_y = ny,
        .perpendicular = false,
    };
}

fn placeViaLink(
    l: *Layouter,
    children: []const u32,
    from: u32,
    to: u32,
    link: Link,
    component_items: *std.ArrayList(u32),
) !void {
    var slide = desiredPlacement(l, from, to, link);
    const tw = l.item_w[to];
    const th = l.item_h[to];
    if (slide.perpendicular) {
        const plus = try slideDistance(
            l,
            children,
            to,
            slide.bx,
            slide.by,
            tw,
            th,
            slide.dir_x,
            slide.dir_y,
        );
        const minus = try slideDistance(
            l,
            children,
            to,
            slide.bx,
            slide.by,
            tw,
            th,
            -slide.dir_x,
            -slide.dir_y,
        );
        if (plus <= minus) {
            slide.bx += slide.dir_x * plus;
            slide.by += slide.dir_y * plus;
        } else {
            slide.bx -= slide.dir_x * minus;
            slide.by -= slide.dir_y * minus;
        }
    } else {
        const shift = try slideDistance(
            l,
            children,
            to,
            slide.bx,
            slide.by,
            tw,
            th,
            slide.dir_x,
            slide.dir_y,
        );
        slide.bx += slide.dir_x * shift;
        slide.by += slide.dir_y * shift;
    }
    l.rel_x[to] = slide.bx;
    l.rel_y[to] = slide.by;
    l.placed[to] = true;
    try component_items.append(l.arena, to);
}

fn overlapsAny(
    l: *const Layouter,
    children: []const u32,
    skip: u32,
    x: i32,
    y: i32,
    w: i32,
    h: i32,
) bool {
    for (children) |other| {
        if (other == skip or !l.placed[other]) continue;
        const ox = l.rel_x[other];
        const oy = l.rel_y[other];
        const ow = l.item_w[other];
        const oh = l.item_h[other];
        if (x < ox + ow and ox < x + w and y < oy + oh and oy < y + h) return true;
    }
    return false;
}

fn slideDistance(
    l: *const Layouter,
    children: []const u32,
    skip: u32,
    base_x: i32,
    base_y: i32,
    w: i32,
    h: i32,
    dx: i32,
    dy: i32,
) !i32 {
    var step: i32 = 0;
    while (step <= slide_step_limit) : (step += 1) {
        const x = base_x + dx * step;
        const y = base_y + dy * step;
        if (!overlapsAny(l, children, skip, x, y, w, h)) return step;
    }
    return error.LayoutFailed;
}

fn packComponents(
    l: *Layouter,
    items: []const u32,
    starts: []const u32,
) !void {
    const count = starts.len - 1;
    if (count == 0) return;
    const min_x = try l.arena.alloc(i32, count);
    const min_y = try l.arena.alloc(i32, count);
    const comp_w = try l.arena.alloc(i32, count);
    const comp_h = try l.arena.alloc(i32, count);
    var area: f32 = 0;
    var widest: i32 = 0;
    for (0..count) |p| {
        const slice = items[starts[p]..starts[p + 1]];
        var x0: i32 = math.maxInt(i32);
        var y0: i32 = math.maxInt(i32);
        var x1: i32 = math.minInt(i32);
        var y1: i32 = math.minInt(i32);
        for (slice) |item| {
            x0 = @min(x0, l.rel_x[item]);
            y0 = @min(y0, l.rel_y[item]);
            x1 = @max(x1, l.rel_x[item] + l.item_w[item]);
            y1 = @max(y1, l.rel_y[item] + l.item_h[item]);
        }
        min_x[p] = x0;
        min_y[p] = y0;
        comp_w[p] = x1 - x0;
        comp_h[p] = y1 - y0;
        const wf: f32 = @floatFromInt(comp_w[p]);
        const hf: f32 = @floatFromInt(comp_h[p]);
        area += wf * hf;
        widest = @max(widest, comp_w[p]);
    }
    const square = math.sqrt(area * 2);
    const limit: i32 = @max(widest, @as(i32, @intFromFloat(@ceil(square))));
    var cursor_x: i32 = 0;
    var cursor_y: i32 = 0;
    var row_h: i32 = 0;
    for (0..count) |p| {
        if (cursor_x > 0 and cursor_x + comp_w[p] > limit) {
            cursor_y += row_h;
            cursor_x = 0;
            row_h = 0;
        }
        const shift_x = cursor_x - min_x[p];
        const shift_y = cursor_y - min_y[p];
        for (items[starts[p]..starts[p + 1]]) |item| {
            l.rel_x[item] += shift_x;
            l.rel_y[item] += shift_y;
        }
        cursor_x += comp_w[p];
        row_h = @max(row_h, comp_h[p]);
    }
}

fn computeAbsolute(l: *Layouter) void {
    for (0..l.n_groups) |g| {
        const item = l.n_nodes + @as(u32, @intCast(g));
        const base_x: i32 = if (l.m.groups[g].parent) |parent|
            l.abs_x[l.n_nodes + parent]
        else
            0;
        const base_y: i32 = if (l.m.groups[g].parent) |parent|
            l.abs_y[l.n_nodes + parent]
        else
            0;
        l.abs_x[item] = base_x + l.rel_x[item];
        l.abs_y[item] = base_y + l.rel_y[item];
    }
    for (0..l.n_nodes) |n| {
        const item: u32 = @intCast(n);
        const base_x: i32 = if (l.m.nodes[n].parent) |parent|
            l.abs_x[l.n_nodes + parent]
        else
            0;
        const base_y: i32 = if (l.m.nodes[n].parent) |parent|
            l.abs_y[l.n_nodes + parent]
        else
            0;
        l.abs_x[item] = base_x + l.rel_x[item];
        l.abs_y[item] = base_y + l.rel_y[item];
    }
}

fn computePixelRects(l: *Layouter) !void {
    const th = l.th;
    const label_size = th.font_size - label_size_delta;
    const service_w = try l.arena.alloc(f32, l.n_nodes);
    const service_h = try l.arena.alloc(f32, l.n_nodes);
    l.node_label = try l.arena.alloc([]const u8, l.n_nodes);
    var max_w: f32 = junction_size;
    var max_h: f32 = junction_size;
    for (l.m.nodes, 0..) |node, index| {
        const label = node.title orelse node.id;
        l.node_label[index] = label;
        if (node.kind == .service) {
            const label_w = l.opts.measurer.width(label, label_size, .{});
            const width = @max(
                service_min_width,
                2 * service_pad_x + icon_size + icon_gap + label_w,
            );
            service_w[index] = width;
            service_h[index] = service_height;
            max_w = @max(max_w, width);
            max_h = @max(max_h, service_height);
        } else {
            service_w[index] = junction_size;
            service_h[index] = junction_size;
        }
    }
    const col_pitch = max_w + grid_gap_x;
    const row_pitch = max_h + grid_gap_y;
    l.node_rect = try l.arena.alloc(scene.Rect, l.n_nodes);
    for (l.m.nodes, 0..) |node, index| {
        const cell_x: f32 = @floatFromInt(l.abs_x[index]);
        const cell_y: f32 = @floatFromInt(l.abs_y[index]);
        const w = service_w[index];
        const h = service_h[index];
        if (node.kind == .service) {
            l.node_rect[index] = .{
                .x = cell_x * col_pitch + (col_pitch - w) / 2,
                .y = cell_y * row_pitch + (row_pitch - h) / 2,
                .w = w,
                .h = h,
            };
        } else {
            l.node_rect[index] = .{
                .x = cell_x * col_pitch + col_pitch / 2 - junction_size / 2,
                .y = cell_y * row_pitch + row_pitch / 2 - junction_size / 2,
                .w = junction_size,
                .h = junction_size,
            };
        }
    }
    try computeGroupRects(l, col_pitch, row_pitch, label_size);
}

fn computeGroupRects(
    l: *Layouter,
    col_pitch: f32,
    row_pitch: f32,
    label_size: f32,
) !void {
    l.group_rect = try l.arena.alloc(scene.Rect, l.n_groups);
    var rev: usize = l.n_groups;
    while (rev > 0) {
        rev -= 1;
        const g: u32 = @intCast(rev);
        const group = l.m.groups[g];
        const label = group.title orelse group.id;
        const header_w = l.opts.measurer.width(label, label_size, .{ .bold = true });
        var bounds: Bounds = .{};
        for (l.m.nodes, 0..) |node, index| {
            if (node.parent != null and node.parent.? == g) {
                bounds.includeRect(l.node_rect[index]);
            }
        }
        const g_usize: usize = @intCast(g);
        for (l.m.groups, 0..) |child, index| {
            if (child.parent != null and child.parent.? == g) {
                if (index <= g_usize) return error.InvalidModel;
                bounds.includeRect(l.group_rect[index]);
            }
        }
        if (bounds.empty()) {
            const cell_x: f32 = @floatFromInt(l.abs_x[l.n_nodes + g]);
            const cell_y: f32 = @floatFromInt(l.abs_y[l.n_nodes + g]);
            const width = @max(group_min_width, header_w + 2 * group_header_pad + 8);
            const x = cell_x * col_pitch + (col_pitch - width) / 2;
            const y = cell_y * row_pitch + (row_pitch - group_empty_height) / 2;
            l.group_rect[g] = .{ .x = x, .y = y, .w = width, .h = group_empty_height };
        } else {
            const content_w = bounds.max_x - bounds.min_x;
            const content_h = bounds.max_y - bounds.min_y;
            const base_w = content_w + 2 * group_pad;
            const width = @max(base_w, header_w + 2 * group_header_pad + 8);
            const extra = width - base_w;
            const height = content_h + 2 * group_pad + group_header;
            l.group_rect[g] = .{
                .x = bounds.min_x - group_pad - extra / 2,
                .y = bounds.min_y - group_pad - group_header,
                .w = width,
                .h = height,
            };
        }
    }
}

fn sideDx(side: Side) i32 {
    return switch (side) {
        .left => -1,
        .right => 1,
        .top, .bottom => 0,
    };
}

fn sideDy(side: Side) i32 {
    return switch (side) {
        .top => -1,
        .bottom => 1,
        .left, .right => 0,
    };
}

fn sideNormal(side: Side) scene.Point {
    return .{
        .x = @floatFromInt(sideDx(side)),
        .y = @floatFromInt(sideDy(side)),
    };
}

fn sideAnchor(rect: scene.Rect, side: Side) scene.Point {
    const cx = rect.x + rect.w / 2;
    const cy = rect.y + rect.h / 2;
    return switch (side) {
        .left => .{ .x = rect.x, .y = cy },
        .right => .{ .x = rect.x + rect.w, .y = cy },
        .top => .{ .x = cx, .y = rect.y },
        .bottom => .{ .x = cx, .y = rect.y + rect.h },
    };
}

fn routeEdges(l: *Layouter) !void {
    l.edge_points = try l.arena.alloc([]const scene.Point, l.m.edges.len);
    l.edge_labels = try l.arena.alloc(EdgeLabel, l.m.edges.len);
    for (l.m.edges, 0..) |edge, index| {
        const from_rect = l.node_rect[edge.lhs];
        const to_rect = l.node_rect[edge.rhs];
        const points = try routeEdge(l.arena, from_rect, edge.lhs_side, to_rect, edge.rhs_side);
        l.edge_points[index] = points;
        l.edge_labels[index] = try makeEdgeLabel(l, edge, points);
    }
}

fn appendDistinct(arena: Allocator, points: *std.ArrayList(scene.Point), point: scene.Point) !void {
    if (points.items.len > 0) {
        const last = points.items[points.items.len - 1];
        if (@abs(last.x - point.x) < 0.01 and @abs(last.y - point.y) < 0.01) return;
    }
    try points.append(arena, point);
}

fn routeEdge(
    arena: Allocator,
    from_rect: scene.Rect,
    from_side: Side,
    to_rect: scene.Rect,
    to_side: Side,
) ![]const scene.Point {
    const from_anchor = sideAnchor(from_rect, from_side);
    const to_anchor = sideAnchor(to_rect, to_side);
    const from_normal = sideNormal(from_side);
    const to_normal = sideNormal(to_side);
    const p1: scene.Point = .{
        .x = from_anchor.x + from_normal.x * edge_stub,
        .y = from_anchor.y + from_normal.y * edge_stub,
    };
    const p2: scene.Point = .{
        .x = to_anchor.x + to_normal.x * edge_stub,
        .y = to_anchor.y + to_normal.y * edge_stub,
    };
    var points: std.ArrayList(scene.Point) = .empty;
    try appendDistinct(arena, &points, from_anchor);
    try appendDistinct(arena, &points, p1);
    try appendConnection(arena, &points, p1, p2, from_normal, to_normal);
    try appendDistinct(arena, &points, p2);
    try appendDistinct(arena, &points, to_anchor);
    const result = try points.toOwnedSlice(arena);
    return result;
}

fn appendConnection(
    arena: Allocator,
    points: *std.ArrayList(scene.Point),
    p1: scene.Point,
    p2: scene.Point,
    n1: scene.Point,
    n2: scene.Point,
) !void {
    const horizontal1 = n1.x != 0;
    const horizontal2 = n2.x != 0;
    if (horizontal1 and horizontal2) {
        if (n1.x + n2.x == 0 and (p2.x - p1.x) * n1.x > 0) {
            const mid_x = (p1.x + p2.x) / 2;
            try appendDistinct(arena, points, .{ .x = mid_x, .y = p1.y });
            try appendDistinct(arena, points, .{ .x = mid_x, .y = p2.y });
            return;
        }
        const detour = if (n1.x > 0)
            @max(p1.x, p2.x) + edge_detour
        else
            @min(p1.x, p2.x) - edge_detour;
        try appendDistinct(arena, points, .{ .x = detour, .y = p1.y });
        try appendDistinct(arena, points, .{ .x = detour, .y = p2.y });
        return;
    }
    if (!horizontal1 and !horizontal2) {
        if (n1.y + n2.y == 0 and (p2.y - p1.y) * n1.y > 0) {
            const mid_y = (p1.y + p2.y) / 2;
            try appendDistinct(arena, points, .{ .x = p1.x, .y = mid_y });
            try appendDistinct(arena, points, .{ .x = p2.x, .y = mid_y });
            return;
        }
        const detour = if (n1.y > 0)
            @max(p1.y, p2.y) + edge_detour
        else
            @min(p1.y, p2.y) - edge_detour;
        try appendDistinct(arena, points, .{ .x = p1.x, .y = detour });
        try appendDistinct(arena, points, .{ .x = p2.x, .y = detour });
        return;
    }
    if (horizontal1) {
        try appendDistinct(arena, points, .{ .x = p2.x, .y = p1.y });
    } else {
        try appendDistinct(arena, points, .{ .x = p1.x, .y = p2.y });
    }
}

fn makeEdgeLabel(l: *Layouter, edge: Edge, points: []const scene.Point) !EdgeLabel {
    const raw = edge.label orelse return .{};
    if (raw.len == 0) return .{};
    const th = l.th;
    const size = th.font_size - edge_label_size_delta;
    const line_h = size * line_height_factor;
    const width = l.opts.measurer.width(raw, size, .{});
    const box_w = width + 8;
    const box_h = line_h + 4;
    const mid = polylineMidpoint(points);
    const horizontal = @abs(mid.end.x - mid.start.x) >= @abs(mid.end.y - mid.start.y);
    var cx = mid.point.x;
    var cy = mid.point.y;
    if (horizontal) {
        cy -= box_h / 2 + 6;
    } else {
        cx += box_w / 2 + 8;
    }
    return .{
        .text = raw,
        .rect = .{ .x = cx - box_w / 2, .y = cy - box_h / 2, .w = box_w, .h = box_h },
        .size = size,
        .line_h = line_h,
    };
}

const Midpoint = struct { point: scene.Point, start: scene.Point, end: scene.Point };

fn polylineMidpoint(points: []const scene.Point) Midpoint {
    if (points.len == 0) {
        const zero: scene.Point = .{ .x = 0, .y = 0 };
        return .{ .point = zero, .start = zero, .end = zero };
    }
    if (points.len == 1) {
        return .{ .point = points[0], .start = points[0], .end = points[0] };
    }
    var total: f32 = 0;
    for (points[1..], 0..) |point, i| total += distance(points[i], point);
    if (total <= 0) {
        return .{ .point = points[0], .start = points[0], .end = points[points.len - 1] };
    }
    var remaining = total / 2;
    for (points[1..], 0..) |point, i| {
        const a = points[i];
        const b = point;
        const seg = distance(a, b);
        if (remaining <= seg or i + 2 == points.len) {
            const t = if (seg > 0) @min(remaining / seg, 1.0) else 0;
            return .{
                .point = .{ .x = a.x + (b.x - a.x) * t, .y = a.y + (b.y - a.y) * t },
                .start = a,
                .end = b,
            };
        }
        remaining -= seg;
    }
    return .{ .point = points[0], .start = points[0], .end = points[points.len - 1] };
}

fn distance(a: scene.Point, b: scene.Point) f32 {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    return @sqrt(dx * dx + dy * dy);
}

// ---------------------------------------------------------------------------
// Scene emission
// ---------------------------------------------------------------------------

fn emit(l: *Layouter) !scene.Scene {
    const th = l.th;
    var bounds: Bounds = .{};
    for (l.node_rect) |rect| bounds.includeRect(rect);
    for (l.group_rect) |rect| bounds.includeRect(rect);
    for (l.edge_points) |points| {
        for (points) |point| bounds.includePoint(point);
    }
    for (l.edge_labels) |label| {
        if (!label.empty()) bounds.includeRect(label.rect);
    }

    const margin = @max(th.diagram_padding, margin_min);
    const title_size = th.font_size + title_size_delta;
    const title_h: f32 = if (l.m.title != null) title_size * line_height_factor else 0;
    const title_w: f32 = if (l.m.title) |title|
        l.opts.measurer.width(title, title_size, .{ .bold = true })
    else
        0;
    const has_content = !bounds.empty();
    const content_w = if (has_content) bounds.max_x - bounds.min_x else 0;
    const content_h = if (has_content) bounds.max_y - bounds.min_y else 0;
    const total_w = @max(content_w, title_w);
    const width = @max(total_w + 2 * margin, 120);
    const height = @max(title_h + content_h + 2 * margin, 60);
    const shift_x = if (has_content)
        margin + (total_w - content_w) / 2 - bounds.min_x
    else
        margin;
    const shift_y = margin + title_h - (if (has_content) bounds.min_y else 0);

    var items: std.ArrayList(scene.Item) = .empty;
    try emitGroups(l, &items, shift_x, shift_y);
    try emitEdges(l, &items, shift_x, shift_y);
    try emitNodes(l, &items, shift_x, shift_y);
    if (l.m.title) |title| {
        try items.append(l.arena, .{ .text = .{
            .pos = .{ .x = width / 2, .y = margin + title_h / 2 },
            .text = title,
            .size = title_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } });
    }
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = width, .h = height },
        .items = try items.toOwnedSlice(l.arena),
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = l.m.acc_title orelse l.m.title,
        .desc = l.m.acc_descr,
    };
}

fn shiftRect(rect: scene.Rect, dx: f32, dy: f32) scene.Rect {
    return .{ .x = rect.x + dx, .y = rect.y + dy, .w = rect.w, .h = rect.h };
}

fn shiftPoint(point: scene.Point, dx: f32, dy: f32) scene.Point {
    return .{ .x = point.x + dx, .y = point.y + dy };
}

fn emitGroups(l: *Layouter, items: *std.ArrayList(scene.Item), dx: f32, dy: f32) !void {
    const th = l.th;
    for (l.m.groups, 0..) |_, index| {
        const rect = shiftRect(l.group_rect[index], dx, dy);
        try items.append(l.arena, .{ .rect = .{
            .rect = rect,
            .radius = th.radius,
            .paint = .{
                .fill = th.tertiary,
                .stroke = th.primary_border,
                .stroke_width = th.stroke_width,
                .dash = &.{ 6, 4 },
            },
        } });
    }
    for (l.m.groups, 0..) |group, index| {
        const rect = shiftRect(l.group_rect[index], dx, dy);
        const label = group.title orelse group.id;
        try items.append(l.arena, .{ .text = .{
            .pos = .{ .x = rect.x + group_header_pad, .y = rect.y + group_header / 2 + 2 },
            .text = label,
            .size = th.font_size - label_size_delta,
            .anchor = .start,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } });
    }
}

fn emitEdges(l: *Layouter, items: *std.ArrayList(scene.Item), dx: f32, dy: f32) !void {
    const th = l.th;
    for (l.m.edges, 0..) |edge, index| {
        const points = l.edge_points[index];
        if (points.len == 0) continue;
        const ops = try l.arena.alloc(scene.PathOp, points.len);
        for (points, 0..) |point, i| {
            const shifted = shiftPoint(point, dx, dy);
            ops[i] = if (i == 0) .{ .move_to = shifted } else .{ .line_to = shifted };
        }
        try items.append(l.arena, .{ .path = .{
            .ops = ops,
            .paint = .{
                .stroke = th.line_color,
                .stroke_width = edge_stroke,
                .line_join = .round,
                .line_cap = .round,
            },
        } });
        if (edge.rhs_into and points.len >= 2) {
            const tip = shiftPoint(points[points.len - 1], dx, dy);
            const from = shiftPoint(points[points.len - 2], dx, dy);
            try appendArrowHead(l.arena, items, tip, from, th.line_color);
        }
        if (edge.lhs_into and points.len >= 2) {
            const tip = shiftPoint(points[0], dx, dy);
            const from = shiftPoint(points[1], dx, dy);
            try appendArrowHead(l.arena, items, tip, from, th.line_color);
        }
        const label = &l.edge_labels[index];
        if (!label.empty()) try emitEdgeLabel(l, items, label, dx, dy);
    }
}

fn appendArrowHead(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    tip: scene.Point,
    from: scene.Point,
    color: scene.Color,
) !void {
    const length = distance(tip, from);
    if (length < 0.01) return;
    const ux = (tip.x - from.x) / length;
    const uy = (tip.y - from.y) / length;
    const base: scene.Point = .{
        .x = tip.x - ux * arrow_head_len,
        .y = tip.y - uy * arrow_head_len,
    };
    const perp: scene.Point = .{ .x = -uy * arrow_head_half, .y = ux * arrow_head_half };
    const ops = try arena.alloc(scene.PathOp, 4);
    ops[0] = .{ .move_to = tip };
    ops[1] = .{ .line_to = .{ .x = base.x + perp.x, .y = base.y + perp.y } };
    ops[2] = .{ .line_to = .{ .x = base.x - perp.x, .y = base.y - perp.y } };
    ops[3] = .close;
    try items.append(arena, .{ .path = .{
        .ops = ops,
        .paint = .{ .fill = color, .stroke = null },
    } });
}

fn emitEdgeLabel(
    l: *Layouter,
    items: *std.ArrayList(scene.Item),
    label: *const EdgeLabel,
    dx: f32,
    dy: f32,
) !void {
    const th = l.th;
    const rect = shiftRect(label.rect, dx, dy);
    try items.append(l.arena, .{ .rect = .{
        .rect = rect,
        .radius = 3,
        .paint = .{ .fill = th.background, .stroke = null },
    } });
    try items.append(l.arena, .{ .text = .{
        .pos = .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 },
        .text = label.text,
        .size = label.size,
        .anchor = .middle,
        .baseline = .middle,
        .weight = .normal,
        .color = th.text_color,
    } });
}

fn emitNodes(l: *Layouter, items: *std.ArrayList(scene.Item), dx: f32, dy: f32) !void {
    const th = l.th;
    for (l.m.nodes, 0..) |node, index| {
        const rect = shiftRect(l.node_rect[index], dx, dy);
        if (node.kind == .junction) {
            try items.append(l.arena, .{ .ellipse = .{
                .rect = rect,
                .paint = .{ .fill = th.line_color, .stroke = null },
            } });
            continue;
        }
        try items.append(l.arena, .{ .rect = .{
            .rect = rect,
            .radius = th.radius,
            .paint = .{
                .fill = th.primary_color,
                .stroke = th.primary_border,
                .stroke_width = th.stroke_width,
            },
        } });
        const chip: scene.Rect = .{
            .x = rect.x + service_pad_x,
            .y = rect.y + (rect.h - icon_size) / 2,
            .w = icon_size,
            .h = icon_size,
        };
        try appendIcon(l, items, node.icon, chip);
        try items.append(l.arena, .{ .text = .{
            .pos = .{
                .x = rect.x + service_pad_x + icon_size + icon_gap,
                .y = rect.y + rect.h / 2,
            },
            .text = l.node_label[index],
            .size = th.font_size - label_size_delta,
            .anchor = .start,
            .baseline = .middle,
            .weight = .normal,
            .color = th.text_color,
        } });
    }
}

fn iconMatches(icon: []const u8, needle: []const u8) bool {
    return mem.find(u8, icon, needle) != null;
}

fn appendIcon(
    l: *Layouter,
    items: *std.ArrayList(scene.Item),
    icon: ?[]const u8,
    chip: scene.Rect,
) !void {
    const th = l.th;
    try items.append(l.arena, .{ .rect = .{
        .rect = chip,
        .radius = 4,
        .paint = .{
            .fill = th.tertiary,
            .stroke = th.primary_border,
            .stroke_width = 1.0,
        },
    } });
    const name = icon orelse "";
    const inset: scene.Rect = .{
        .x = chip.x + 4,
        .y = chip.y + 4,
        .w = chip.w - 8,
        .h = chip.h - 8,
    };
    if (iconMatches(name, "database") or iconMatches(name, "aurora")) {
        for (0..3) |bar| {
            const y = inset.y + @as(f32, @floatFromInt(bar)) * 5.0 + 1;
            try items.append(l.arena, .{ .ellipse = .{
                .rect = .{ .x = inset.x, .y = y, .w = inset.w, .h = 3.5 },
                .paint = .{ .fill = th.primary_border, .stroke = null },
            } });
        }
        return;
    }
    if (iconMatches(name, "server") or iconMatches(name, "ec2") or iconMatches(name, "compute")) {
        for (0..2) |bar| {
            const y = inset.y + @as(f32, @floatFromInt(bar)) * 7.0 + 1;
            try items.append(l.arena, .{ .rect = .{
                .rect = .{ .x = inset.x, .y = y, .w = inset.w, .h = 4.5 },
                .radius = 1,
                .paint = .{ .fill = th.primary_border, .stroke = null },
            } });
        }
        return;
    }
    if (iconMatches(name, "disk") or iconMatches(name, "storage") or
        iconMatches(name, "glacier") or iconMatches(name, "s3"))
    {
        try items.append(l.arena, .{ .ellipse = .{
            .rect = inset,
            .paint = .{ .stroke = th.primary_border, .stroke_width = 1.4 },
        } });
        try items.append(l.arena, .{ .ellipse = .{
            .rect = .{
                .x = inset.x + inset.w / 2 - 2,
                .y = inset.y + inset.h / 2 - 2,
                .w = 4,
                .h = 4,
            },
            .paint = .{ .fill = th.primary_border, .stroke = null },
        } });
        return;
    }
    if (iconMatches(name, "cloud") or iconMatches(name, "lambda")) {
        try items.append(l.arena, .{ .ellipse = .{
            .rect = .{ .x = inset.x, .y = inset.y + 4, .w = inset.w, .h = inset.h - 6 },
            .paint = .{ .fill = th.primary_border, .stroke = null },
        } });
        try items.append(l.arena, .{ .ellipse = .{
            .rect = .{
                .x = inset.x + inset.w * 0.25,
                .y = inset.y + 1,
                .w = inset.w * 0.55,
                .h = inset.h - 5,
            },
            .paint = .{ .fill = th.primary_border, .stroke = null },
        } });
        return;
    }
    if (iconMatches(name, "internet") or iconMatches(name, "gateway")) {
        try items.append(l.arena, .{ .ellipse = .{
            .rect = inset,
            .paint = .{ .stroke = th.primary_border, .stroke_width = 1.3 },
        } });
        const mid_x = inset.x + inset.w / 2;
        const mid_y = inset.y + inset.h / 2;
        try appendLine(l, items, mid_x, inset.y + 1, mid_x, inset.y + inset.h - 1);
        try appendLine(l, items, inset.x + 1, mid_y, inset.x + inset.w - 1, mid_y);
        return;
    }
    try items.append(l.arena, .{ .ellipse = .{
        .rect = inset,
        .paint = .{ .fill = th.primary_border, .stroke = null },
    } });
}

fn appendLine(
    l: *Layouter,
    items: *std.ArrayList(scene.Item),
    x1: f32,
    y1: f32,
    x2: f32,
    y2: f32,
) !void {
    const ops = try l.arena.alloc(scene.PathOp, 2);
    ops[0] = .{ .move_to = .{ .x = x1, .y = y1 } };
    ops[1] = .{ .line_to = .{ .x = x2, .y = y2 } };
    try items.append(l.arena, .{ .path = .{
        .ops = ops,
        .paint = .{ .stroke = l.th.primary_border, .stroke_width = 1.1 },
    } });
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testArena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

fn stripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---")) return source;
    var i: usize = 0;
    var lines: usize = 0;
    while (i < source.len) {
        const end = mem.findScalarPos(u8, source, i, '\n') orelse source.len;
        const line = mem.trim(u8, source[i..end], " \t\r");
        if (lines > 0 and mem.eql(u8, line, "---")) {
            return if (end < source.len) source[end + 1 ..] else "";
        }
        lines += 1;
        if (end >= source.len) break;
        i = end + 1;
    }
    return source;
}

fn stripCommentLines(arena: Allocator, source: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = source;
    while (rest.len > 0) {
        const end = mem.findScalar(u8, rest, '\n') orelse rest.len;
        const line = rest[0..end];
        const trimmed = mem.trim(u8, line, " \t\r");
        if (!mem.startsWith(u8, trimmed, "%%")) {
            try out.appendSlice(arena, line);
            if (end < rest.len) try out.append(arena, '\n');
        }
        rest = if (end >= rest.len) "" else rest[end + 1 ..];
    }
    const result = try out.toOwnedSlice(arena);
    return result;
}

fn renderSvg(arena: Allocator, source: []const u8) ![]const u8 {
    const sc = try renderScene(arena, source, .{});
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(&sc, &out.writer);
    return out.written();
}

fn expectPointInside(vb: scene.Rect, p: scene.Point) !void {
    try testing.expect(p.isFinite());
    try testing.expect(p.x >= vb.x - 0.05);
    try testing.expect(p.x <= vb.x + vb.w + 0.05);
    try testing.expect(p.y >= vb.y - 0.05);
    try testing.expect(p.y <= vb.y + vb.h + 0.05);
}

fn expectRectInside(vb: scene.Rect, r: scene.Rect) !void {
    try testing.expect(r.isFinite());
    try testing.expect(r.x >= vb.x - 0.05);
    try testing.expect(r.y >= vb.y - 0.05);
    try testing.expect(r.x + r.w <= vb.x + vb.w + 0.05);
    try testing.expect(r.y + r.h <= vb.y + vb.h + 0.05);
}

fn expectFiniteScene(sc: *const scene.Scene) !void {
    try testing.expect(sc.view_box.isFinite());
    try testing.expect(sc.view_box.w > 0);
    try testing.expect(sc.view_box.h > 0);
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| try expectRectInside(sc.view_box, r.rect),
            .ellipse => |e| try expectRectInside(sc.view_box, e.rect),
            .path => |p| {
                for (p.ops) |op| switch (op) {
                    .move_to => |pt| try expectPointInside(sc.view_box, pt),
                    .line_to => |pt| try expectPointInside(sc.view_box, pt),
                    .quad_to => |q| {
                        try expectPointInside(sc.view_box, q.ctrl);
                        try expectPointInside(sc.view_box, q.to);
                    },
                    .cubic_to => |c| {
                        try expectPointInside(sc.view_box, c.c1);
                        try expectPointInside(sc.view_box, c.c2);
                        try expectPointInside(sc.view_box, c.to);
                    },
                    .arc_to => |a| try expectPointInside(sc.view_box, a.to),
                    .close => {},
                };
            },
            .text => |t| try expectPointInside(sc.view_box, t.pos),
        }
    }
}

fn expectSvgValid(bytes: []const u8) !void {
    try testing.expectStringStartsWith(bytes, "<svg xmlns=\"http://www.w3.org/2000/svg\" ");
    try testing.expectStringEndsWith(bytes, "</svg>");
    try testing.expect(mem.find(u8, bytes, "NaN") == null);
    try testing.expect(mem.find(u8, bytes, "\"inf\"") == null);
    try testing.expect(mem.find(u8, bytes, "Infinity") == null);
}

fn textHaystack(arena: Allocator, sc: *const scene.Scene) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (sc.items) |item| switch (item) {
        .text => |t| {
            try out.appendSlice(arena, t.text);
            try out.append(arena, '\n');
        },
        else => {},
    };
    const result = try out.toOwnedSlice(arena);
    return result;
}

fn loadDocs(arena: Allocator, path: []const u8) ![]const []const u8 {
    const docs_json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        path,
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const items = parsed.array.items;
    const sources = try arena.alloc([]const u8, items.len);
    for (items, 0..) |item, index| sources[index] = item.string;
    return sources;
}

test "architecture docs examples parse and render deterministically" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const docs = try loadDocs(arena, "corpus/mermaid-12.1.0/docs/architecture-docs.json");
    try testing.expectEqual(@as(usize, 6), docs.len);

    const expected_groups = [_]usize{ 1, 1, 0, 3, 0, 1 };
    const expected_nodes = [_]usize{ 4, 4, 4, 9, 7, 4 };
    const expected_edges = [_]usize{ 3, 3, 3, 6, 6, 3 };
    const expected_aligns = [_]usize{ 0, 1, 1, 6, 0, 0 };
    const needles = [_][]const []const u8{
        &.{ "API", "Database", "Storage", "Server" },
        &.{ "API", "DB1", "DB2", "DB3", "MCP" },
        &.{ "Source 1", "Source 2", "Source 3", "Processor" },
        &.{ "Sources", "Storage", "Output", "Source A", "DB One", "Brief", "Analyst", "Delivery" },
        &.{ "Disk", "Gateway" },
        &.{ "API", "Database", "Storage", "Server" },
    };

    for (docs, 0..) |raw_source, index| {
        const source = try stripCommentLines(arena, stripFrontmatter(raw_source));
        const model = try parse(arena, source);
        try testing.expectEqual(expected_groups[index], model.groups.len);
        try testing.expectEqual(expected_nodes[index], model.nodes.len);
        try testing.expectEqual(expected_edges[index], model.edges.len);
        try testing.expectEqual(expected_aligns[index], model.aligns.len);

        const bytes_one = try renderSvg(arena, source);
        const bytes_two = try renderSvg(arena, source);
        try testing.expectEqualStrings(bytes_one, bytes_two);
        try expectSvgValid(bytes_one);

        const sc = try renderScene(arena, source, .{});
        try expectFiniteScene(&sc);
        const hay = try textHaystack(arena, &sc);
        for (model.nodes) |node| {
            if (node.kind == .junction) continue;
            const label = node.title orelse node.id;
            try testing.expect(mem.find(u8, hay, label) != null);
        }
        for (model.groups) |group| {
            const label = group.title orelse group.id;
            try testing.expect(mem.find(u8, hay, label) != null);
        }
        for (needles[index]) |needle| {
            try testing.expect(mem.find(u8, hay, needle) != null);
        }
    }
}

test "architecture parser handles headers, groups, align, and edge forms" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\architecture-beta title Simple Architecture Diagram
        \\accTitle: Accessible
        \\accDescr: Described
        \\group sub1(cloud)[Subscription A]
        \\group vnet1(cloud)[VNet A] in sub1
        \\service vm1(server)[VM] in vnet1
        \\service rowspan(database)[Rowspan]
        \\junction mid in sub1
        \\vm1:R --> L:rowspan
        \\rowspan:B -[calls]-> T:mid
        \\vm1:L <-- R:rowspan
        \\align row vm1 rowspan
        \\align column vm1 mid
    ;
    const model = try parse(arena, source);
    try testing.expectEqualStrings("Simple Architecture Diagram", model.title.?);
    try testing.expectEqualStrings("Accessible", model.acc_title.?);
    try testing.expectEqualStrings("Described", model.acc_descr.?);
    try testing.expectEqual(@as(usize, 2), model.groups.len);
    try testing.expectEqualStrings("Subscription A", model.groups[0].title.?);
    try testing.expectEqualStrings("cloud", model.groups[0].icon.?);
    try testing.expectEqual(@as(?u32, 0), model.groups[1].parent);
    try testing.expectEqual(@as(usize, 3), model.nodes.len);
    try testing.expectEqual(NodeKind.service, model.nodes[0].kind);
    try testing.expectEqual(NodeKind.service, model.nodes[1].kind);
    try testing.expectEqual(NodeKind.junction, model.nodes[2].kind);
    try testing.expectEqual(@as(?u32, 0), model.nodes[2].parent);
    try testing.expectEqual(@as(usize, 3), model.edges.len);
    try testing.expectEqual(Side.right, model.edges[0].lhs_side);
    try testing.expectEqual(Side.left, model.edges[0].rhs_side);
    try testing.expect(model.edges[0].rhs_into);
    try testing.expect(!model.edges[0].lhs_into);
    try testing.expectEqualStrings("calls", model.edges[1].label.?);
    try testing.expect(model.edges[1].rhs_into);
    try testing.expect(model.edges[2].lhs_into);
    try testing.expectEqual(@as(usize, 2), model.aligns.len);
    try testing.expect(model.aligns[0].row);
    try testing.expect(!model.aligns[1].row);
    try testing.expectEqual(@as(usize, 2), model.aligns[0].members.len);

    const header_same = try parse(arena, "architecture-beta\nservice db\n");
    try testing.expectEqual(@as(usize, 1), header_same.nodes.len);
    try testing.expectEqualStrings("db", header_same.nodes[0].id);
    try testing.expect(header_same.nodes[0].title == null);
    const descr_block = try parse(arena,
        \\architecture-beta
        \\accDescr {
        \\  Accessibility Description
        \\}
    );
    try testing.expectEqualStrings("Accessibility Description", descr_block.acc_descr.?);
}

test "architecture parser rejects malformed directives" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectError(
        error.UnknownGroup,
        parse(arena, "architecture-beta\nservice a in missing\n"),
    );
    try testing.expectError(
        error.InvalidParent,
        parse(arena, "architecture-beta\nservice a\nservice b in a\n"),
    );
    try testing.expectError(
        error.DuplicateId,
        parse(arena, "architecture-beta\nservice a\nservice a\n"),
    );
    try testing.expectError(
        error.InvalidEdgeGroup,
        parse(arena, "architecture-beta\ngroup g\nservice b in g\nservice c\ng:R -- L:c\n"),
    );
    try testing.expectError(
        error.UnknownNode,
        parse(arena, "architecture-beta\na:R -- L:b\n"),
    );
    try testing.expectError(
        error.UnknownAlignMember,
        parse(arena, "architecture-beta\nservice a\nservice b\nalign row a ghost\n"),
    );
    try testing.expectError(
        error.DuplicateAlignMember,
        parse(arena, "architecture-beta\nservice a\nalign row a a\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "architecture-beta\nservice align\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "architecture-beta\njunction j(cloud)[J]\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "architecture-beta\nservice a\nservice b\na:R -- L:b extra\n"),
    );
}

test "architecture placement follows anchor directions" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\architecture-beta
        \\service a(server)[A]
        \\service b(server)[B]
        \\service c(server)[C]
        \\service d(server)[D]
        \\service e(server)[E]
        \\a:R -- L:b
        \\a:L -- R:c
        \\a:T -- B:d
        \\a:B -- T:e
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    const positions = try labelPositions(arena, &sc, &.{ "A", "B", "C", "D", "E" });
    try testing.expect(positions[1].x > positions[0].x);
    try testing.expect(positions[2].x < positions[0].x);
    try testing.expect(positions[3].y < positions[0].y);
    try testing.expect(positions[4].y > positions[0].y);
    try testing.expect(@abs(positions[1].y - positions[0].y) < 0.5);
    try testing.expect(@abs(positions[3].x - positions[0].x) < 0.5);

    const bent = try renderScene(
        arena,
        "architecture-beta\n" ++
            "service a(server)[A]\nservice b(server)[B]\nservice c(server)[C]\n" ++
            "a:R -- T:b\na:T -- R:c\n",
        .{},
    );
    try expectFiniteScene(&bent);
    const bent_pos = try labelPositions(arena, &bent, &.{ "A", "B", "C" });
    try testing.expect(bent_pos[1].x > bent_pos[0].x);
    try testing.expect(bent_pos[1].y > bent_pos[0].y);
    try testing.expect(bent_pos[2].x < bent_pos[0].x);
    try testing.expect(bent_pos[2].y < bent_pos[0].y);

    const aligned = try renderScene(
        arena,
        "architecture-beta\n" ++
            "group g1(cloud)[G1]\n" ++
            "group g2(cloud)[G2]\n" ++
            "service a(server)[A] in g1\n" ++
            "service b(server)[B] in g1\n" ++
            "service c(server)[C] in g2\n" ++
            "service d(server)[D] in g2\n" ++
            "a:R -- L:b\n" ++
            "c:R -- L:d\n" ++
            "b:B -- T:c\n" ++
            "align column b c\n",
        .{},
    );
    try expectFiniteScene(&aligned);
    const aligned_pos = try labelPositions(arena, &aligned, &.{ "A", "B", "C", "D" });
    try testing.expect(@abs(aligned_pos[0].x - aligned_pos[2].x) > 50);
    try testing.expect(@abs(aligned_pos[1].x - aligned_pos[2].x) < 0.5);
}

fn labelPositions(
    arena: Allocator,
    sc: *const scene.Scene,
    labels: []const []const u8,
) ![]scene.Point {
    const positions = try arena.alloc(scene.Point, labels.len);
    var found: usize = 0;
    for (labels, 0..) |label, index| {
        for (sc.items) |item| switch (item) {
            .text => |t| if (mem.eql(u8, t.text, label)) {
                positions[index] = t.pos;
                found += 1;
                break;
            },
            else => {},
        };
        if (found != index + 1) return error.NotFound;
    }
    return positions;
}

test "architecture edges draw arrowheads, labels, and nested groups" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\architecture-beta
        \\title Routed
        \\group outer(cloud)[Outer]
        \\group inner(server)[Inner] in outer
        \\service app(server)[App] in inner
        \\service db(database)[Database] in outer
        \\junction mid in outer
        \\app:R -[calls]-> L:db
        \\db:B --> T:mid
        \\mid:B <-- T:app
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    const hay = try textHaystack(arena, &sc);
    try testing.expect(mem.find(u8, hay, "Outer") != null);
    try testing.expect(mem.find(u8, hay, "Inner") != null);
    try testing.expect(mem.find(u8, hay, "App") != null);
    try testing.expect(mem.find(u8, hay, "Database") != null);
    try testing.expect(mem.find(u8, hay, "calls") != null);
    try testing.expect(mem.find(u8, hay, "Routed") != null);
    var arrows: usize = 0;
    var edges: usize = 0;
    var junctions: usize = 0;
    for (sc.items) |item| switch (item) {
        .path => |p| {
            if (p.paint.fill != null and p.paint.stroke == null) arrows += 1;
            if (p.paint.fill == null and p.paint.stroke != null) edges += 1;
        },
        .ellipse => |e| {
            if (e.rect.w <= junction_size + 0.01) junctions += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 3), arrows);
    try testing.expect(edges >= 3);
    try testing.expect(junctions >= 1);

    // Group rectangles enclose their members and nested groups.
    const th = theme.default;
    var group_rects: std.ArrayList(scene.Rect) = .empty;
    var service_rects: std.ArrayList(scene.Rect) = .empty;
    for (sc.items) |item| switch (item) {
        .rect => |r| {
            const fill = r.paint.fill orelse continue;
            if (sameColor(fill, th.tertiary) and r.rect.w >= group_min_width - 0.01) {
                try group_rects.append(arena, r.rect);
            }
            if (sameColor(fill, th.primary_color)) try service_rects.append(arena, r.rect);
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), group_rects.items.len);
    try testing.expectEqual(@as(usize, 2), service_rects.items.len);
    var nested: usize = 0;
    for (group_rects.items, 0..) |outer, i| {
        for (group_rects.items, 0..) |inner, j| {
            if (i != j and rectContains(outer, inner)) nested += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), nested);
    for (service_rects.items) |service| {
        var inside = false;
        for (group_rects.items) |outer| {
            if (rectContains(outer, service)) inside = true;
        }
        try testing.expect(inside);
    }
}

fn sameColor(a: scene.Color, b: scene.Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
}

fn rectContains(outer: scene.Rect, inner: scene.Rect) bool {
    return inner.x >= outer.x and inner.y >= outer.y and
        inner.x + inner.w <= outer.x + outer.w and inner.y + inner.h <= outer.y + outer.h;
}

test "architecture empty diagram renders valid scene" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const sc = try renderScene(arena, "architecture-beta\n", .{});
    try expectFiniteScene(&sc);
    try testing.expectEqual(@as(usize, 0), sc.items.len);
    try testing.expectError(
        error.InvalidSyntax,
        renderScene(arena, "not architecture\nservice a\n", .{}),
    );
}

test "architecture generated 30 services render deterministically" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "architecture-beta\ntitle Generated Architecture\n");
    for (0..5) |g| {
        try source.print(arena, "group g{d}(cloud)[Group {d}]\n", .{ g, g });
        for (0..6) |i| {
            const id = g * 6 + i;
            try source.print(arena, "service s{d}(server)[Service {d}] in g{d}\n", .{ id, id, g });
        }
    }
    for (0..29) |i| {
        if (i % 6 == 5) {
            try source.print(arena, "s{d}:B --> T:s{d}\n", .{ i, i + 1 });
        } else {
            try source.print(arena, "s{d}:R --> L:s{d}\n", .{ i, i + 1 });
        }
    }
    const bytes_one = try renderSvg(arena, source.items);
    const bytes_two = try renderSvg(arena, source.items);
    try testing.expectEqualStrings(bytes_one, bytes_two);
    try expectSvgValid(bytes_one);
    const sc = try renderScene(arena, source.items, .{});
    try expectFiniteScene(&sc);
    const model = try parse(arena, source.items);
    try testing.expectEqual(@as(usize, 30), model.nodes.len);
    try testing.expectEqual(@as(usize, 5), model.groups.len);
    try testing.expectEqual(@as(usize, 29), model.edges.len);
    try testing.expect(sc.items.len > 100);
}
