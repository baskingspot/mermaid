//! Requirement diagram: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0`
//! (`corpus/mermaid-12.1.0/grammar/requirement/requirementDiagram.jison`):
//! the `requirementDiagram` header, the six requirement block types
//! (`requirement`, `functionalRequirement`, `interfaceRequirement`,
//! `performanceRequirement`, `physicalRequirement`, `designConstraint`) with
//! `id`, `text`, `risk`, and `verifymethod` fields, `element` blocks with
//! `type` and `docRef`, relations (`A - satisfies -> B` and the reversed
//! `A <- copies - B`), `direction`, `accTitle`/`accDescr`, and
//! `style`/`classDef`/`class` declarations. `%%` and `#` comment lines and
//! YAML frontmatter are normally removed by `preprocess.zig`; `parse` also
//! skips comment lines so direct corpus tests can call it after stripping
//! frontmatter.
//!
//! The model is arena-owned: names, text values, classes, and style
//! declarations borrow `text` or live in `arena`, and the node arrays live in
//! `arena`. Layout allocates scene items, row strings, path ops, and style
//! slices in `arena`. Keep `text` and `arena` alive while the model or a scene
//! built from it is used.
//!
//! Layout uses `src/layout/graph.zig` for node placement and edge routes:
//! requirement boxes first, then elements, in declaration order. Nodes are
//! rounded boxes with a kind line, a bold name, and a divider above measured
//! field rows. Relations are dashed edges with arrowheads and labels drawn
//! above the nodes.
//!
//! Divergences from Mermaid: relations use a target arrowhead for every
//! relation type (including `contains`); requirement kind lines and field rows
//! are plain single-line text. Class/style declarations apply `fill`, `stroke`,
//! `stroke-width`, `color`, `font-weight`, and `stroke-dasharray`; other CSS
//! is ignored. Frontmatter config and theme are ignored.

const std = @import("std");
const ascii = std.ascii;
const print = std.debug.print;
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const graph = @import("../layout/graph.zig");
const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");
const text_mod = @import("../text.zig");
const TextMeasurer = text_mod.TextMeasurer;
const theme_mod = @import("../theme.zig");
const Theme = theme_mod.Theme;

const pad_x: f32 = 14.0;
const pad_y: f32 = 10.0;
const min_node_width: f32 = 140.0;
const kind_line_factor: f32 = 1.25;
const name_line_factor: f32 = 1.4;
const row_line_factor: f32 = 1.5;
const row_gap: f32 = 4.0;
const detail_scale: f32 = 0.875;
const arrow_length: f32 = 9.0;
const arrow_half: f32 = 4.5;
const loop_reach: f32 = 26.0;
const loop_step: f32 = 8.0;
const loop_spread_max: f32 = 8.0;
const edge_dash = [_]f32{ 5.0, 4.0 };
const margin: f32 = 16.0;
const title_gap: f32 = 8.0;
const node_spacing: f32 = 40.0;
const rank_spacing: f32 = 56.0;

pub const RequirementType = enum {
    requirement,
    functional,
    interface,
    performance,
    physical,
    design_constraint,
};

pub const Risk = enum { low, medium, high };

pub const VerifyMethod = enum { analysis, demonstration, inspection, @"test" };

pub const RelationType = enum {
    contains,
    copies,
    derives,
    satisfies,
    verifies,
    refines,
    traces,
};

pub const Direction = enum { TB, BT, LR, RL };

pub const Requirement = struct {
    name: []const u8,
    kind: RequirementType,
    requirement_id: []const u8,
    text: []const u8,
    risk: ?Risk,
    verify_method: ?VerifyMethod,
    classes: []const []const u8,
    styles: []const []const u8,

    pub fn init(name: []const u8, kind: RequirementType) Requirement {
        return .{
            .name = name,
            .kind = kind,
            .requirement_id = "",
            .text = "",
            .risk = null,
            .verify_method = null,
            .classes = &.{},
            .styles = &.{},
        };
    }
};

pub const Element = struct {
    name: []const u8,
    element_type: []const u8,
    doc_ref: []const u8,
    classes: []const []const u8,
    styles: []const []const u8,

    pub fn init(name: []const u8) Element {
        return .{
            .name = name,
            .element_type = "",
            .doc_ref = "",
            .classes = &.{},
            .styles = &.{},
        };
    }
};

pub const Relation = struct {
    kind: RelationType,
    src: []const u8,
    dst: []const u8,
};

pub const ClassDef = struct {
    name: []const u8,
    styles: []const []const u8,
};

pub const Model = struct {
    direction: Direction,
    requirements: []const Requirement,
    elements: []const Element,
    relations: []const Relation,
    classes: []const ClassDef,
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,

    pub const empty: Model = .{
        .direction = .TB,
        .requirements = &.{},
        .elements = &.{},
        .relations = &.{},
        .classes = &.{},
        .title = null,
        .acc_title = null,
        .acc_descr = null,
    };
};

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

const LineIter = struct {
    rest: []const u8,

    fn next(self: *LineIter) ?[]const u8 {
        if (self.rest.len == 0) return null;
        const end = mem.findScalar(u8, self.rest, '\n') orelse self.rest.len;
        var line = self.rest[0..end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        self.rest = if (end >= self.rest.len) "" else self.rest[end + 1 ..];
        return line;
    }
};

const BlockHeader = struct {
    name: []const u8,
    classes: []const []const u8,
};

const Parser = struct {
    arena: Allocator,
    model: Model = .empty,
    reqs: std.ArrayList(Requirement) = .empty,
    elems: std.ArrayList(Element) = .empty,
    rels: std.ArrayList(Relation) = .empty,
    class_defs: std.ArrayList(ClassDef) = .empty,

    fn parseLine(self: *Parser, line: []const u8, lines: *LineIter) !void {
        if (keywordRest(line, "accDescr")) |rest| {
            try self.accDescr(rest, lines);
            return;
        }
        if (keywordRest(line, "accTitle")) |rest| {
            try self.accTitle(rest);
            return;
        }
        if (keywordRest(line, "direction")) |rest| {
            self.model.direction = parseDirection(rest) orelse return error.InvalidSyntax;
            return;
        }
        if (keywordRest(line, "title")) |rest| {
            const trimmed = mem.trim(u8, rest, " \t");
            if (trimmed.len > 0) self.model.title = trimmed;
            return;
        }
        if (keywordRest(line, "requirement")) |rest| {
            try self.requirementBlock(.requirement, rest, lines);
            return;
        }
        if (keywordRest(line, "functionalRequirement")) |rest| {
            try self.requirementBlock(.functional, rest, lines);
            return;
        }
        if (keywordRest(line, "interfaceRequirement")) |rest| {
            try self.requirementBlock(.interface, rest, lines);
            return;
        }
        if (keywordRest(line, "performanceRequirement")) |rest| {
            try self.requirementBlock(.performance, rest, lines);
            return;
        }
        if (keywordRest(line, "physicalRequirement")) |rest| {
            try self.requirementBlock(.physical, rest, lines);
            return;
        }
        if (keywordRest(line, "designConstraint")) |rest| {
            try self.requirementBlock(.design_constraint, rest, lines);
            return;
        }
        if (keywordRest(line, "element")) |rest| {
            try self.elementBlock(rest, lines);
            return;
        }
        if (keywordRest(line, "classDef")) |rest| {
            try self.classDef(rest);
            return;
        }
        if (keywordRest(line, "class")) |rest| {
            try self.classAssign(rest);
            return;
        }
        if (keywordRest(line, "style")) |rest| {
            try self.styleAssign(rest);
            return;
        }
        if (mem.find(u8, line, ":::")) |sep| {
            try self.shorthandClass(line, sep);
            return;
        }
        try self.relationship(line);
    }

    fn accTitle(self: *Parser, rest: []const u8) !void {
        const trimmed = mem.trim(u8, rest, " \t");
        if (trimmed.len == 0 or trimmed[0] != ':') return error.InvalidSyntax;
        const value = mem.trim(u8, trimmed[1..], " \t");
        self.model.acc_title = if (value.len > 0) value else null;
    }

    fn accDescr(self: *Parser, rest: []const u8, lines: *LineIter) !void {
        const trimmed = mem.trim(u8, rest, " \t");
        if (trimmed.len == 0) return error.InvalidSyntax;
        if (trimmed[0] == ':') {
            const value = mem.trim(u8, trimmed[1..], " \t");
            self.model.acc_descr = if (value.len > 0) value else null;
            return;
        }
        if (trimmed[0] != '{') return error.InvalidSyntax;
        if (mem.findScalar(u8, trimmed, '}')) |close| {
            const body = mem.trim(u8, trimmed[1..close], " \t");
            self.model.acc_descr = if (body.len > 0) body else null;
            return;
        }
        var body: std.ArrayList(u8) = .empty;
        var pending_blank = false;
        while (lines.next()) |raw| {
            const l = mem.trim(u8, raw, " \t\r");
            if (l.len > 0 and l[0] == '}') break;
            if (l.len == 0) {
                if (body.items.len > 0) pending_blank = true;
                continue;
            }
            if (pending_blank) {
                try body.append(self.arena, '\n');
                pending_blank = false;
            } else if (body.items.len > 0) {
                try body.append(self.arena, '\n');
            }
            try body.appendSlice(self.arena, l);
        }
        self.model.acc_descr = if (body.items.len > 0) body.items else null;
    }

    fn requirementBlock(
        self: *Parser,
        kind: RequirementType,
        rest: []const u8,
        lines: *LineIter,
    ) !void {
        const header = try parseBlockHeader(self.arena, rest);
        var req: Requirement = .init(header.name, kind);
        req.classes = header.classes;
        while (lines.next()) |raw| {
            const line = mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or isComment(line)) continue;
            if (mem.eql(u8, line, "}")) {
                try self.reqs.append(self.arena, req);
                return;
            }
            const colon = mem.findScalar(u8, line, ':') orelse return error.InvalidSyntax;
            const key = mem.trim(u8, line[0..colon], " \t");
            const value = stripQuotes(mem.trim(u8, line[colon + 1 ..], " \t"));
            if (ascii.eqlIgnoreCase(key, "id")) {
                req.requirement_id = value;
            } else if (ascii.eqlIgnoreCase(key, "text")) {
                req.text = value;
            } else if (ascii.eqlIgnoreCase(key, "risk")) {
                req.risk = parseRisk(value) orelse return error.InvalidSyntax;
            } else if (ascii.eqlIgnoreCase(key, "verifymethod")) {
                req.verify_method = parseVerify(value) orelse return error.InvalidSyntax;
            } else {
                return error.InvalidSyntax;
            }
        }
        return error.InvalidSyntax;
    }

    fn elementBlock(self: *Parser, rest: []const u8, lines: *LineIter) !void {
        const header = try parseBlockHeader(self.arena, rest);
        var element: Element = .init(header.name);
        element.classes = header.classes;
        while (lines.next()) |raw| {
            const line = mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or isComment(line)) continue;
            if (mem.eql(u8, line, "}")) {
                try self.elems.append(self.arena, element);
                return;
            }
            const colon = mem.findScalar(u8, line, ':') orelse return error.InvalidSyntax;
            const key = mem.trim(u8, line[0..colon], " \t");
            const value = stripQuotes(mem.trim(u8, line[colon + 1 ..], " \t"));
            if (ascii.eqlIgnoreCase(key, "type")) {
                element.element_type = value;
            } else if (ascii.eqlIgnoreCase(key, "docref")) {
                element.doc_ref = value;
            } else {
                return error.InvalidSyntax;
            }
        }
        return error.InvalidSyntax;
    }

    fn classDef(self: *Parser, rest: []const u8) !void {
        var pos: usize = 0;
        const names = try takeNameList(self.arena, rest, &pos);
        if (names.len == 0) return error.InvalidSyntax;
        const styles = try splitStyles(self.arena, rest[pos..]);
        if (styles.len == 0) return error.InvalidSyntax;
        for (names) |name| {
            try self.class_defs.append(self.arena, .{ .name = name, .styles = styles });
        }
    }

    fn classAssign(self: *Parser, rest: []const u8) !void {
        var pos: usize = 0;
        const targets = try takeNameList(self.arena, rest, &pos);
        const class_names = try takeNameList(self.arena, rest, &pos);
        if (targets.len == 0 or class_names.len == 0) return error.InvalidSyntax;
        for (targets) |target| {
            for (class_names) |name| {
                try self.addClass(target, name);
            }
        }
    }

    fn styleAssign(self: *Parser, rest: []const u8) !void {
        var pos: usize = 0;
        const targets = try takeNameList(self.arena, rest, &pos);
        if (targets.len == 0) return error.InvalidSyntax;
        const styles = try splitStyles(self.arena, rest[pos..]);
        if (styles.len == 0) return error.InvalidSyntax;
        for (targets) |target| {
            try self.addStyles(target, styles);
        }
    }

    fn shorthandClass(self: *Parser, line: []const u8, sep: usize) !void {
        const target = stripQuotes(mem.trim(u8, line[0..sep], " \t"));
        if (target.len == 0) return error.InvalidSyntax;
        const names = try splitNameList(self.arena, line[sep + 3 ..]);
        if (names.len == 0) return error.InvalidSyntax;
        for (names) |name| try self.addClass(target, name);
    }

    fn addClass(self: *Parser, target: []const u8, class_name: []const u8) !void {
        if (self.findRequirement(target)) |req| {
            req.classes = try appendUniqueName(self.arena, req.classes, class_name);
            return;
        }
        if (self.findElement(target)) |element| {
            element.classes = try appendUniqueName(self.arena, element.classes, class_name);
        }
    }

    fn addStyles(self: *Parser, target: []const u8, styles: []const []const u8) !void {
        if (self.findRequirement(target)) |req| {
            req.styles = try appendStyles(self.arena, req.styles, styles);
            return;
        }
        if (self.findElement(target)) |element| {
            element.styles = try appendStyles(self.arena, element.styles, styles);
        }
    }

    fn findRequirement(self: *Parser, name: []const u8) ?*Requirement {
        for (self.reqs.items) |*req| {
            if (mem.eql(u8, req.name, name)) return req;
        }
        return null;
    }

    fn findElement(self: *Parser, name: []const u8) ?*Element {
        for (self.elems.items) |*element| {
            if (mem.eql(u8, element.name, name)) return element;
        }
        return null;
    }

    fn relationship(self: *Parser, line: []const u8) !void {
        if (findOutsideQuotes(line, "<-")) |left_arrow| {
            const left = mem.trim(u8, line[0..left_arrow], " \t");
            const after = mem.trim(u8, line[left_arrow + 2 ..], " \t");
            const dash = findOutsideQuotes(after, "-") orelse return error.InvalidSyntax;
            const rel_word = mem.trim(u8, after[0..dash], " \t");
            const right = mem.trim(u8, after[dash + 1 ..], " \t");
            const kind = parseRelationKind(rel_word) orelse return error.InvalidSyntax;
            const dst = try parseName(left);
            const src = try parseName(right);
            try self.rels.append(self.arena, .{ .kind = kind, .src = src, .dst = dst });
            return;
        }
        const right_arrow = findOutsideQuotes(line, "->") orelse return error.InvalidSyntax;
        const before = mem.trim(u8, line[0..right_arrow], " \t");
        const right = mem.trim(u8, line[right_arrow + 2 ..], " \t");
        const dash = findOutsideQuotes(before, "-") orelse return error.InvalidSyntax;
        const left = mem.trim(u8, before[0..dash], " \t");
        const rel_word = mem.trim(u8, before[dash + 1 ..], " \t");
        const kind = parseRelationKind(rel_word) orelse return error.InvalidSyntax;
        const src = try parseName(left);
        const dst = try parseName(right);
        try self.rels.append(self.arena, .{ .kind = kind, .src = src, .dst = dst });
    }
};

/// Parse preprocessed requirement text into an arena-owned model.
pub fn parse(arena: Allocator, text: []const u8) !Model {
    var p: Parser = .{ .arena = arena };
    var lines: LineIter = .{ .rest = text };
    var header_seen = false;
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or isComment(line)) continue;
        if (!header_seen) {
            if (!ascii.eqlIgnoreCase(line, "requirementDiagram")) return error.InvalidSyntax;
            header_seen = true;
            continue;
        }
        try p.parseLine(line, &lines);
    }
    if (!header_seen) return error.InvalidSyntax;
    p.model.requirements = p.reqs.items;
    p.model.elements = p.elems.items;
    p.model.relations = p.rels.items;
    p.model.classes = p.class_defs.items;
    return p.model;
}

fn isComment(line: []const u8) bool {
    return line[0] == '#' or mem.startsWith(u8, line, "%%");
}

fn keywordRest(line: []const u8, keyword: []const u8) ?[]const u8 {
    if (line.len < keyword.len) return null;
    if (!ascii.eqlIgnoreCase(line[0..keyword.len], keyword)) return null;
    if (line.len == keyword.len) return "";
    const next = line[keyword.len];
    if (!(ascii.isWhitespace(next) or next == ':')) return null;
    return mem.trimStart(u8, line[keyword.len..], " \t");
}

fn parseDirection(value: []const u8) ?Direction {
    const trimmed = mem.trim(u8, value, " \t");
    if (ascii.eqlIgnoreCase(trimmed, "TB") or ascii.eqlIgnoreCase(trimmed, "TD")) return .TB;
    if (ascii.eqlIgnoreCase(trimmed, "BT")) return .BT;
    if (ascii.eqlIgnoreCase(trimmed, "LR")) return .LR;
    if (ascii.eqlIgnoreCase(trimmed, "RL")) return .RL;
    return null;
}

fn parseRisk(value: []const u8) ?Risk {
    const trimmed = mem.trim(u8, value, " \t");
    if (ascii.eqlIgnoreCase(trimmed, "low")) return .low;
    if (ascii.eqlIgnoreCase(trimmed, "medium")) return .medium;
    if (ascii.eqlIgnoreCase(trimmed, "high")) return .high;
    return null;
}

fn parseVerify(value: []const u8) ?VerifyMethod {
    const trimmed = mem.trim(u8, value, " \t");
    if (ascii.eqlIgnoreCase(trimmed, "analysis")) return .analysis;
    if (ascii.eqlIgnoreCase(trimmed, "demonstration")) return .demonstration;
    if (ascii.eqlIgnoreCase(trimmed, "inspection")) return .inspection;
    if (ascii.eqlIgnoreCase(trimmed, "test")) return .@"test";
    return null;
}

fn parseRelationKind(value: []const u8) ?RelationType {
    const trimmed = mem.trim(u8, value, " \t");
    if (ascii.eqlIgnoreCase(trimmed, "contains")) return .contains;
    if (ascii.eqlIgnoreCase(trimmed, "copies")) return .copies;
    if (ascii.eqlIgnoreCase(trimmed, "derives")) return .derives;
    if (ascii.eqlIgnoreCase(trimmed, "satisfies")) return .satisfies;
    if (ascii.eqlIgnoreCase(trimmed, "verifies")) return .verifies;
    if (ascii.eqlIgnoreCase(trimmed, "refines")) return .refines;
    if (ascii.eqlIgnoreCase(trimmed, "traces")) return .traces;
    return null;
}

fn parseBlockHeader(arena: Allocator, rest: []const u8) !BlockHeader {
    const brace = findOutsideQuotes(rest, "{") orelse return error.InvalidSyntax;
    const trailing = mem.trim(u8, rest[brace + 1 ..], " \t");
    if (trailing.len > 0) return error.InvalidSyntax;
    const head = rest[0..brace];
    var name_part = mem.trim(u8, head, " \t");
    var classes: []const []const u8 = &.{};
    if (findOutsideQuotes(head, ":::")) |sep| {
        name_part = mem.trim(u8, head[0..sep], " \t");
        classes = try splitNameList(arena, head[sep + 3 ..]);
    }
    const name = try parseName(name_part);
    return .{ .name = name, .classes = classes };
}

fn parseName(raw: []const u8) ![]const u8 {
    const trimmed = mem.trim(u8, raw, " \t");
    const name = stripQuotes(trimmed);
    if (name.len == 0) return error.InvalidSyntax;
    return name;
}

fn stripQuotes(value: []const u8) []const u8 {
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
        return value[1 .. value.len - 1];
    }
    return value;
}

fn findOutsideQuotes(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return null;
    var i: usize = 0;
    var in_quote = false;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (haystack[i] == '"') {
            in_quote = !in_quote;
            continue;
        }
        if (!in_quote and mem.startsWith(u8, haystack[i..], needle)) return i;
    }
    return null;
}

fn takeNameList(arena: Allocator, text: []const u8, pos: *usize) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    while (true) {
        skipSpaces(text, pos);
        if (pos.* >= text.len) break;
        const start = pos.*;
        if (text[pos.*] == '"') {
            pos.* += 1;
            while (pos.* < text.len and text[pos.*] != '"') pos.* += 1;
            if (pos.* < text.len) pos.* += 1;
        } else {
            while (pos.* < text.len and !ascii.isWhitespace(text[pos.*]) and
                text[pos.*] != ',') pos.* += 1;
        }
        const name = stripQuotes(mem.trim(u8, text[start..pos.*], " \t"));
        if (name.len > 0) try names.append(arena, name);
        skipSpaces(text, pos);
        if (pos.* < text.len and text[pos.*] == ',') {
            pos.* += 1;
            continue;
        }
        break;
    }
    return names.items;
}

fn splitNameList(arena: Allocator, text: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var it = mem.splitScalar(u8, text, ',');
    while (it.next()) |part| {
        const name = stripQuotes(mem.trim(u8, part, " \t"));
        if (name.len > 0) try names.append(arena, name);
    }
    return names.items;
}

fn splitStyles(arena: Allocator, text: []const u8) ![]const []const u8 {
    var styles: std.ArrayList([]const u8) = .empty;
    var it = mem.splitScalar(u8, text, ',');
    while (it.next()) |part| {
        const decl = mem.trim(u8, part, " \t");
        if (decl.len > 0) try styles.append(arena, decl);
    }
    return styles.items;
}

fn appendUniqueName(
    arena: Allocator,
    existing: []const []const u8,
    name: []const u8,
) ![]const []const u8 {
    for (existing) |item| {
        if (mem.eql(u8, item, name)) return existing;
    }
    const next = try arena.alloc([]const u8, existing.len + 1);
    @memcpy(next[0..existing.len], existing);
    next[existing.len] = name;
    return next;
}

fn appendStyles(
    arena: Allocator,
    existing: []const []const u8,
    more: []const []const u8,
) ![]const []const u8 {
    if (more.len == 0) return existing;
    const next = try arena.alloc([]const u8, existing.len + more.len);
    @memcpy(next[0..existing.len], existing);
    @memcpy(next[existing.len..], more);
    return next;
}

fn skipSpaces(text: []const u8, pos: *usize) void {
    while (pos.* < text.len and (text[pos.*] == ' ' or text[pos.*] == '\t')) pos.* += 1;
}

// ---------------------------------------------------------------------------
// Styles
// ---------------------------------------------------------------------------

const PaintColor = union(enum) {
    unset,
    none,
    color: scene.Color,

    fn resolve(self: PaintColor, fallback: scene.Color) ?scene.Color {
        return switch (self) {
            .unset => fallback,
            .none => null,
            .color => |color| color,
        };
    }
};

const ResolvedStyle = struct {
    fill: PaintColor = .unset,
    stroke: PaintColor = .unset,
    text_color: ?scene.Color = null,
    stroke_width: ?f32 = null,
    bold: bool = false,
    dash: []const f32 = &.{},
    dash_set: bool = false,
};

fn resolveStyle(
    arena: Allocator,
    classes_defs: []const ClassDef,
    classes: []const []const u8,
    direct: []const []const u8,
) ResolvedStyle {
    var style: ResolvedStyle = .{};
    for (classes_defs) |definition| {
        if (mem.eql(u8, definition.name, "default")) applyStyles(arena, &style, definition.styles);
    }
    for (classes) |class_name| {
        for (classes_defs) |definition| {
            if (mem.eql(u8, definition.name, class_name)) {
                applyStyles(arena, &style, definition.styles);
            }
        }
    }
    applyStyles(arena, &style, direct);
    return style;
}

fn applyStyles(arena: Allocator, style: *ResolvedStyle, styles: []const []const u8) void {
    for (styles) |declaration| applyDeclaration(arena, style, declaration);
}

fn applyDeclaration(arena: Allocator, style: *ResolvedStyle, declaration: []const u8) void {
    const colon = mem.findScalar(u8, declaration, ':') orelse return;
    const key = mem.trim(u8, declaration[0..colon], " \t");
    const value = mem.trim(u8, declaration[colon + 1 ..], " \t");
    if (ascii.eqlIgnoreCase(key, "fill")) {
        style.fill = parsePaintColor(value);
    } else if (ascii.eqlIgnoreCase(key, "stroke")) {
        style.stroke = parsePaintColor(value);
    } else if (ascii.eqlIgnoreCase(key, "color")) {
        switch (parsePaintColor(value)) {
            .color => |color| style.text_color = color,
            else => {},
        }
    } else if (ascii.eqlIgnoreCase(key, "stroke-width")) {
        if (parseLength(value)) |width| style.stroke_width = width;
    } else if (ascii.eqlIgnoreCase(key, "font-weight")) {
        style.bold = isBoldWeight(value);
    } else if (ascii.eqlIgnoreCase(key, "stroke-dasharray")) {
        style.dash = parseDash(arena, value) orelse style.dash;
        style.dash_set = true;
    }
}

fn parsePaintColor(value: []const u8) PaintColor {
    const trimmed = mem.trim(u8, value, " \t");
    if (ascii.eqlIgnoreCase(trimmed, "none") or ascii.eqlIgnoreCase(trimmed, "transparent")) {
        return .none;
    }
    if (parseHexColor(trimmed)) |color| return .{ .color = color };
    if (parseNamedColor(trimmed)) |color| return .{ .color = color };
    return .unset;
}

fn parseHexColor(value: []const u8) ?scene.Color {
    if (value.len == 0 or value[0] != '#') return null;
    const hex = value[1..];
    if (hex.len == 3) {
        const r = parseHexDigit(hex[0]) orelse return null;
        const g = parseHexDigit(hex[1]) orelse return null;
        const b = parseHexDigit(hex[2]) orelse return null;
        return .{ .r = r * 17, .g = g * 17, .b = b * 17, .a = 1.0 };
    }
    if (hex.len == 6 or hex.len == 8) {
        const r = std.fmt.parseInt(u8, hex[0..2], 16) catch return null;
        const g = std.fmt.parseInt(u8, hex[2..4], 16) catch return null;
        const b = std.fmt.parseInt(u8, hex[4..6], 16) catch return null;
        return .{ .r = r, .g = g, .b = b, .a = 1.0 };
    }
    return null;
}

fn parseHexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

fn rgbColor(r: u8, g: u8, b: u8) scene.Color {
    return .{ .r = r, .g = g, .b = b, .a = 1.0 };
}

fn parseNamedColor(value: []const u8) ?scene.Color {
    if (ascii.eqlIgnoreCase(value, "black")) return rgbColor(0, 0, 0);
    if (ascii.eqlIgnoreCase(value, "white")) return rgbColor(255, 255, 255);
    if (ascii.eqlIgnoreCase(value, "red")) return rgbColor(255, 0, 0);
    if (ascii.eqlIgnoreCase(value, "green")) return rgbColor(0, 128, 0);
    if (ascii.eqlIgnoreCase(value, "blue")) return rgbColor(0, 0, 255);
    if (ascii.eqlIgnoreCase(value, "yellow")) return rgbColor(255, 255, 0);
    if (ascii.eqlIgnoreCase(value, "gray") or ascii.eqlIgnoreCase(value, "grey")) {
        return rgbColor(128, 128, 128);
    }
    if (ascii.eqlIgnoreCase(value, "orange")) return rgbColor(255, 165, 0);
    if (ascii.eqlIgnoreCase(value, "purple")) return rgbColor(128, 0, 128);
    if (ascii.eqlIgnoreCase(value, "pink")) return rgbColor(255, 192, 203);
    return null;
}

fn parseLength(value: []const u8) ?f32 {
    var end = value.len;
    if (end >= 2 and ascii.eqlIgnoreCase(value[end - 2 ..], "px")) end -= 2;
    const number = mem.trim(u8, value[0..end], " \t");
    if (number.len == 0) return null;
    const parsed = std.fmt.parseFloat(f32, number) catch return null;
    if (!math.isFinite(parsed) or parsed < 0 or parsed > 100) return null;
    return parsed;
}

fn isBoldWeight(value: []const u8) bool {
    if (ascii.eqlIgnoreCase(value, "bold") or ascii.eqlIgnoreCase(value, "bolder")) return true;
    if (ascii.eqlIgnoreCase(value, "normal") or ascii.eqlIgnoreCase(value, "lighter")) {
        return false;
    }
    const number = std.fmt.parseInt(u16, value, 10) catch return false;
    return number >= 600;
}

fn parseDash(arena: Allocator, value: []const u8) ?[]const f32 {
    const trimmed = mem.trim(u8, value, " \t");
    if (trimmed.len == 0 or ascii.eqlIgnoreCase(trimmed, "none")) return &.{};
    var dashed: std.ArrayList(f32) = .empty;
    var i: usize = 0;
    while (i < trimmed.len) {
        while (i < trimmed.len and (ascii.isWhitespace(trimmed[i]) or trimmed[i] == ',')) i += 1;
        if (i >= trimmed.len) break;
        const start = i;
        while (i < trimmed.len and !ascii.isWhitespace(trimmed[i]) and trimmed[i] != ',') i += 1;
        const parsed = std.fmt.parseFloat(f32, trimmed[start..i]) catch return null;
        if (!math.isFinite(parsed) or parsed < 0) return null;
        dashed.append(arena, parsed) catch return null;
    }
    return dashed.items;
}

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------

const Row = struct {
    text: []const u8,
    width: f32,
};

const NodeView = struct {
    name: []const u8,
    kind_text: []const u8,
    rows: []const Row,
    h: f32 = 0.0,
    w: f32 = 0.0,
    header_h: f32 = 0.0,
    style: ResolvedStyle = .{},
    fill: scene.Color = .{ .r = 0xEC, .g = 0xEC, .b = 0xFF, .a = 1.0 },
    stroke: scene.Color = .{ .r = 0x93, .g = 0x70, .b = 0xDB, .a = 1.0 },
    stroke_width: f32 = 1.0,
    text_color: scene.Color = .{ .r = 0x33, .g = 0x33, .b = 0x33, .a = 1.0 },
};

const DrawnEdge = struct {
    relation: Relation,
    from: u32,
    to: u32,
};

const EdgeView = struct {
    route: []const graph.Point,
    label: []const u8,
    label_w: f32,
    label_h: f32,
    label_x: f32 = 0.0,
    label_y: f32 = 0.0,
    self_loop: bool = false,
    reach: f32 = 0.0,
    spread: f32 = 0.0,
    from_place: graph.NodePlacement = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    stroke: scene.Color = .{ .r = 0x33, .g = 0x33, .b = 0x33, .a = 1.0 },
    stroke_width: f32 = 1.0,
    dash: []const f32 = &.{},
};

const Bounds = struct {
    min_x: f32 = math.inf(f32),
    min_y: f32 = math.inf(f32),
    max_x: f32 = -math.inf(f32),
    max_y: f32 = -math.inf(f32),

    fn includePoint(self: *Bounds, point: scene.Point) void {
        self.min_x = @min(self.min_x, point.x);
        self.min_y = @min(self.min_y, point.y);
        self.max_x = @max(self.max_x, point.x);
        self.max_y = @max(self.max_y, point.y);
    }

    fn includeRect(self: *Bounds, rect: scene.Rect) void {
        self.includePoint(.{ .x = rect.x, .y = rect.y });
        self.includePoint(.{ .x = rect.x + rect.w, .y = rect.y + rect.h });
    }

    fn empty(self: *const Bounds) bool {
        return self.min_x == math.inf(f32);
    }
};

fn requirementKindLabel(kind: RequirementType) []const u8 {
    return switch (kind) {
        .requirement => "Requirement",
        .functional => "Functional Requirement",
        .interface => "Interface Requirement",
        .performance => "Performance Requirement",
        .physical => "Physical Requirement",
        .design_constraint => "Design Constraint",
    };
}

fn riskLabel(risk: Risk) []const u8 {
    return switch (risk) {
        .low => "Low",
        .medium => "Medium",
        .high => "High",
    };
}

fn verifyLabel(method: VerifyMethod) []const u8 {
    return switch (method) {
        .analysis => "Analysis",
        .demonstration => "Demonstration",
        .inspection => "Inspection",
        .@"test" => "Test",
    };
}

fn relationLabel(arena: Allocator, kind: RelationType) ![]const u8 {
    return arena.print("<<{s}>>", .{@tagName(kind)});
}

fn directionOf(direction: Direction) graph.Direction {
    return switch (direction) {
        .TB => .TB,
        .BT => .BT,
        .LR => .LR,
        .RL => .RL,
    };
}

fn measure(measurer: TextMeasurer, value: []const u8, size: f32, style: text_mod.Style) f32 {
    return measurer.width(value, size, style);
}

fn buildNodeViews(
    arena: Allocator,
    model: Model,
    opts: Options,
) ![]NodeView {
    const th = opts.theme;
    const count = model.requirements.len + model.elements.len;
    const views = try arena.alloc(NodeView, count);
    const detail_size = th.font_size * detail_scale;
    const name_size = th.font_size;
    const kind_line_h = detail_size * kind_line_factor;
    const name_line_h = name_size * name_line_factor;
    const row_line_h = detail_size * row_line_factor;
    const header_h = pad_y + kind_line_h + name_line_h;
    for (model.requirements, 0..) |req, i| {
        var rows: std.ArrayList(Row) = .empty;
        if (req.requirement_id.len > 0) {
            try appendRow(arena, &rows, opts, try arena.print("ID: {s}", .{
                req.requirement_id,
            }), detail_size);
        }
        if (req.text.len > 0) {
            try appendRow(arena, &rows, opts, try arena.print("Text: {s}", .{
                req.text,
            }), detail_size);
        }
        if (req.risk) |risk| {
            try appendRow(arena, &rows, opts, try arena.print("Risk: {s}", .{
                riskLabel(risk),
            }), detail_size);
        }
        if (req.verify_method) |method| {
            try appendRow(arena, &rows, opts, try arena.print("Verification: {s}", .{
                verifyLabel(method),
            }), detail_size);
        }
        const kind_text = try arena.print("<<{s}>>", .{requirementKindLabel(req.kind)});
        const style = resolveStyle(arena, model.classes, req.classes, req.styles);
        views[i] = try finishNodeView(
            opts,
            req.name,
            kind_text,
            rows.items,
            style,
            header_h,
            row_line_h,
        );
    }
    for (model.elements, 0..) |element, j| {
        var rows: std.ArrayList(Row) = .empty;
        if (element.element_type.len > 0) {
            try appendRow(arena, &rows, opts, try arena.print("Type: {s}", .{
                element.element_type,
            }), detail_size);
        }
        if (element.doc_ref.len > 0) {
            try appendRow(arena, &rows, opts, try arena.print("Doc Ref: {s}", .{
                element.doc_ref,
            }), detail_size);
        }
        const style = resolveStyle(arena, model.classes, element.classes, element.styles);
        views[model.requirements.len + j] = try finishNodeView(
            opts,
            element.name,
            "<<Element>>",
            rows.items,
            style,
            header_h,
            row_line_h,
        );
    }
    return views;
}

fn appendRow(
    arena: Allocator,
    rows: *std.ArrayList(Row),
    opts: Options,
    value: []const u8,
    size: f32,
) !void {
    const width = measure(opts.measurer, value, size, .{});
    try rows.append(arena, .{ .text = value, .width = width });
}

fn finishNodeView(
    opts: Options,
    name: []const u8,
    kind_text: []const u8,
    rows: []const Row,
    style: ResolvedStyle,
    header_h: f32,
    row_line_h: f32,
) !NodeView {
    const th = opts.theme;
    const detail_size = th.font_size * detail_scale;
    const name_w = measure(opts.measurer, name, th.font_size, .{ .bold = true });
    const kind_w = measure(opts.measurer, kind_text, detail_size, .{});
    var content_w = @max(name_w, kind_w);
    for (rows) |row| content_w = @max(content_w, row.width);
    const w = @max(min_node_width, content_w + 2 * pad_x);
    var h = header_h;
    if (rows.len > 0) {
        const rows_h: f32 = @as(f32, @floatFromInt(rows.len)) * row_line_h +
            @as(f32, @floatFromInt(rows.len - 1)) * row_gap;
        h += pad_y + rows_h + pad_y;
    }
    const fill = style.fill.resolve(th.primary_color) orelse th.background;
    const stroke = style.stroke.resolve(th.primary_border) orelse th.primary_border;
    return .{
        .name = name,
        .kind_text = kind_text,
        .rows = rows,
        .h = h,
        .w = w,
        .header_h = header_h,
        .style = style,
        .fill = fill,
        .stroke = stroke,
        .stroke_width = style.stroke_width orelse 1.0,
        .text_color = style.text_color orelse th.text_color,
    };
}

fn resolveNodeIndex(model: Model, name: []const u8) ?u32 {
    for (model.requirements, 0..) |req, i| {
        if (mem.eql(u8, req.name, name)) return @intCast(i);
    }
    if (model.elements.len == 0) return null;
    const offset: u32 = @intCast(model.requirements.len);
    for (model.elements, 0..) |element, j| {
        if (mem.eql(u8, element.name, name)) return offset + @as(u32, @intCast(j));
    }
    return null;
}

fn routeMidpoint(points: []const graph.Point) scene.Point {
    if (points.len == 1) return .{ .x = points[0].x, .y = points[0].y };
    var total: f32 = 0;
    for (points[1..], 1..) |point, i| {
        total += @abs(point.x - points[i - 1].x) + @abs(point.y - points[i - 1].y);
    }
    if (total <= 0) return .{ .x = points[0].x, .y = points[0].y };
    var remaining = total * 0.5;
    for (points[1..], 1..) |point, i| {
        const dx = point.x - points[i - 1].x;
        const dy = point.y - points[i - 1].y;
        const length = @abs(dx) + @abs(dy);
        if (length <= 0) continue;
        if (remaining <= length) {
            const t = remaining / length;
            return .{ .x = points[i - 1].x + dx * t, .y = points[i - 1].y + dy * t };
        }
        remaining -= length;
    }
    return .{ .x = points[points.len - 1].x, .y = points[points.len - 1].y };
}

fn addText(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    x: f32,
    y: f32,
    value: []const u8,
    size: f32,
    anchor: scene.TextAnchor,
    weight: scene.FontWeight,
    color: scene.Color,
) !void {
    if (value.len == 0) return;
    try items.append(arena, .{ .text = .{
        .pos = .{ .x = x, .y = y },
        .text = value,
        .size = size,
        .anchor = anchor,
        .baseline = .middle,
        .weight = weight,
        .color = color,
    } });
}

fn emitEdgePath(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    edge: EdgeView,
    shift_x: f32,
    shift_y: f32,
) !void {
    if (edge.self_loop) {
        const place = edge.from_place;
        const right = place.x + place.w + shift_x;
        const cy = place.y + place.h * 0.5 + shift_y;
        const reach = edge.reach;
        const spread = edge.spread;
        const start: scene.Point = .{ .x = right, .y = cy - spread };
        const c1: scene.Point = .{ .x = right + reach, .y = cy - spread };
        const c2: scene.Point = .{ .x = right + reach, .y = cy + spread };
        const end: scene.Point = .{ .x = right, .y = cy + spread };
        const ops = try arena.alloc(scene.PathOp, 2);
        ops[0] = .{ .move_to = start };
        ops[1] = .{ .cubic_to = .{ .c1 = c1, .c2 = c2, .to = end } };
        try items.append(arena, .{ .path = .{ .ops = ops, .paint = .{
            .stroke = edge.stroke,
            .stroke_width = edge.stroke_width,
            .dash = edge.dash,
            .line_cap = .round,
        } } });
        try appendArrowhead(arena, items, end, .{ .x = -1, .y = 0 }, edge.stroke);
        return;
    }
    if (edge.route.len < 2) return;
    const ops = try arena.alloc(scene.PathOp, edge.route.len);
    ops[0] = .{ .move_to = .{
        .x = edge.route[0].x + shift_x,
        .y = edge.route[0].y + shift_y,
    } };
    for (edge.route[1..], 1..) |point, i| {
        ops[i] = .{ .line_to = .{ .x = point.x + shift_x, .y = point.y + shift_y } };
    }
    try items.append(arena, .{ .path = .{ .ops = ops, .paint = .{
        .stroke = edge.stroke,
        .stroke_width = edge.stroke_width,
        .dash = edge.dash,
        .line_cap = .round,
    } } });
    const last = edge.route[edge.route.len - 1];
    const prev = edge.route[edge.route.len - 2];
    var dx = last.x - prev.x;
    var dy = last.y - prev.y;
    const length = @sqrt(dx * dx + dy * dy);
    if (length > 0) {
        dx /= length;
        dy /= length;
        try appendArrowhead(
            arena,
            items,
            .{ .x = last.x + shift_x, .y = last.y + shift_y },
            .{ .x = dx, .y = dy },
            edge.stroke,
        );
    }
}

fn appendArrowhead(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    tip: scene.Point,
    direction: scene.Point,
    color: scene.Color,
) !void {
    const dx = direction.x;
    const dy = direction.y;
    const base_x = tip.x - dx * arrow_length;
    const base_y = tip.y - dy * arrow_length;
    const perp_x = -dy * arrow_half;
    const perp_y = dx * arrow_half;
    const ops = try arena.alloc(scene.PathOp, 4);
    ops[0] = .{ .move_to = tip };
    ops[1] = .{ .line_to = .{ .x = base_x + perp_x, .y = base_y + perp_y } };
    ops[2] = .{ .line_to = .{ .x = base_x - perp_x, .y = base_y - perp_y } };
    ops[3] = .close;
    try items.append(arena, .{ .path = .{ .ops = ops, .paint = .{
        .fill = color,
        .stroke = color,
        .stroke_width = 1.0,
        .line_join = .round,
    } } });
}

/// Lay out a parsed requirement model into a scene.
pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    if (model.relations.len > opts.limits.max_edges) return error.TooManyEdges;
    const node_count = model.requirements.len + model.elements.len;
    const views = try buildNodeViews(arena, model, opts);
    const title_text = model.title;
    var items: std.ArrayList(scene.Item) = .empty;

    if (node_count == 0) {
        return emptyScene(arena, &items, model, opts, title_text);
    }

    const node_inputs = try arena.alloc(graph.NodeInput, node_count);
    for (views, 0..) |view, i| {
        node_inputs[i] = .{ .size = .{ .w = view.w, .h = view.h } };
    }
    var drawn: std.ArrayList(DrawnEdge) = .empty;
    var edge_inputs: std.ArrayList(graph.EdgeInput) = .empty;
    for (model.relations) |relation| {
        const from = resolveNodeIndex(model, relation.src) orelse continue;
        const to = resolveNodeIndex(model, relation.dst) orelse continue;
        try drawn.append(arena, .{ .relation = relation, .from = from, .to = to });
        try edge_inputs.append(arena, .{ .from = from, .to = to, .min_len = 1 });
    }
    const result = try graph.layout(arena, node_inputs, edge_inputs.items, .{
        .direction = directionOf(model.direction),
        .node_spacing = node_spacing,
        .rank_spacing = rank_spacing,
    });

    const detail_size = th.font_size * detail_scale;
    const edge_label_h = detail_size * 1.4 + 4.0;
    var edges = try arena.alloc(EdgeView, drawn.items.len);
    var bounds: Bounds = .{};
    bounds.includeRect(.{ .x = 0, .y = 0, .w = result.width, .h = result.height });
    for (result.nodes) |place| {
        bounds.includeRect(.{ .x = place.x, .y = place.y, .w = place.w, .h = place.h });
    }
    var loop_seen = try arena.alloc(u32, node_count);
    @memset(loop_seen, 0);
    for (drawn.items, 0..) |edge, i| {
        const route = result.routes[i].points;
        const label_text = try relationLabel(arena, edge.relation.kind);
        const label_w = measure(opts.measurer, label_text, detail_size, .{}) + 8.0;
        var view: EdgeView = .{
            .route = route,
            .label = label_text,
            .label_w = label_w,
            .label_h = edge_label_h,
            .stroke = th.line_color,
            .stroke_width = 1.0,
            .dash = &edge_dash,
        };
        if (edge.from == edge.to) {
            const place = result.nodes[edge.from];
            const index = loop_seen[edge.from];
            loop_seen[edge.from] = index + 1;
            view.self_loop = true;
            view.from_place = place;
            view.reach = loop_reach + @as(f32, @floatFromInt(index)) * loop_step;
            const spread_limit = @max(place.h * 0.45, 0.0);
            view.spread = @min(
                loop_spread_max + @as(f32, @floatFromInt(index)) * 4.0,
                spread_limit,
            );
            const right = place.x + place.w;
            const cy = place.y + place.h * 0.5;
            view.label_x = right + view.reach * 0.75 + 6.0 + view.label_w * 0.5;
            view.label_y = cy;
            bounds.includePoint(.{ .x = right + view.reach, .y = cy - view.spread });
            bounds.includePoint(.{ .x = right + view.reach, .y = cy + view.spread });
        } else {
            const mid = routeMidpoint(route);
            view.label_x = mid.x;
            view.label_y = mid.y;
            for (route) |point| bounds.includePoint(.{ .x = point.x, .y = point.y });
        }
        bounds.includeRect(.{
            .x = view.label_x - view.label_w * 0.5,
            .y = view.label_y - view.label_h * 0.5,
            .w = view.label_w,
            .h = view.label_h,
        });
        edges[i] = view;
    }

    const title_h: f32 = if (title_text != null) th.font_size * 1.5 else 0.0;
    const title_w: f32 = if (title_text) |title|
        measure(opts.measurer, title, th.font_size, .{ .bold = true })
    else
        0.0;
    const bounds_w = @max(bounds.max_x - bounds.min_x, 0.0);
    const bounds_h = @max(bounds.max_y - bounds.min_y, 0.0);
    const title_band: f32 = if (title_text != null) title_h + title_gap else 0.0;
    const content_w = @max(bounds_w, title_w);
    const view_w = @max(content_w + 2 * margin, 2 * margin);
    const view_h = @max(bounds_h + title_band + 2 * margin, 2 * margin);
    const shift_x = margin + (view_w - 2 * margin - bounds_w) * 0.5 - bounds.min_x;
    const shift_y = margin + title_band - bounds.min_y;

    if (title_text) |title| {
        try addText(
            arena,
            &items,
            view_w * 0.5,
            margin + title_h * 0.5,
            title,
            th.font_size,
            .middle,
            .bold,
            th.text_color,
        );
    }

    // Edges go behind nodes so routes disappear into boxes; labels go last.
    for (edges) |edge| try emitEdgePath(arena, &items, edge, shift_x, shift_y);

    for (views, 0..) |view, i| {
        const place = result.nodes[i];
        const x = place.x + shift_x;
        const y = place.y + shift_y;
        try items.append(arena, .{ .rect = .{
            .rect = .{ .x = x, .y = y, .w = place.w, .h = place.h },
            .radius = th.radius,
            .paint = .{
                .fill = view.fill,
                .stroke = view.stroke,
                .stroke_width = view.stroke_width,
            },
        } });
        const divider_y = y + view.header_h;
        const divider = try arena.alloc(scene.PathOp, 2);
        divider[0] = .{ .move_to = .{ .x = x, .y = divider_y } };
        divider[1] = .{ .line_to = .{ .x = x + place.w, .y = divider_y } };
        try items.append(arena, .{ .path = .{ .ops = divider, .paint = .{
            .stroke = view.stroke,
            .stroke_width = 1.0,
        } } });
        const detail_size_nd = th.font_size * detail_scale;
        const kind_line_h = detail_size_nd * kind_line_factor;
        const name_line_h = th.font_size * name_line_factor;
        const row_line_h = detail_size_nd * row_line_factor;
        const text_x = x + pad_x;
        const kind_color: scene.Color = if (view.style.text_color) |color| color else th.text_color;
        try addText(
            arena,
            &items,
            text_x,
            y + pad_y + kind_line_h * 0.5,
            view.kind_text,
            detail_size_nd,
            .start,
            if (view.style.bold) .bold else .normal,
            kind_color,
        );
        try addText(
            arena,
            &items,
            text_x,
            y + pad_y + kind_line_h + name_line_h * 0.5,
            view.name,
            th.font_size,
            .start,
            .bold,
            view.text_color,
        );
        var row_y = divider_y + pad_y;
        for (view.rows) |row| {
            try addText(
                arena,
                &items,
                text_x,
                row_y + row_line_h * 0.5,
                row.text,
                detail_size_nd,
                .start,
                if (view.style.bold) .bold else .normal,
                view.text_color,
            );
            row_y += row_line_h + row_gap;
        }
    }

    for (edges) |edge| {
        const lx = edge.label_x + shift_x;
        const ly = edge.label_y + shift_y;
        try items.append(arena, .{ .rect = .{
            .rect = .{
                .x = lx - edge.label_w * 0.5,
                .y = ly - edge.label_h * 0.5,
                .w = edge.label_w,
                .h = edge.label_h,
            },
            .radius = 2.0,
            .paint = .{ .fill = th.background },
        } });
        try addText(
            arena,
            &items,
            lx,
            ly,
            edge.label,
            detail_size,
            .middle,
            .normal,
            th.text_color,
        );
    }

    return .{
        .view_box = .{ .x = 0, .y = 0, .w = view_w, .h = view_h },
        .items = items.items,
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

fn emptyScene(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    model: Model,
    opts: Options,
    title_text: ?[]const u8,
) !scene.Scene {
    const th = opts.theme;
    const size: f32 = @max(2 * margin, 32.0);
    if (title_text) |title| {
        const width = measure(opts.measurer, title, th.font_size, .{ .bold = true });
        const view_w = @max(size, width + 2 * margin);
        const title_h = th.font_size * 1.5;
        const view_h = @max(size, title_h + title_gap + 2 * margin);
        try addText(
            arena,
            items,
            view_w * 0.5,
            margin + title_h * 0.5,
            title,
            th.font_size,
            .middle,
            .bold,
            th.text_color,
        );
        return .{
            .view_box = .{ .x = 0, .y = 0, .w = view_w, .h = view_h },
            .items = items.items,
            .background = th.sceneBackground(),
            .font_family = th.font_family,
            .title = model.acc_title orelse model.title,
            .desc = model.acc_descr,
        };
    }
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = size, .h = size },
        .items = items.items,
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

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

fn renderSvg(arena: Allocator, source: []const u8, opts: Options) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var out: Io.Writer.Allocating = .init(arena);
    try svg_mod.write(&sc, &out.writer);
    return out.written();
}

fn expectPointInside(box: scene.Rect, point: scene.Point) !void {
    try testing.expect(point.isFinite());
    try testing.expect(point.x >= box.x - 0.05);
    try testing.expect(point.x <= box.x + box.w + 0.05);
    try testing.expect(point.y >= box.y - 0.05);
    try testing.expect(point.y <= box.y + box.h + 0.05);
}

fn expectRectInside(box: scene.Rect, rect: scene.Rect) !void {
    try testing.expect(rect.isFinite());
    try testing.expect(rect.x >= box.x - 0.05);
    try testing.expect(rect.y >= box.y - 0.05);
    try testing.expect(rect.x + rect.w <= box.x + box.w + 0.05);
    try testing.expect(rect.y + rect.h <= box.y + box.h + 0.05);
}

fn expectSceneInside(sc: *const scene.Scene) !void {
    const box = sc.view_box;
    try testing.expect(box.isFinite());
    try testing.expect(box.w > 0 and box.h > 0);
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| try expectRectInside(box, r.rect),
            .ellipse => |e| try expectRectInside(box, e.rect),
            .text => |t| try expectPointInside(box, t.pos),
            .path => |p| {
                for (p.ops) |op| {
                    switch (op) {
                        .move_to => |pt| try expectPointInside(box, pt),
                        .line_to => |pt| try expectPointInside(box, pt),
                        .quad_to => |q| {
                            try expectPointInside(box, q.ctrl);
                            try expectPointInside(box, q.to);
                        },
                        .cubic_to => |c| {
                            try expectPointInside(box, c.c1);
                            try expectPointInside(box, c.c2);
                            try expectPointInside(box, c.to);
                        },
                        .arc_to => |a| {
                            try testing.expect(math.isFinite(a.rx) and math.isFinite(a.ry));
                            try expectPointInside(box, a.to);
                        },
                        .close => {},
                    }
                }
            },
        }
    }
}

fn expectCleanSvg(bytes: []const u8) !void {
    try testing.expectStringStartsWith(bytes, "<svg ");
    try testing.expectStringEndsWith(bytes, "</svg>");
    try testing.expect(mem.find(u8, bytes, "viewBox=\"") != null);
    try testing.expect(mem.find(u8, bytes, "NaN") == null);
    try testing.expect(mem.find(u8, bytes, "inf") == null);
    try testing.expect(mem.find(u8, bytes, "-0\"") == null);
    try testing.expect(mem.find(u8, bytes, "-0 ") == null);
}

fn readDocs(arena: Allocator) ![]const std.json.Value {
    const bytes = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/requirement-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    return parsed.array.items;
}

test "requirement: all 9 docs examples parse and render deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const items = try readDocs(arena);
    try testing.expectEqual(@as(usize, 9), items.len);
    const expected = [_][]const []const u8{
        &.{ "test_req", "the test text.", "test_entity", "simulation", "satisfies" },
        &.{
            "checkout_req",                   "payment_req", "checkout_service",
            "Orders must be payable online.", "contains",    "satisfies",
        },
        &.{
            "checkout_req",                   "payment_req", "checkout_service",
            "Orders must be payable online.", "contains",    "satisfies",
        },
        &.{ "__test_req__", "*italicized text*", "**bold text**", "Verification: Test" },
        &.{
            "test_req",  "test_req2",    "test_req3",    "test_req4", "test_req5",
            "test_req6", "test_entity2", "test_entity3", "copies",    "traces",
            "derives",   "refines",      "verifies",     "contains",  "satisfies",
        },
        &.{ "test_req", "test_entity", "satisfies" },
        &.{ "test_req", "styling example", "#ffffaa", "#ff99ff" },
        &.{ "test_req", "class styling example" },
        &.{ "test_req", "class styling example", "font-weight=\"bold\"", "#ff99ff" },
    };
    for (items, 0..) |item, index| {
        const source = stripFrontmatter(item.string);
        const first = renderSvg(arena, source, .{}) catch |err| {
            print("requirement docs[{d}] render failed: {s}\n", .{
                index, @errorName(err),
            });
            return err;
        };
        try expectCleanSvg(first);
        const sc = try renderScene(arena, source, .{});
        try expectSceneInside(&sc);
        try testing.expect(sc.items.len > 0);
        try testing.expect(mem.find(u8, first, "<text ") != null);
        for (expected[index]) |needle| {
            try testing.expect(mem.find(u8, first, needle) != null);
        }
        const second = try renderSvg(arena, source, .{});
        try testing.expectEqualStrings(first, second);
    }
}

test "requirement: parse requirement fields, elements, relations, and direction" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const items = try readDocs(arena);

    const first = try parse(arena, stripFrontmatter(items[0].string));
    try testing.expectEqual(@as(usize, 1), first.requirements.len);
    const req = first.requirements[0];
    try testing.expectEqualStrings("test_req", req.name);
    try testing.expectEqual(RequirementType.requirement, req.kind);
    try testing.expectEqualStrings("1", req.requirement_id);
    try testing.expectEqualStrings("the test text.", req.text);
    try testing.expectEqual(Risk.high, req.risk.?);
    try testing.expectEqual(VerifyMethod.@"test", req.verify_method.?);
    try testing.expectEqual(@as(usize, 1), first.elements.len);
    try testing.expectEqualStrings("test_entity", first.elements[0].name);
    try testing.expectEqualStrings("simulation", first.elements[0].element_type);
    try testing.expectEqual(@as(usize, 1), first.relations.len);
    try testing.expectEqual(RelationType.satisfies, first.relations[0].kind);
    try testing.expectEqualStrings("test_entity", first.relations[0].src);
    try testing.expectEqualStrings("test_req", first.relations[0].dst);

    const kinds = try parse(arena, stripFrontmatter(items[4].string));
    try testing.expectEqual(@as(usize, 6), kinds.requirements.len);
    try testing.expectEqual(RequirementType.requirement, kinds.requirements[0].kind);
    try testing.expectEqual(RequirementType.functional, kinds.requirements[1].kind);
    try testing.expectEqual(RequirementType.performance, kinds.requirements[2].kind);
    try testing.expectEqual(RequirementType.interface, kinds.requirements[3].kind);
    try testing.expectEqual(RequirementType.physical, kinds.requirements[4].kind);
    try testing.expectEqual(RequirementType.design_constraint, kinds.requirements[5].kind);
    try testing.expectEqual(@as(usize, 3), kinds.elements.len);
    try testing.expectEqualStrings("word doc", kinds.elements[1].element_type);
    try testing.expectEqualStrings("reqs/test_entity", kinds.elements[1].doc_ref);
    try testing.expectEqualStrings("github.com/all_the_tests", kinds.elements[2].doc_ref);
    try testing.expectEqual(@as(usize, 8), kinds.relations.len);
    const reversed = kinds.relations[7];
    try testing.expectEqual(RelationType.copies, reversed.kind);
    try testing.expectEqualStrings("test_entity2", reversed.src);
    try testing.expectEqualStrings("test_req", reversed.dst);
    try testing.expectEqual(RelationType.verifies, kinds.relations[6].kind);

    const directional = try parse(arena, stripFrontmatter(items[5].string));
    try testing.expectEqual(Direction.LR, directional.direction);
}

test "requirement: accessibility fields, styles, and classes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "requirementDiagram\n" ++
        "accTitle: test title\n" ++
        "accDescr {\n" ++
        "  first line\n" ++
        "  second line\n" ++
        "}\n" ++
        "requirement req:::important {\n" ++
        "  id: 1\n" ++
        "  text: styled\n" ++
        "  risk: low\n" ++
        "  verifymethod: inspection\n" ++
        "}\n" ++
        "element el {\n" ++
        "  type: service\n" ++
        "}\n" ++
        "classDef important font-weight:bold,fill:#f96\n" ++
        "class el important\n" ++
        "style req fill:#ffa,stroke:#000,color:green\n";
    const model = try parse(arena, source);
    try testing.expectEqualStrings("test title", model.acc_title.?);
    try testing.expectEqualStrings("first line\nsecond line", model.acc_descr.?);
    try testing.expectEqual(@as(usize, 1), model.classes.len);
    try testing.expectEqualStrings("important", model.requirements[0].classes[0]);
    try testing.expectEqualStrings("important", model.elements[0].classes[0]);
    try testing.expectEqual(@as(usize, 3), model.requirements[0].styles.len);
    const sc = try renderScene(arena, source, .{});
    try expectSceneInside(&sc);
    try testing.expectEqualStrings("test title", sc.title.?);
    try testing.expectEqualStrings("first line\nsecond line", sc.desc.?);
    var saw_req_fill = false;
    var saw_element_bold = false;
    var saw_green = false;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                if (r.paint.fill) |fill| {
                    if (fill.r == 255 and fill.g == 255 and fill.b == 170) saw_req_fill = true;
                }
            },
            .text => |t| {
                if (mem.eql(u8, t.text, "Type: service") and t.weight == .bold) {
                    saw_element_bold = true;
                }
                if (t.color.g == 128 and t.color.r == 0 and t.color.b == 0) saw_green = true;
            },
            else => {},
        }
    }
    try testing.expect(saw_req_fill);
    try testing.expect(saw_element_bold);
    try testing.expect(saw_green);

    // Docs 6 and 8 apply inline styles to requirements and elements.
    const docs = try readDocs(arena);
    const styled = try renderSvg(arena, stripFrontmatter(docs[6].string), .{});
    try testing.expect(mem.find(u8, styled, "#ffa") == null);
    try testing.expect(mem.find(u8, styled, "#ffffaa") != null);
    try testing.expect(mem.find(u8, styled, "#f9f") == null);
    try testing.expect(mem.find(u8, styled, "#ff99ff") != null);
    const classed = try renderSvg(arena, stripFrontmatter(docs[8].string), .{});
    try testing.expect(mem.find(u8, classed, "font-weight=\"bold\"") != null);
}

test "requirement: edge cases, self loops, parallel relations, and errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const empty_svg = try renderSvg(arena, "requirementDiagram\n", .{});
    try expectCleanSvg(empty_svg);
    const empty_sc = try renderScene(arena, "requirementDiagram\n", .{});
    try expectSceneInside(&empty_sc);

    const loop_source =
        "requirementDiagram\n" ++
        "requirement a {\n  id: 1\n  text: loops\n}\n" ++
        "requirement b {\n  id: 2\n  text: target\n}\n" ++
        "a - traces -> a\n" ++
        "a - traces -> b\n" ++
        "a - contains -> b\n" ++
        "a - satisfies -> missing\n";
    const loop_sc = try renderScene(arena, loop_source, .{});
    try expectSceneInside(&loop_sc);
    const loop_svg = try renderSvg(arena, loop_source, .{});
    try expectCleanSvg(loop_svg);
    try testing.expect(mem.find(u8, loop_svg, "traces") != null);
    try testing.expect(mem.find(u8, loop_svg, "contains") != null);
    try testing.expect(mem.find(u8, loop_svg, "satisfies") == null);

    try testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "requirementDiagram\nrequirement open {\nid: 1\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "requirementDiagram\nrequirement bad {\nid: 1\nrisk: extreme\n}\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "requirementDiagram\nrequirement bad {\nunknown: value\n}\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "requirementDiagram\na - unknownrel -> b\n"),
    );
    try testing.expectError(error.InvalidSyntax, parse(arena, "requirementDiagram\na - traces\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "requirementDiagram\nelement x\n"));
}

test "requirement: generated larger diagram renders deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "requirementDiagram\n");
    for (0..16) |i| {
        try source.print(
            arena,
            "requirement r{d} {{\n  id: {d}\n  text: Requirement number {d}\n" ++
                "  risk: {s}\n  verifymethod: test\n}}\n",
            .{ i, i, i, if (i % 3 == 0) "high" else if (i % 3 == 1) "medium" else "low" },
        );
    }
    for (0..8) |i| {
        try source.print(arena, "element e{d} {{\n  type: service\n}}\n", .{i});
    }
    for (0..15) |i| {
        try source.print(arena, "r{d} - derives -> r{d}\n", .{ i, i + 1 });
    }
    for (0..8) |i| {
        try source.print(arena, "e{d} - satisfies -> r{d}\n", .{ i, i * 2 });
    }
    const first = try renderSvg(arena, source.items, .{});
    const second = try renderSvg(arena, source.items, .{});
    try expectCleanSvg(first);
    try testing.expectEqualStrings(first, second);
    const sc = try renderScene(arena, source.items, .{});
    try expectSceneInside(&sc);
    try testing.expect(mem.find(u8, first, ">r0</text>") != null);
    try testing.expect(mem.find(u8, first, ">r15</text>") != null);
    try testing.expect(mem.find(u8, first, ">e7</text>") != null);
    try testing.expect(mem.find(u8, first, "&lt;&lt;derives&gt;&gt;") != null);
    try testing.expect(mem.find(u8, first, "&lt;&lt;satisfies&gt;&gt;") != null);
}
