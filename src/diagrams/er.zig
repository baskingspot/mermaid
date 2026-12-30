//! Entity-relationship diagram module: parser, model, and scene layout.
//!
//! `parse` turns preprocessed `erDiagram` text into an arena-owned `Model`;
//! `layout` places entity boxes with the generic layered graph engine and
//! emits an allocator-free `scene.Scene`; `renderScene` is parse plus layout.
//!
//! Syntax follows `mermaid@12.1.0` (`grammar/er/erDiagram.jison`): entities,
//! aliases and quoted names, attribute blocks (type, name, PK/FK/UK, comment),
//! crow's-foot relationships with symbolic or textual cardinalities, dotted
//! and solid identification lines, subgraphs, `direction`, `classDef`/`class`/
//! `style`/inline `:::class`, and accessibility metadata.
//!
//! Divergences (recorded in the worker report): subgraph ids referenced as
//! relationship endpoints render as entity boxes in addition to their group
//! boundary, nested subgraph directions are ignored (the root direction drives
//! the single graph layout), and frontmatter config is stripped before parse.
//!
//! Lifetime: model strings borrow `text` or live in `arena`; every scene slice
//! is allocated in the same arena. Keep both `text` and `arena` alive while
//! the model, scene, or SVG bytes are in use.

const std = @import("std");
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const graph = @import("../layout/graph.zig");
const options_mod = @import("../options.zig");
const Options = options_mod.Options;
const scene = @import("../scene.zig");
const Color = scene.Color;
const Point = scene.Point;
const Rect = scene.Rect;
const svg = @import("../svg.zig");
const text_mod = @import("../text.zig");
const theme_mod = @import("../theme.zig");
const Theme = theme_mod.Theme;

pub const Direction = graph.Direction;

pub const Cardinality = enum { zero_or_one, zero_or_more, one_or_more, only_one };

pub const Identification = enum { identifying, non_identifying };

pub const Attribute = struct {
    type: []const u8,
    name: []const u8,
    keys: []const []const u8,
    keys_text: []const u8,
    comment: ?[]const u8,

    pub fn init(type_: []const u8, name: []const u8) Attribute {
        return .{
            .type = type_,
            .name = name,
            .keys = &.{},
            .keys_text = "",
            .comment = null,
        };
    }
};

pub const Entity = struct {
    id: []const u8,
    label: []const u8,
    attributes: []const Attribute,
    css: []const []const u8,
    styles: []const []const u8,

    pub fn init(id: []const u8, label: []const u8) Entity {
        return .{
            .id = id,
            .label = label,
            .attributes = &.{},
            .css = &.{},
            .styles = &.{},
        };
    }
};

pub const Relationship = struct {
    from: u32,
    to: u32,
    left: Cardinality,
    right: Cardinality,
    identification: Identification,
    label: []const u8,

    pub fn init(
        from: u32,
        to: u32,
        left: Cardinality,
        right: Cardinality,
        identification: Identification,
    ) Relationship {
        return .{
            .from = from,
            .to = to,
            .left = left,
            .right = right,
            .identification = identification,
            .label = "",
        };
    }
};

pub const Subgraph = struct {
    id: []const u8,
    title: []const u8,
    parent: ?u32,
    members: []const u32,

    pub fn init(id: []const u8, title: []const u8) Subgraph {
        return .{
            .id = id,
            .title = title,
            .parent = null,
            .members = &.{},
        };
    }
};

pub const ClassDef = struct {
    name: []const u8,
    raw: []const u8,
};

pub const Model = struct {
    entities: []const Entity,
    relationships: []const Relationship,
    subgraphs: []const Subgraph,
    class_defs: []const ClassDef,
    direction: Direction,
    title: ?[]const u8,
    desc: ?[]const u8,

    pub const empty: Model = .{
        .entities = &.{},
        .relationships = &.{},
        .subgraphs = &.{},
        .class_defs = &.{},
        .direction = .TB,
        .title = null,
        .desc = null,
    };
};

// ---------------------------------------------------------------------------
// Style parsing (CSS-ish Mermaid declarations)
// ---------------------------------------------------------------------------

const Style = struct {
    fill: ?Color = null,
    fill_none: bool = false,
    stroke: ?Color = null,
    stroke_none: bool = false,
    stroke_width: ?f32 = null,
    dash: ?[]const f32 = null,
    text_color: ?Color = null,
};

const named_colors: std.StaticStringMap(Color) = .initComptime(.{
    .{ "red", Color{ .r = 0xFF, .g = 0x00, .b = 0x00, .a = 1.0 } },
    .{ "black", Color{ .r = 0x00, .g = 0x00, .b = 0x00, .a = 1.0 } },
    .{ "white", Color{ .r = 0xFF, .g = 0xFF, .b = 0xFF, .a = 1.0 } },
    .{ "blue", Color{ .r = 0x00, .g = 0x00, .b = 0xFF, .a = 1.0 } },
    .{ "green", Color{ .r = 0x00, .g = 0x80, .b = 0x00, .a = 1.0 } },
    .{ "lime", Color{ .r = 0x00, .g = 0xFF, .b = 0x00, .a = 1.0 } },
    .{ "yellow", Color{ .r = 0xFF, .g = 0xFF, .b = 0x00, .a = 1.0 } },
    .{ "orange", Color{ .r = 0xFF, .g = 0xA5, .b = 0x00, .a = 1.0 } },
    .{ "purple", Color{ .r = 0x80, .g = 0x00, .b = 0x80, .a = 1.0 } },
    .{ "pink", Color{ .r = 0xFF, .g = 0xC0, .b = 0xCB, .a = 1.0 } },
    .{ "gray", Color{ .r = 0x80, .g = 0x80, .b = 0x80, .a = 1.0 } },
    .{ "grey", Color{ .r = 0x80, .g = 0x80, .b = 0x80, .a = 1.0 } },
    .{ "silver", Color{ .r = 0xC0, .g = 0xC0, .b = 0xC0, .a = 1.0 } },
    .{ "cyan", Color{ .r = 0x00, .g = 0xFF, .b = 0xFF, .a = 1.0 } },
    .{ "aqua", Color{ .r = 0x00, .g = 0xFF, .b = 0xFF, .a = 1.0 } },
    .{ "magenta", Color{ .r = 0xFF, .g = 0x00, .b = 0xFF, .a = 1.0 } },
    .{ "fuchsia", Color{ .r = 0xFF, .g = 0x00, .b = 0xFF, .a = 1.0 } },
    .{ "navy", Color{ .r = 0x00, .g = 0x00, .b = 0x80, .a = 1.0 } },
    .{ "teal", Color{ .r = 0x00, .g = 0x80, .b = 0x80, .a = 1.0 } },
    .{ "maroon", Color{ .r = 0x80, .g = 0x00, .b = 0x00, .a = 1.0 } },
    .{ "olive", Color{ .r = 0x80, .g = 0x80, .b = 0x00, .a = 1.0 } },
    .{ "brown", Color{ .r = 0xA5, .g = 0x2A, .b = 0x2A, .a = 1.0 } },
    .{ "gold", Color{ .r = 0xFF, .g = 0xD7, .b = 0x00, .a = 1.0 } },
    .{ "indigo", Color{ .r = 0x4B, .g = 0x00, .b = 0x82, .a = 1.0 } },
    .{ "violet", Color{ .r = 0xEE, .g = 0x82, .b = 0xEE, .a = 1.0 } },
    .{ "coral", Color{ .r = 0xFF, .g = 0x7F, .b = 0x50, .a = 1.0 } },
    .{ "salmon", Color{ .r = 0xFA, .g = 0x80, .b = 0x72, .a = 1.0 } },
    .{ "darkred", Color{ .r = 0x8B, .g = 0x00, .b = 0x00, .a = 1.0 } },
    .{ "darkblue", Color{ .r = 0x00, .g = 0x00, .b = 0x8B, .a = 1.0 } },
    .{ "darkgreen", Color{ .r = 0x00, .g = 0x64, .b = 0x00, .a = 1.0 } },
    .{ "lightblue", Color{ .r = 0xAD, .g = 0xD8, .b = 0xE6, .a = 1.0 } },
    .{ "lightgreen", Color{ .r = 0x90, .g = 0xEE, .b = 0x90, .a = 1.0 } },
    .{ "transparent", Color{ .r = 0x00, .g = 0x00, .b = 0x00, .a = 0 } },
});

fn applyStyle(arena: Allocator, out: *Style, raw: []const u8) !void {
    var depth: u32 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= raw.len) : (i += 1) {
        const at_end = i == raw.len;
        const byte: u8 = if (at_end) 0 else raw[i];
        if (!at_end and byte == '(') depth += 1;
        if (!at_end and byte == ')' and depth > 0) depth -= 1;
        const separator = at_end or (depth == 0 and (byte == ';' or byte == ','));
        if (!separator) continue;
        const segment = mem.trim(u8, raw[start..i], " \t\r\n");
        if (segment.len > 0) try applyDeclaration(arena, out, segment);
        start = i + 1;
    }
}

fn applyDeclaration(arena: Allocator, out: *Style, decl: []const u8) !void {
    const colon = mem.findScalar(u8, decl, ':') orelse return;
    const prop = mem.trim(u8, decl[0..colon], " \t");
    const value = mem.trim(u8, decl[colon + 1 ..], " \t");
    if (prop.len == 0 or value.len == 0) return;
    if (std.ascii.eqlIgnoreCase(prop, "fill") or std.ascii.eqlIgnoreCase(prop, "background")) {
        applyFill(out, value);
    } else if (std.ascii.eqlIgnoreCase(prop, "stroke") or
        std.ascii.eqlIgnoreCase(prop, "border"))
    {
        applyStroke(out, value);
    } else if (std.ascii.eqlIgnoreCase(prop, "stroke-width") or
        std.ascii.eqlIgnoreCase(prop, "border-width"))
    {
        if (parseLength(value)) |width| out.stroke_width = width;
    } else if (std.ascii.eqlIgnoreCase(prop, "stroke-dasharray")) {
        out.dash = try parseDash(arena, value);
    } else if (std.ascii.eqlIgnoreCase(prop, "color")) {
        if (parseColor(value)) |color| out.text_color = color;
    }
}

fn applyFill(out: *Style, value: []const u8) void {
    if (std.ascii.eqlIgnoreCase(stripImportant(value), "none")) {
        out.fill = null;
        out.fill_none = true;
        return;
    }
    if (parseColor(value)) |color| {
        out.fill = color;
        out.fill_none = false;
    }
}

fn applyStroke(out: *Style, value: []const u8) void {
    const clean = stripImportant(value);
    if (std.ascii.eqlIgnoreCase(clean, "none")) {
        out.stroke = null;
        out.stroke_none = true;
        return;
    }
    if (parseColor(clean)) |color| {
        out.stroke = color;
        out.stroke_none = false;
        return;
    }
    var tokens = mem.tokenizeAny(u8, clean, " \t");
    while (tokens.next()) |token| {
        if (std.ascii.eqlIgnoreCase(token, "none")) {
            out.stroke = null;
            out.stroke_none = true;
            continue;
        }
        if (parseLength(token)) |width| {
            out.stroke_width = width;
            continue;
        }
        if (parseColor(token)) |color| {
            out.stroke = color;
            out.stroke_none = false;
        }
    }
}

fn stripImportant(value: []const u8) []const u8 {
    var clean = mem.trim(u8, value, " \t\r\n");
    if (clean.len >= 10 and std.ascii.eqlIgnoreCase(clean[clean.len - 10 ..], "!important")) {
        clean = mem.trim(u8, clean[0 .. clean.len - 10], " \t");
    }
    return clean;
}

fn parseDash(arena: Allocator, value: []const u8) !?[]const f32 {
    const clean = stripImportant(value);
    if (std.ascii.eqlIgnoreCase(clean, "none")) return &.{};
    var numbers: std.ArrayList(f32) = .empty;
    var tokens = mem.tokenizeAny(u8, clean, " \t,");
    while (tokens.next()) |token| {
        const number = std.fmt.parseFloat(f32, token) catch continue;
        if (!math.isFinite(number) or number < 0) continue;
        try numbers.append(arena, @min(number, 10_000.0));
    }
    if (numbers.items.len == 0) return null;
    const result = try numbers.toOwnedSlice(arena);
    return result;
}

fn parseLength(token: []const u8) ?f32 {
    var clean = stripImportant(token);
    if (clean.len == 0) return null;
    if (clean.len > 2 and std.ascii.eqlIgnoreCase(clean[clean.len - 2 ..], "px")) {
        clean = clean[0 .. clean.len - 2];
    }
    const number = std.fmt.parseFloat(f32, clean) catch return null;
    if (!math.isFinite(number) or number < 0) return null;
    return @min(number, 200.0);
}

fn hexNibble(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

fn hexPair(high: u8, low: u8) ?u8 {
    const h = hexNibble(high) orelse return null;
    const l = hexNibble(low) orelse return null;
    return h * 16 + l;
}

fn parseColor(raw: []const u8) ?Color {
    const token = stripImportant(raw);
    if (token.len == 0) return null;
    if (token[0] == '#') return parseHexColor(token[1..]);
    if (std.ascii.startsWithIgnoreCase(token, "rgb(") or
        std.ascii.startsWithIgnoreCase(token, "rgba("))
    {
        return parseRgbColor(token);
    }
    if (token.len > 24) return null;
    var lower: [24]u8 = undefined;
    for (token, 0..) |byte, index| lower[index] = std.ascii.toLower(byte);
    return named_colors.get(lower[0..token.len]);
}

fn parseHexColor(digits: []const u8) ?Color {
    switch (digits.len) {
        3, 4 => {
            const r = hexNibble(digits[0]) orelse return null;
            const g = hexNibble(digits[1]) orelse return null;
            const b = hexNibble(digits[2]) orelse return null;
            const a: u8 = if (digits.len == 4) (hexNibble(digits[3]) orelse return null) else 15;
            return .{
                .r = r * 17,
                .g = g * 17,
                .b = b * 17,
                .a = @as(f32, @floatFromInt(a * 17)) / 255.0,
            };
        },
        6, 8 => {
            const r = hexPair(digits[0], digits[1]) orelse return null;
            const g = hexPair(digits[2], digits[3]) orelse return null;
            const b = hexPair(digits[4], digits[5]) orelse return null;
            const a: u8 = if (digits.len == 8)
                (hexPair(digits[6], digits[7]) orelse return null)
            else
                255;
            return .{
                .r = r,
                .g = g,
                .b = b,
                .a = @as(f32, @floatFromInt(a)) / 255.0,
            };
        },
        else => return null,
    }
}

fn parseRgbColor(token: []const u8) ?Color {
    const open = mem.findScalar(u8, token, '(') orelse return null;
    const close = mem.findScalarPos(u8, token, open, ')') orelse return null;
    const inner = token[open + 1 .. close];
    var parts: [4][]const u8 = undefined;
    var count: usize = 0;
    var tokens = mem.tokenizeAny(u8, inner, " \t,");
    while (tokens.next()) |part| {
        if (count >= 4) return null;
        parts[count] = part;
        count += 1;
    }
    if (count < 3) return null;
    const r = parseChannel(parts[0]) orelse return null;
    const g = parseChannel(parts[1]) orelse return null;
    const b = parseChannel(parts[2]) orelse return null;
    var a: f32 = 1.0;
    if (count == 4) {
        const raw = parts[3];
        if (raw.len > 0 and raw[raw.len - 1] == '%') {
            const pct = std.fmt.parseFloat(f32, raw[0 .. raw.len - 1]) catch return null;
            a = pct / 100.0;
        } else {
            a = std.fmt.parseFloat(f32, raw) catch return null;
        }
        if (!math.isFinite(a)) return null;
        a = math.clamp(a, 0.0, 1.0);
    }
    return .{ .r = r, .g = g, .b = b, .a = a };
}

fn parseChannel(raw: []const u8) ?u8 {
    if (raw.len == 0) return null;
    if (raw[raw.len - 1] == '%') {
        const pct = std.fmt.parseFloat(f32, raw[0 .. raw.len - 1]) catch return null;
        if (!math.isFinite(pct)) return null;
        return @intFromFloat(math.clamp(pct * 2.55, 0.0, 255.0));
    }
    const number = std.fmt.parseFloat(f32, raw) catch return null;
    if (!math.isFinite(number)) return null;
    return @intFromFloat(math.clamp(number, 0.0, 255.0));
}

fn resolveStyle(arena: Allocator, m: *const Model, e: Entity) !Style {
    var style: Style = .{};
    for (m.class_defs) |def| {
        if (mem.eql(u8, def.name, "default")) try applyStyle(arena, &style, def.raw);
    }
    for (e.css) |css_name| {
        for (m.class_defs) |def| {
            if (mem.eql(u8, def.name, css_name)) try applyStyle(arena, &style, def.raw);
        }
    }
    for (e.styles) |raw| try applyStyle(arena, &style, raw);
    return style;
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

const DraftEntity = struct {
    id: []const u8,
    label: []const u8,
    attributes: std.ArrayList(Attribute) = .empty,
    css: std.ArrayList([]const u8) = .empty,
    styles: std.ArrayList([]const u8) = .empty,
};

const DraftSubgraph = struct {
    id: []const u8,
    title: []const u8,
    parent: ?u32 = null,
    members: std.ArrayList(u32) = .empty,
};

const PendingCss = struct {
    id: []const u8,
    class_name: []const u8,
};

const PendingStyle = struct {
    id: []const u8,
    raw: []const u8,
};

const ParsedRelationship = struct {
    from_name: []const u8,
    from_css: ?[]const u8,
    to_name: []const u8,
    to_css: ?[]const u8,
    left: Cardinality,
    right: Cardinality,
    identification: Identification,
    label: []const u8,
};

const Parser = struct {
    arena: Allocator,
    entities: std.ArrayList(DraftEntity) = .empty,
    entity_index: std.StringHashMapUnmanaged(u32) = .empty,
    relationships: std.ArrayList(Relationship) = .empty,
    subgraphs: std.ArrayList(DraftSubgraph) = .empty,
    class_defs: std.ArrayList(ClassDef) = .empty,
    pending_css: std.ArrayList(PendingCss) = .empty,
    pending_styles: std.ArrayList(PendingStyle) = .empty,
    current_subgraph: ?u32 = null,
    block_entity: ?u32 = null,
    direction: Direction = .TB,
    title: ?[]const u8 = null,
    desc: ?[]const u8 = null,
    seen_header: bool = false,

    fn run(self: *Parser, text: []const u8) !void {
        var lines: std.ArrayList([]const u8) = .empty;
        var it = mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            try lines.append(self.arena, mem.trimEnd(u8, line, "\r"));
        }
        var i: usize = 0;
        while (i < lines.items.len) : (i += 1) {
            const line = stripInlineComment(lines.items[i]);
            const trimmed = mem.trim(u8, line, " \t");
            if (trimmed.len == 0) continue;
            if (mem.startsWith(u8, trimmed, "%%")) continue;
            if (!self.seen_header) {
                if (asciiStartsWithIgnoreCase(trimmed, "erDiagram")) {
                    self.seen_header = true;
                    const rest = mem.trim(u8, trimmed["erDiagram".len..], " \t");
                    if (rest.len > 0) try self.statement(rest);
                    continue;
                }
                return error.SyntaxError;
            }
            if (self.block_entity != null) {
                if (mem.eql(u8, trimmed, "}")) {
                    self.block_entity = null;
                    continue;
                }
                try self.parseAttribute(self.block_entity.?, trimmed);
                continue;
            }
            if (mem.eql(u8, trimmed, "end") or
                (mem.startsWith(u8, trimmed, "end") and
                    (trimmed.len == 3 or std.ascii.isWhitespace(trimmed[3]))))
            {
                if (self.current_subgraph) |sg| {
                    self.current_subgraph = self.subgraphs.items[sg].parent;
                }
                continue;
            }
            if (wordStarts(trimmed, "subgraph")) {
                try self.parseSubgraph(trimmed);
                continue;
            }
            try self.statement(trimmed);
        }
        if (!self.seen_header) return error.SyntaxError;
        if (self.block_entity != null) return error.SyntaxError;
        if (self.current_subgraph != null) return error.SyntaxError;
    }

    fn statement(self: *Parser, trimmed: []const u8) !void {
        if (wordStarts(trimmed, "direction")) {
            const rest = mem.trim(u8, trimmed["direction".len..], " \t");
            if (self.current_subgraph == null) {
                if (parseDirectionWord(rest)) |dir| self.direction = dir;
            }
            return;
        }
        if (wordStarts(trimmed, "classDef")) return self.parseClassDef(trimmed);
        if (wordStarts(trimmed, "style")) return self.parseStyleStmt(trimmed);
        if (wordStarts(trimmed, "class")) return self.parseClassStmt(trimmed);
        if (mem.startsWith(u8, trimmed, "accTitle")) {
            self.title = afterColonValue(trimmed, "accTitle");
            return;
        }
        if (mem.startsWith(u8, trimmed, "accDescr")) {
            var rest = mem.trimStart(u8, trimmed["accDescr".len..], " \t");
            if (rest.len > 0 and rest[0] == ':') {
                rest = mem.trimStart(u8, rest[1..], " \t");
                if (rest.len > 0) self.desc = rest;
            }
            return;
        }
        if (parseRelationshipLine(trimmed)) |parsed| {
            try self.addRelationship(parsed);
            return;
        }
        try self.parseEntityStatement(trimmed);
    }

    fn parseClassDef(self: *Parser, trimmed: []const u8) !void {
        const rest = mem.trim(u8, trimmed["classDef".len..], " \t");
        if (rest.len == 0) return;
        const split = firstWhitespace(rest) orelse rest.len;
        const name = rest[0..split];
        const raw = mem.trim(u8, rest[split..], " \t");
        try self.class_defs.append(self.arena, .{ .name = name, .raw = raw });
    }

    fn parseClassStmt(self: *Parser, trimmed: []const u8) !void {
        const rest = mem.trim(u8, trimmed["class".len..], " \t");
        if (rest.len == 0) return;
        const last_start = mem.findLastAny(u8, rest, " \t") orelse return;
        const ids_text = mem.trim(u8, rest[0..last_start], " \t");
        const class_name = mem.trim(u8, rest[last_start..], " \t");
        if (ids_text.len == 0 or class_name.len == 0) return;
        var ids = mem.tokenizeAny(u8, ids_text, ", \t");
        while (ids.next()) |id| {
            if (id.len == 0) continue;
            try self.pending_css.append(self.arena, .{ .id = id, .class_name = class_name });
        }
    }

    fn parseStyleStmt(self: *Parser, trimmed: []const u8) !void {
        const rest = mem.trim(u8, trimmed["style".len..], " \t");
        if (rest.len == 0) return;
        const split = firstWhitespace(rest) orelse rest.len;
        const ids_text = rest[0..split];
        const raw = mem.trim(u8, rest[split..], " \t");
        if (raw.len == 0) return;
        var ids = mem.tokenizeAny(u8, ids_text, ", \t");
        while (ids.next()) |id| {
            if (id.len == 0) continue;
            try self.pending_styles.append(self.arena, .{ .id = id, .raw = raw });
        }
    }

    fn parseSubgraph(self: *Parser, trimmed: []const u8) !void {
        const rest = mem.trim(u8, trimmed["subgraph".len..], " \t");
        if (rest.len == 0) return;
        var id: []const u8 = undefined;
        var title: []const u8 = undefined;
        var pos: usize = 0;
        if (rest[0] == '"') {
            const close = mem.findScalarPos(u8, rest, 1, '"') orelse return error.SyntaxError;
            id = rest[1..close];
            title = id;
            pos = close + 1;
            while (pos < rest.len and std.ascii.isWhitespace(rest[pos])) pos += 1;
            if (pos < rest.len and rest[pos] == '[') {
                const end = mem.findScalarPos(u8, rest, pos, ']') orelse
                    return error.SyntaxError;
                title = unquote(mem.trim(u8, rest[pos + 1 .. end], " \t"));
                pos = end + 1;
            }
        } else {
            const name = parseEntityName(rest, &pos) orelse return;
            if (name.len == 0) return;
            id = name;
            title = name;
            while (pos < rest.len and std.ascii.isWhitespace(rest[pos])) pos += 1;
            if (pos < rest.len and rest[pos] == '[') {
                const end = mem.findScalarPos(u8, rest, pos, ']') orelse
                    return error.SyntaxError;
                title = unquote(mem.trim(u8, rest[pos + 1 .. end], " \t"));
                pos = end + 1;
            }
        }
        const idx: u32 = @intCast(self.subgraphs.items.len);
        try self.subgraphs.append(self.arena, .{
            .id = id,
            .title = title,
            .parent = self.current_subgraph,
        });
        if (self.entity_index.get(id)) |ei| {
            if (mem.eql(u8, self.entities.items[ei].label, id) and !mem.eql(u8, title, id)) {
                self.entities.items[ei].label = title;
            }
        }
        self.current_subgraph = idx;
    }

    fn parseEntityStatement(self: *Parser, trimmed: []const u8) !void {
        var pos: usize = 0;
        const name = parseEntityName(trimmed, &pos) orelse return;
        if (name.len == 0) return;
        while (pos < trimmed.len and std.ascii.isWhitespace(trimmed[pos])) pos += 1;
        var css: ?[]const u8 = null;
        if (mem.startsWith(u8, trimmed[pos..], ":::")) {
            pos += 3;
            const start = pos;
            while (pos < trimmed.len and !std.ascii.isWhitespace(trimmed[pos]) and
                trimmed[pos] != '[' and trimmed[pos] != '{')
            {
                pos += 1;
            }
            css = trimmed[start..pos];
            while (pos < trimmed.len and std.ascii.isWhitespace(trimmed[pos])) pos += 1;
        }
        var alias: ?[]const u8 = null;
        if (pos < trimmed.len and trimmed[pos] == '[') {
            const end = mem.findScalarPos(u8, trimmed, pos, ']') orelse return;
            const inner = mem.trim(u8, trimmed[pos + 1 .. end], " \t");
            if (inner.len > 0) alias = unquote(inner);
            pos = end + 1;
            while (pos < trimmed.len and std.ascii.isWhitespace(trimmed[pos])) pos += 1;
        }
        const idx = try self.getOrCreateEntity(name, alias);
        if (css) |value| try self.entities.items[idx].css.append(self.arena, value);
        try self.noteMember(idx);
        if (pos < trimmed.len and trimmed[pos] == '{') {
            const rest = mem.trim(u8, trimmed[pos + 1 ..], " \t");
            if (mem.startsWith(u8, rest, "}")) return;
            self.block_entity = idx;
        }
    }

    fn parseAttribute(self: *Parser, entity_idx: u32, line: []const u8) !void {
        var prefix = line;
        var comment: ?[]const u8 = null;
        var scan: usize = 0;
        var in_backtick = false;
        while (scan < line.len) : (scan += 1) {
            const ch = line[scan];
            if (ch == '`') {
                in_backtick = !in_backtick;
                continue;
            }
            if (!in_backtick and ch == '"') {
                const close = mem.findScalarPos(u8, line, scan + 1, '"') orelse break;
                comment = line[scan + 1 .. close];
                prefix = line[0..scan];
                break;
            }
        }
        var tokens: std.ArrayList([]const u8) = .empty;
        var pos: usize = 0;
        while (pos < prefix.len) {
            while (pos < prefix.len and std.ascii.isWhitespace(prefix[pos])) pos += 1;
            if (pos >= prefix.len) break;
            if (prefix[pos] == '`') {
                const close = mem.findScalarPos(u8, prefix, pos + 1, '`') orelse break;
                try tokens.append(self.arena, prefix[pos + 1 .. close]);
                pos = close + 1;
            } else {
                const start = pos;
                while (pos < prefix.len and !std.ascii.isWhitespace(prefix[pos])) pos += 1;
                try tokens.append(self.arena, prefix[start..pos]);
            }
        }
        if (tokens.items.len == 0) return;
        const type_name = tokens.items[0];
        const attr_name: []const u8 = if (tokens.items.len >= 2) tokens.items[1] else "";
        var keys: std.ArrayList([]const u8) = .empty;
        if (tokens.items.len > 2) {
            for (tokens.items[2..]) |token| {
                var parts = mem.tokenizeAny(u8, token, ",");
                while (parts.next()) |part| {
                    const key = mem.trim(u8, part, " \t");
                    if (std.ascii.eqlIgnoreCase(key, "PK")) {
                        try keys.append(self.arena, "PK");
                    } else if (std.ascii.eqlIgnoreCase(key, "FK")) {
                        try keys.append(self.arena, "FK");
                    } else if (std.ascii.eqlIgnoreCase(key, "UK")) {
                        try keys.append(self.arena, "UK");
                    }
                }
            }
        }
        const key_slice = try keys.toOwnedSlice(self.arena);
        var joined: std.ArrayList(u8) = .empty;
        for (key_slice, 0..) |key, i| {
            if (i > 0) try joined.appendSlice(self.arena, ", ");
            try joined.appendSlice(self.arena, key);
        }
        try self.entities.items[entity_idx].attributes.append(self.arena, .{
            .type = type_name,
            .name = attr_name,
            .keys = key_slice,
            .keys_text = joined.items,
            .comment = comment,
        });
    }

    fn addRelationship(self: *Parser, parsed: ParsedRelationship) !void {
        const from_idx = try self.getOrCreateEntity(parsed.from_name, null);
        const to_idx = try self.getOrCreateEntity(parsed.to_name, null);
        if (parsed.from_css) |css| try self.entities.items[from_idx].css.append(self.arena, css);
        if (parsed.to_css) |css| try self.entities.items[to_idx].css.append(self.arena, css);
        try self.noteMember(from_idx);
        try self.noteMember(to_idx);
        try self.relationships.append(self.arena, .{
            .from = from_idx,
            .to = to_idx,
            .left = parsed.left,
            .right = parsed.right,
            .identification = parsed.identification,
            .label = parsed.label,
        });
    }

    fn getOrCreateEntity(self: *Parser, raw_name: []const u8, alias: ?[]const u8) !u32 {
        const name = mem.trim(u8, raw_name, " \t");
        if (self.entity_index.get(name)) |idx| {
            if (alias) |value| self.entities.items[idx].label = value;
            return idx;
        }
        const idx: u32 = @intCast(self.entities.items.len);
        var label: []const u8 = name;
        if (alias) |value| {
            label = value;
        } else {
            for (self.subgraphs.items) |sg| {
                if (mem.eql(u8, sg.id, name)) {
                    label = sg.title;
                    break;
                }
            }
        }
        try self.entities.append(self.arena, .{ .id = name, .label = label });
        try self.entity_index.put(self.arena, name, idx);
        return idx;
    }

    fn noteMember(self: *Parser, entity_idx: u32) !void {
        const sg_idx = self.current_subgraph orelse return;
        const members = &self.subgraphs.items[sg_idx].members;
        for (members.items) |existing| {
            if (existing == entity_idx) return;
        }
        try members.append(self.arena, entity_idx);
    }

    fn finish(self: *Parser) !Model {
        for (self.pending_css.items) |pending| {
            for (self.entities.items) |*entity| {
                if (mem.eql(u8, entity.id, pending.id)) {
                    try entity.css.append(self.arena, pending.class_name);
                }
            }
        }
        for (self.pending_styles.items) |pending| {
            for (self.entities.items) |*entity| {
                if (mem.eql(u8, entity.id, pending.id)) {
                    try entity.styles.append(self.arena, pending.raw);
                }
            }
        }
        const entities = try self.arena.alloc(Entity, self.entities.items.len);
        for (self.entities.items, 0..) |*draft, i| {
            entities[i] = .{
                .id = draft.id,
                .label = draft.label,
                .attributes = try draft.attributes.toOwnedSlice(self.arena),
                .css = try draft.css.toOwnedSlice(self.arena),
                .styles = try draft.styles.toOwnedSlice(self.arena),
            };
        }
        const subgraphs = try self.arena.alloc(Subgraph, self.subgraphs.items.len);
        for (self.subgraphs.items, 0..) |*draft, i| {
            subgraphs[i] = .{
                .id = draft.id,
                .title = draft.title,
                .parent = draft.parent,
                .members = try draft.members.toOwnedSlice(self.arena),
            };
        }
        return .{
            .entities = entities,
            .relationships = try self.relationships.toOwnedSlice(self.arena),
            .subgraphs = subgraphs,
            .class_defs = try self.class_defs.toOwnedSlice(self.arena),
            .direction = self.direction,
            .title = self.title,
            .desc = self.desc,
        };
    }
};

fn asciiStartsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    if (text.len < prefix.len) return false;
    return std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

fn wordStarts(line: []const u8, keyword: []const u8) bool {
    if (!mem.startsWith(u8, line, keyword)) return false;
    if (line.len == keyword.len) return true;
    return std.ascii.isWhitespace(line[keyword.len]);
}

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn parseEntityName(text: []const u8, pos: *usize) ?[]const u8 {
    var p = pos.*;
    while (p < text.len and std.ascii.isWhitespace(text[p])) p += 1;
    if (p >= text.len) return null;
    if (text[p] == '"') {
        const close = mem.findScalarPos(u8, text, p + 1, '"') orelse return null;
        pos.* = close + 1;
        return text[p + 1 .. close];
    }
    const start = p;
    while (p < text.len) : (p += 1) {
        const ch = text[p];
        if (std.ascii.isWhitespace(ch)) break;
        if (ch == '[' or ch == ']' or ch == '{' or ch == '}' or ch == ':' or ch == '|' or
            ch == '"' or ch == ',' or ch == ';')
        {
            break;
        }
    }
    if (p == start) return null;
    pos.* = p;
    return text[start..p];
}

fn skipCssSuffix(text: []const u8, pos: *usize) ?[]const u8 {
    var p = pos.*;
    if (!mem.startsWith(u8, text[p..], ":::")) return null;
    p += 3;
    const start = p;
    while (p < text.len) : (p += 1) {
        const ch = text[p];
        if (std.ascii.isWhitespace(ch)) break;
        if (ch == '|' or ch == '}' or ch == '{' or ch == '[' or ch == ']' or ch == ':' or
            ch == '"')
        {
            break;
        }
    }
    pos.* = p;
    if (p == start) return null;
    return text[start..p];
}

const CardWord = struct {
    text: []const u8,
    card: Cardinality,
    word: bool = true,
};

const card_words = [_]CardWord{
    .{ .text = "zero or more", .card = .zero_or_more },
    .{ .text = "zero or many", .card = .zero_or_more },
    .{ .text = "one or more", .card = .one_or_more },
    .{ .text = "one or many", .card = .one_or_more },
    .{ .text = "one or zero", .card = .zero_or_one },
    .{ .text = "zero or one", .card = .zero_or_one },
    .{ .text = "only one", .card = .only_one },
    .{ .text = "many(0)", .card = .zero_or_more, .word = false },
    .{ .text = "many(1)", .card = .one_or_more, .word = false },
    .{ .text = "many", .card = .zero_or_more },
    .{ .text = "one", .card = .only_one },
    .{ .text = "1+", .card = .one_or_more, .word = false },
    .{ .text = "0+", .card = .zero_or_more, .word = false },
};

fn parseCardinality(text: []const u8, pos: *usize) ?Cardinality {
    var p = pos.*;
    while (p < text.len and std.ascii.isWhitespace(text[p])) p += 1;
    if (p >= text.len) return null;
    const rest = text[p..];
    const symbol_cards = [_]struct { text: []const u8, card: Cardinality }{
        .{ .text = "||", .card = .only_one },
        .{ .text = "|o", .card = .zero_or_one },
        .{ .text = "o|", .card = .zero_or_one },
        .{ .text = "}o", .card = .zero_or_more },
        .{ .text = "o{", .card = .zero_or_more },
        .{ .text = "}|", .card = .one_or_more },
        .{ .text = "|{", .card = .one_or_more },
    };
    for (symbol_cards) |entry| {
        if (mem.startsWith(u8, rest, entry.text)) {
            pos.* = p + entry.text.len;
            return entry.card;
        }
    }
    for (card_words) |entry| {
        if (!asciiStartsWithIgnoreCase(rest, entry.text)) continue;
        const after = p + entry.text.len;
        if (entry.word and after < text.len and isWordChar(text[after])) continue;
        if (!entry.word and after < text.len and isWordChar(text[after])) continue;
        pos.* = after;
        return entry.card;
    }
    if (rest[0] == '1') {
        if (rest.len == 1 or !isWordChar(rest[1])) {
            pos.* = p + 1;
            return .only_one;
        }
    }
    if (rest[0] == 'u' and rest.len >= 2) {
        const next = rest[1];
        if (next == '.' or next == '-' or next == '|') {
            pos.* = p + 1;
            return .only_one;
        }
    }
    return null;
}

fn parseRelType(text: []const u8, pos: *usize) ?Identification {
    var p = pos.*;
    while (p < text.len and std.ascii.isWhitespace(text[p])) p += 1;
    if (p >= text.len) return null;
    const rest = text[p..];
    if (asciiStartsWithIgnoreCase(rest, "optionally to")) {
        const after = p + "optionally to".len;
        if (after >= text.len or !isWordChar(text[after])) {
            pos.* = after;
            return .non_identifying;
        }
    }
    if (asciiStartsWithIgnoreCase(rest, "to")) {
        const after = p + 2;
        if (after >= text.len or !isWordChar(text[after])) {
            pos.* = after;
            return .identifying;
        }
    }
    if (mem.startsWith(u8, rest, "--")) {
        pos.* = p + 2;
        return .identifying;
    }
    if (mem.startsWith(u8, rest, "..")) {
        pos.* = p + 2;
        return .non_identifying;
    }
    if (mem.startsWith(u8, rest, ".-") or mem.startsWith(u8, rest, "-.")) {
        pos.* = p + 2;
        return .non_identifying;
    }
    return null;
}

fn parseRelationshipLine(trimmed: []const u8) ?ParsedRelationship {
    var pos: usize = 0;
    const from_name = parseEntityName(trimmed, &pos) orelse return null;
    if (from_name.len == 0) return null;
    while (pos < trimmed.len and std.ascii.isWhitespace(trimmed[pos])) pos += 1;
    const from_css = skipCssSuffix(trimmed, &pos);
    const left = parseCardinality(trimmed, &pos) orelse return null;
    const identification = parseRelType(trimmed, &pos) orelse return null;
    const right = parseCardinality(trimmed, &pos) orelse return null;
    while (pos < trimmed.len and std.ascii.isWhitespace(trimmed[pos])) pos += 1;
    const to_name = parseEntityName(trimmed, &pos) orelse return null;
    if (to_name.len == 0) return null;
    while (pos < trimmed.len and std.ascii.isWhitespace(trimmed[pos])) pos += 1;
    const to_css = skipCssSuffix(trimmed, &pos);
    while (pos < trimmed.len and std.ascii.isWhitespace(trimmed[pos])) pos += 1;
    if (pos >= trimmed.len or trimmed[pos] != ':') return null;
    const label = unquote(mem.trim(u8, trimmed[pos + 1 ..], " \t"));
    return .{
        .from_name = from_name,
        .from_css = from_css,
        .to_name = to_name,
        .to_css = to_css,
        .left = left,
        .right = right,
        .identification = identification,
        .label = label,
    };
}

fn unquote(text: []const u8) []const u8 {
    if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') {
        return text[1 .. text.len - 1];
    }
    return text;
}

fn stripInlineComment(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '"') {
            const close = mem.findScalarPos(u8, line, i + 1, '"') orelse return line;
            i = close;
            continue;
        }
        if (line[i] == '`') {
            const close = mem.findScalarPos(u8, line, i + 1, '`') orelse return line;
            i = close;
            continue;
        }
        if (line[i] == '%' and i + 1 < line.len and line[i + 1] == '%') {
            return mem.trimEnd(u8, line[0..i], " \t");
        }
    }
    return line;
}

fn firstWhitespace(text: []const u8) ?usize {
    for (text, 0..) |ch, i| {
        if (std.ascii.isWhitespace(ch)) return i;
    }
    return null;
}

fn afterColonValue(trimmed: []const u8, keyword: []const u8) ?[]const u8 {
    var rest = mem.trimStart(u8, trimmed[keyword.len..], " \t");
    if (rest.len > 0 and rest[0] == ':') rest = mem.trimStart(u8, rest[1..], " \t");
    if (rest.len == 0) return null;
    return rest;
}

fn parseDirectionWord(word: []const u8) ?Direction {
    if (std.ascii.eqlIgnoreCase(word, "TB")) return .TB;
    if (std.ascii.eqlIgnoreCase(word, "BT")) return .BT;
    if (std.ascii.eqlIgnoreCase(word, "LR")) return .LR;
    if (std.ascii.eqlIgnoreCase(word, "RL")) return .RL;
    return null;
}

/// Parse preprocessed ER diagram text into a model owned by `arena`.
pub fn parse(arena: Allocator, text: []const u8) !Model {
    var parser: Parser = .{ .arena = arena };
    try parser.run(text);
    return parser.finish();
}

// ---------------------------------------------------------------------------
// Geometry helpers
// ---------------------------------------------------------------------------

const Bounds = struct {
    min_x: f32 = math.inf(f32),
    min_y: f32 = math.inf(f32),
    max_x: f32 = -math.inf(f32),
    max_y: f32 = -math.inf(f32),
    empty: bool = true,

    fn includePoint(self: *Bounds, p: Point) void {
        self.min_x = @min(self.min_x, p.x);
        self.min_y = @min(self.min_y, p.y);
        self.max_x = @max(self.max_x, p.x);
        self.max_y = @max(self.max_y, p.y);
        self.empty = false;
    }

    fn includeRect(self: *Bounds, r: Rect, pad: f32) void {
        self.includePoint(.{ .x = r.x - pad, .y = r.y - pad });
        self.includePoint(.{ .x = r.x + r.w + pad, .y = r.y + r.h + pad });
    }

    fn includeText(self: *Bounds, measurer: text_mod.TextMeasurer, t: scene.Text) void {
        const style: text_mod.Style = .{ .bold = t.weight == .bold };
        const width = measurer.width(t.text, t.size, style);
        const height = t.size * 1.2;
        var left = t.pos.x;
        var right = t.pos.x;
        switch (t.anchor) {
            .start => right = t.pos.x + width,
            .middle => {
                left = t.pos.x - width * 0.5;
                right = t.pos.x + width * 0.5;
            },
            .end => left = t.pos.x - width,
        }
        var top = t.pos.y - height * 0.5;
        var bottom = t.pos.y + height * 0.5;
        switch (t.baseline) {
            .top => {
                top = t.pos.y;
                bottom = t.pos.y + height;
            },
            .bottom => {
                top = t.pos.y - height;
                bottom = t.pos.y;
            },
            else => {},
        }
        self.includePoint(.{ .x = left, .y = top });
        self.includePoint(.{ .x = right, .y = bottom });
    }
};

const Canvas = struct {
    arena: Allocator,
    measurer: text_mod.TextMeasurer,
    items: std.ArrayList(scene.Item) = .empty,
    bounds: Bounds = .{},

    fn includeItem(self: *Canvas, item: scene.Item) void {
        switch (item) {
            .rect => |r| {
                const pad: f32 = if (r.paint.stroke != null) r.paint.stroke_width * 0.5 else 0;
                self.bounds.includeRect(r.rect, pad);
            },
            .ellipse => |e| {
                const pad: f32 = if (e.paint.stroke != null) e.paint.stroke_width * 0.5 else 0;
                self.bounds.includeRect(e.rect, pad);
            },
            .path => |p| {
                for (p.ops) |op| switch (op) {
                    .move_to => |pt| self.bounds.includePoint(pt),
                    .line_to => |pt| self.bounds.includePoint(pt),
                    .quad_to => |q| {
                        self.bounds.includePoint(q.ctrl);
                        self.bounds.includePoint(q.to);
                    },
                    .cubic_to => |c| {
                        self.bounds.includePoint(c.c1);
                        self.bounds.includePoint(c.c2);
                        self.bounds.includePoint(c.to);
                    },
                    .arc_to => |a| self.bounds.includePoint(a.to),
                    .close => {},
                };
            },
            .text => |t| self.bounds.includeText(self.measurer, t),
        }
    }

    fn addItem(self: *Canvas, item: scene.Item) !void {
        self.includeItem(item);
        try self.items.append(self.arena, item);
    }

    fn addRect(self: *Canvas, rect: Rect, radius: f32, paint: scene.Paint) !void {
        try self.addItem(.{ .rect = .{ .rect = rect, .radius = radius, .paint = paint } });
    }

    fn addEllipse(self: *Canvas, rect: Rect, paint: scene.Paint) !void {
        try self.addItem(.{ .ellipse = .{ .rect = rect, .paint = paint } });
    }

    fn addText(self: *Canvas, value: scene.Text) !void {
        try self.addItem(.{ .text = value });
    }

    fn addPath(self: *Canvas, ops: []const scene.PathOp, paint: scene.Paint) !void {
        try self.addItem(.{ .path = .{ .ops = ops, .paint = paint } });
    }

    fn addLine(self: *Canvas, a: Point, b: Point, paint: scene.Paint) !void {
        const ops = try self.arena.alloc(scene.PathOp, 2);
        ops[0] = .{ .move_to = a };
        ops[1] = .{ .line_to = b };
        try self.addPath(ops, paint);
    }

    fn normalize(self: *Canvas) !Layout {
        if (self.items.items.len == 0 or self.bounds.empty) {
            return .{ .items = &.{}, .w = 0, .h = 0 };
        }
        const dx = -self.bounds.min_x;
        const dy = -self.bounds.min_y;
        const out = try self.arena.alloc(scene.Item, self.items.items.len);
        for (self.items.items, 0..) |item, i| out[i] = try translateItem(self.arena, item, dx, dy);
        return .{
            .items = out,
            .w = self.bounds.max_x - self.bounds.min_x,
            .h = self.bounds.max_y - self.bounds.min_y,
        };
    }
};

const Layout = struct {
    items: []const scene.Item,
    w: f32,
    h: f32,
};

fn shiftPoint(p: Point, dx: f32, dy: f32) Point {
    return .{ .x = p.x + dx, .y = p.y + dy };
}

fn translateOp(op: scene.PathOp, dx: f32, dy: f32) scene.PathOp {
    return switch (op) {
        .move_to => |p| .{ .move_to = shiftPoint(p, dx, dy) },
        .line_to => |p| .{ .line_to = shiftPoint(p, dx, dy) },
        .quad_to => |q| .{ .quad_to = .{
            .ctrl = shiftPoint(q.ctrl, dx, dy),
            .to = shiftPoint(q.to, dx, dy),
        } },
        .cubic_to => |c| .{ .cubic_to = .{
            .c1 = shiftPoint(c.c1, dx, dy),
            .c2 = shiftPoint(c.c2, dx, dy),
            .to = shiftPoint(c.to, dx, dy),
        } },
        .arc_to => |a| blk: {
            var copy = a;
            copy.to = shiftPoint(a.to, dx, dy);
            break :blk .{ .arc_to = copy };
        },
        .close => .close,
    };
}

fn translateItem(arena: Allocator, item: scene.Item, dx: f32, dy: f32) !scene.Item {
    return switch (item) {
        .rect => |r| blk: {
            var copy = r;
            copy.rect.x += dx;
            copy.rect.y += dy;
            break :blk .{ .rect = copy };
        },
        .ellipse => |e| blk: {
            var copy = e;
            copy.rect.x += dx;
            copy.rect.y += dy;
            break :blk .{ .ellipse = copy };
        },
        .text => |t| blk: {
            var copy = t;
            copy.pos.x += dx;
            copy.pos.y += dy;
            break :blk .{ .text = copy };
        },
        .path => |p| blk: {
            const ops = try arena.alloc(scene.PathOp, p.ops.len);
            for (p.ops, 0..) |op, i| ops[i] = translateOp(op, dx, dy);
            break :blk .{ .path = .{ .ops = ops, .paint = p.paint } };
        },
    };
}

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------

const header_size: f32 = 16;
const header_h: f32 = 32;
const attr_size: f32 = 13;
const attr_row: f32 = 20;
const pad_x: f32 = 12;
const attr_pad_y: f32 = 4;
const col_gap: f32 = 12;
const cluster_pad_x: f32 = 16;
const cluster_pad_top: f32 = 6;
const cluster_pad_bottom: f32 = 14;
const cluster_title_h: f32 = 24;
const min_box_width: f32 = 90;
const dotted_dash = [_]f32{ 4, 4 };
/// Reserve width for wider fallback faces than the built-in Arial tables.
const text_slack: f32 = 1.12;
const label_size: f32 = 14;
const label_pad_x: f32 = 6;
const label_pad_y: f32 = 3;
const label_line_ratio: f32 = 1.45;
/// Clearance between label pills and blocking geometry.
const label_gap: f32 = 2;

const BoxMetrics = struct {
    w: f32,
    h: f32,
    type_w: f32,
    name_w: f32,
    keys_w: f32,
    comment_w: f32,
};

fn measureEntity(measurer: text_mod.TextMeasurer, e: Entity) BoxMetrics {
    var type_w: f32 = 0;
    var name_w: f32 = 0;
    var keys_w: f32 = 0;
    var comment_w: f32 = 0;
    for (e.attributes) |attr| {
        type_w = @max(type_w, measurer.width(attr.type, attr_size, .{}) * text_slack);
        name_w = @max(name_w, measurer.width(attr.name, attr_size, .{}) * text_slack);
        if (attr.keys_text.len > 0) {
            keys_w = @max(keys_w, measurer.width(attr.keys_text, attr_size, .{}) * text_slack);
        }
        if (attr.comment) |comment| {
            comment_w = @max(comment_w, measurer.width(comment, attr_size, .{}) * text_slack);
        }
    }
    const header_w = measurer.width(e.label, header_size, .{ .bold = true }) *
        text_slack + 2 * pad_x;
    var row_w = 2 * pad_x + type_w + col_gap + name_w;
    if (keys_w > 0) row_w += col_gap + keys_w;
    if (comment_w > 0) row_w += col_gap + comment_w;
    const w = @max(@max(header_w, row_w), min_box_width);
    var h = header_h;
    if (e.attributes.len > 0) {
        h += 2 * attr_pad_y + @as(f32, @floatFromInt(e.attributes.len)) * attr_row;
    }
    return .{
        .w = w,
        .h = h,
        .type_w = type_w,
        .name_w = name_w,
        .keys_w = keys_w,
        .comment_w = comment_w,
    };
}

fn paintFor(th: Theme, style: Style) scene.Paint {
    return .{
        .fill = if (style.fill_none) null else (style.fill orelse th.primary_color),
        .stroke = if (style.stroke_none) null else (style.stroke orelse th.primary_border),
        .stroke_width = style.stroke_width orelse th.stroke_width,
        .dash = style.dash orelse &.{},
    };
}

fn drawEntityBox(
    canvas: *Canvas,
    th: Theme,
    e: Entity,
    style: Style,
    place: graph.NodePlacement,
) !void {
    const rect: Rect = .{ .x = place.x, .y = place.y, .w = place.w, .h = place.h };
    try canvas.addRect(rect, 0, paintFor(th, style));
    const metrics = measureEntity(canvas.measurer, e);
    const color = style.text_color orelse th.primary_text;
    try canvas.addText(.{
        .pos = .{ .x = rect.x + rect.w * 0.5, .y = rect.y + header_h * 0.5 },
        .text = e.label,
        .size = header_size,
        .anchor = .middle,
        .baseline = .middle,
        .weight = .bold,
        .color = color,
    });
    if (e.attributes.len == 0) return;
    const divider_color = if (style.stroke_none)
        th.primary_border
    else
        (style.stroke orelse th.primary_border);
    try canvas.addLine(
        .{ .x = rect.x, .y = rect.y + header_h },
        .{ .x = rect.x + rect.w, .y = rect.y + header_h },
        .{ .stroke = divider_color, .stroke_width = th.stroke_width },
    );
    const x0 = rect.x + pad_x;
    const x_name = x0 + metrics.type_w + col_gap;
    const x_keys = x_name + metrics.name_w + col_gap;
    const x_comment = x_keys + (if (metrics.keys_w > 0) metrics.keys_w + col_gap else 0);
    for (e.attributes, 0..) |attr, i| {
        const index: f32 = @floatFromInt(i);
        const y = rect.y + header_h + attr_pad_y + (index + 0.5) * attr_row;
        try canvas.addText(.{
            .pos = .{ .x = x0, .y = y },
            .text = attr.type,
            .size = attr_size,
            .anchor = .start,
            .baseline = .middle,
            .color = color,
        });
        try canvas.addText(.{
            .pos = .{ .x = x_name, .y = y },
            .text = attr.name,
            .size = attr_size,
            .anchor = .start,
            .baseline = .middle,
            .color = color,
        });
        if (attr.keys_text.len > 0) {
            try canvas.addText(.{
                .pos = .{ .x = x_keys, .y = y },
                .text = attr.keys_text,
                .size = attr_size,
                .anchor = .start,
                .baseline = .middle,
                .weight = .bold,
                .color = color,
            });
        }
        if (attr.comment) |comment| {
            try canvas.addText(.{
                .pos = .{ .x = x_comment, .y = y },
                .text = comment,
                .size = attr_size,
                .anchor = .start,
                .baseline = .middle,
                .color = th.text_color,
            });
        }
    }
}

fn rectUnion(a: ?Rect, b: Rect) Rect {
    const base = a orelse return b;
    const min_x = @min(base.x, b.x);
    const min_y = @min(base.y, b.y);
    const max_x = @max(base.x + base.w, b.x + b.w);
    const max_y = @max(base.y + base.h, b.y + b.h);
    return .{ .x = min_x, .y = min_y, .w = max_x - min_x, .h = max_y - min_y };
}

fn fillClusterRects(
    rects: []?Rect,
    m: *const Model,
    placements: []const graph.NodePlacement,
    measurer: text_mod.TextMeasurer,
) void {
    @memset(rects, null);
    var index: usize = m.subgraphs.len;
    while (index > 0) {
        index -= 1;
        var group_box: ?Rect = null;
        const sg = m.subgraphs[index];
        for (sg.members) |entity_idx| {
            if (entity_idx >= placements.len) continue;
            const p = placements[entity_idx];
            group_box = rectUnion(group_box, .{ .x = p.x, .y = p.y, .w = p.w, .h = p.h });
        }
        for (m.subgraphs, 0..) |other, oi| {
            if (other.parent == @as(?u32, @intCast(index))) {
                if (rects[oi]) |child| group_box = rectUnion(group_box, child);
            }
        }
        if (group_box) |u| {
            const title_w = measurer.width(
                m.subgraphs[index].title,
                label_size,
                .{ .bold = true },
            ) * text_slack;
            const w = @max(u.w + 2 * cluster_pad_x, title_w + 20);
            rects[index] = .{
                .x = u.x - cluster_pad_x,
                .y = u.y - cluster_title_h - cluster_pad_top,
                .w = w,
                .h = u.h + cluster_title_h + cluster_pad_top + cluster_pad_bottom,
            };
        }
    }
}

fn computeClusterRects(
    arena: Allocator,
    m: *const Model,
    placements: []const graph.NodePlacement,
    measurer: text_mod.TextMeasurer,
) ![]?Rect {
    const rects = try arena.alloc(?Rect, m.subgraphs.len);
    fillClusterRects(rects, m, placements, measurer);
    return rects;
}

fn drawClusterBoxes(
    canvas: *Canvas,
    th: Theme,
    m: *const Model,
    rects: []const ?Rect,
) !void {
    for (m.subgraphs, 0..) |_, i| {
        const r = rects[i] orelse continue;
        try canvas.addRect(r, th.radius, .{
            .fill = th.secondary_color,
            .stroke = th.secondary_border,
            .stroke_width = th.stroke_width,
        });
    }
}

fn drawClusterTitles(
    canvas: *Canvas,
    th: Theme,
    m: *const Model,
    rects: []const ?Rect,
) !void {
    for (m.subgraphs, 0..) |sg, i| {
        const r = rects[i] orelse continue;
        try canvas.addText(.{
            .pos = .{ .x = r.x + 10, .y = r.y + cluster_title_h * 0.5 + 2 },
            .text = sg.title,
            .size = label_size,
            .anchor = .start,
            .baseline = .middle,
            .weight = .bold,
            .color = th.primary_text,
        });
    }
}

fn clusterTitleRect(measurer: text_mod.TextMeasurer, r: Rect, label: []const u8) Rect {
    const w = measurer.width(label, label_size, .{ .bold = true }) * text_slack;
    const h = label_size * 1.3;
    const x = r.x + 10;
    const cy = r.y + cluster_title_h * 0.5 + 2;
    return .{ .x = x - 2, .y = cy - h * 0.5 - 2, .w = w + 4, .h = h + 4 };
}

fn rectsOverlap(a: Rect, b: Rect) bool {
    if (!(a.w > 0) or !(a.h > 0) or !(b.w > 0) or !(b.h > 0)) return false;
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

fn rectsOverlapGap(a: Rect, b: Rect, gap: f32) bool {
    return a.x - gap < b.x + b.w and b.x - gap < a.x + a.w and
        a.y - gap < b.y + b.h and b.y - gap < a.y + a.h;
}

fn directionUsesCrossX(dir: Direction) bool {
    return dir == .TB or dir == .BT;
}

fn rectCrossMin(r: Rect, cross_x: bool) f32 {
    return if (cross_x) r.x else r.y;
}

fn rectCrossMax(r: Rect, cross_x: bool) f32 {
    return if (cross_x) r.x + r.w else r.y + r.h;
}

fn rectRankMin(r: Rect, cross_x: bool) f32 {
    return if (cross_x) r.y else r.x;
}

fn rectRankMax(r: Rect, cross_x: bool) f32 {
    return if (cross_x) r.y + r.h else r.x + r.w;
}

fn rankRangesOverlap(a: Rect, b: Rect, cross_x: bool) bool {
    return rectRankMin(a, cross_x) < rectRankMax(b, cross_x) and
        rectRankMin(b, cross_x) < rectRankMax(a, cross_x);
}

fn buildOwners(arena: Allocator, m: *const Model) ![]?u32 {
    const owners = try arena.alloc(?u32, m.entities.len);
    @memset(owners, null);
    for (m.subgraphs, 0..) |sg, si| {
        for (sg.members) |entity_idx| {
            if (entity_idx < m.entities.len) owners[entity_idx] = @intCast(si);
        }
    }
    return owners;
}

fn entityInSubgraph(
    m: *const Model,
    owners: []const ?u32,
    sg_idx: u32,
    entity_idx: usize,
) bool {
    var current: ?u32 = owners[entity_idx];
    var steps: u32 = 0;
    while (current) |idx| {
        if (idx == sg_idx) return true;
        if (steps > m.subgraphs.len) break;
        current = m.subgraphs[idx].parent;
        steps += 1;
    }
    return false;
}

fn subgraphRelated(m: *const Model, a: u32, b: u32) bool {
    var current: ?u32 = a;
    var steps: u32 = 0;
    while (current) |idx| {
        if (idx == b) return true;
        if (steps > m.subgraphs.len) break;
        current = m.subgraphs[idx].parent;
        steps += 1;
    }
    current = b;
    steps = 0;
    while (current) |idx| {
        if (idx == a) return true;
        if (steps > m.subgraphs.len) break;
        current = m.subgraphs[idx].parent;
        steps += 1;
    }
    return false;
}

fn subgraphBounds(
    m: *const Model,
    owners: []const ?u32,
    placements: []const graph.NodePlacement,
    sg_idx: u32,
) ?Rect {
    var bounds: ?Rect = null;
    for (placements, 0..) |p, ei| {
        if (!entityInSubgraph(m, owners, sg_idx, ei)) continue;
        bounds = rectUnion(bounds, .{ .x = p.x, .y = p.y, .w = p.w, .h = p.h });
    }
    return bounds;
}

fn rectShiftedCross(r: Rect, delta: f32, cross_x: bool) Rect {
    var out = r;
    if (cross_x) {
        out.x += delta;
    } else {
        out.y += delta;
    }
    return out;
}

fn overlapsAnyCluster(candidate: Rect, rects: []const ?Rect) bool {
    for (rects) |maybe| {
        const r = maybe orelse continue;
        if (rectsOverlap(candidate, r)) return true;
    }
    return false;
}

/// Choose the cross-axis delta that moves `node` out of `box` and preferably
/// out of the whole sibling row; a trapped node between adjacent boxes exits
/// the row's far side instead of oscillating between neighbours.
fn escapeClusterDelta(
    node: Rect,
    box: Rect,
    rects: []const ?Rect,
    cross_x: bool,
    gap: f32,
) f32 {
    const left_delta = rectCrossMin(box, cross_x) - gap - rectCrossMax(node, cross_x);
    const right_delta = rectCrossMax(box, cross_x) + gap - rectCrossMin(node, cross_x);
    const left_ok = !overlapsAnyCluster(rectShiftedCross(node, left_delta, cross_x), rects);
    const right_ok = !overlapsAnyCluster(rectShiftedCross(node, right_delta, cross_x), rects);
    if (left_ok and right_ok) {
        return if (@abs(left_delta) <= @abs(right_delta)) left_delta else right_delta;
    }
    if (right_ok) return right_delta;
    if (left_ok) return left_delta;
    var max_cross = rectCrossMax(box, cross_x);
    for (rects) |maybe| {
        const r = maybe orelse continue;
        max_cross = @max(max_cross, rectCrossMax(r, cross_x));
    }
    return max_cross + gap - rectCrossMin(node, cross_x);
}

fn shiftPlacement(p: *graph.NodePlacement, delta: f32, cross_x: bool) void {
    if (cross_x) {
        p.x += delta;
    } else {
        p.y += delta;
    }
}

fn shiftSubgraph(
    placements: []graph.NodePlacement,
    m: *const Model,
    owners: []const ?u32,
    sg_idx: u32,
    delta: f32,
    cross_x: bool,
) void {
    for (placements, 0..) |*p, ei| {
        if (!entityInSubgraph(m, owners, sg_idx, ei)) continue;
        shiftPlacement(p, delta, cross_x);
    }
}

fn clusterGap(th: Theme) f32 {
    return @max(th.node_spacing * 0.5, 12);
}

/// Rank spacing needed so nested subgraph title bands do not overlap the
/// entities of the rank above; the caller reruns the engine with the extra.
fn verticalClusterExtra(
    arena: Allocator,
    m: *const Model,
    owners: []const ?u32,
    placements: []const graph.NodePlacement,
    measurer: text_mod.TextMeasurer,
    cross_x: bool,
) !f32 {
    if (m.subgraphs.len == 0) return 0;
    const rects = try arena.alloc(?Rect, m.subgraphs.len);
    fillClusterRects(rects, m, placements, measurer);
    var extra: f32 = 0;
    for (m.subgraphs, 0..) |_, ni| {
        const box = rects[ni] orelse continue;
        const content = subgraphBounds(m, owners, placements, @intCast(ni)) orelse continue;
        for (placements, 0..) |p, ei| {
            if (entityInSubgraph(m, owners, @intCast(ni), ei)) continue;
            const node: Rect = .{ .x = p.x, .y = p.y, .w = p.w, .h = p.h };
            if (!rectsOverlap(box, node)) continue;
            const node_min = rectRankMin(node, cross_x);
            const node_max = rectRankMax(node, cross_x);
            var overlap: f32 = 0;
            if (node_max <= rectRankMin(content, cross_x) + 0.01) {
                overlap = node_max - rectRankMin(box, cross_x);
            } else if (node_min >= rectRankMax(content, cross_x) - 0.01) {
                overlap = rectRankMax(box, cross_x) - node_min;
            }
            if (overlap > extra) extra = overlap;
        }
    }
    return extra;
}

/// Push unrelated subgraph boxes apart along the cross axis until boxes have
/// a gap. Returns true when a pair was moved.
fn separateClusterBoxes(
    m: *const Model,
    owners: []const ?u32,
    placements: []graph.NodePlacement,
    rects: []const ?Rect,
    cross_x: bool,
    gap: f32,
) bool {
    var ai: usize = 0;
    while (ai < m.subgraphs.len) : (ai += 1) {
        const a = rects[ai] orelse continue;
        var bi = ai + 1;
        while (bi < m.subgraphs.len) : (bi += 1) {
            if (subgraphRelated(m, @intCast(ai), @intCast(bi))) continue;
            const b = rects[bi] orelse continue;
            if (!rankRangesOverlap(a, b, cross_x)) continue;
            const a_min = rectCrossMin(a, cross_x);
            const a_max = rectCrossMax(a, cross_x);
            const b_min = rectCrossMin(b, cross_x);
            const b_max = rectCrossMax(b, cross_x);
            if (!(b_min < a_max + gap and a_min < b_max + gap)) continue;
            const a_center = (a_min + a_max) * 0.5;
            const b_center = (b_min + b_max) * 0.5;
            const delta: f32 = if (b_center >= a_center)
                a_max + gap - b_min
            else
                a_min - gap - b_max;
            if (@abs(delta) < 0.01) continue;
            shiftSubgraph(placements, m, owners, @intCast(bi), delta, cross_x);
            return true;
        }
    }
    return false;
}

fn separateClusterNodes(
    m: *const Model,
    owners: []const ?u32,
    placements: []graph.NodePlacement,
    rects: []const ?Rect,
    cross_x: bool,
    gap: f32,
) bool {
    for (m.subgraphs, 0..) |_, ni| {
        const box = rects[ni] orelse continue;
        for (placements, 0..) |p, ei| {
            if (entityInSubgraph(m, owners, @intCast(ni), ei)) continue;
            const node: Rect = .{ .x = p.x, .y = p.y, .w = p.w, .h = p.h };
            if (!rectsOverlap(box, node)) continue;
            const delta = escapeClusterDelta(node, box, rects, cross_x, gap);
            shiftPlacement(&placements[ei], delta, cross_x);
            return true;
        }
    }
    return false;
}

fn separateNodeBoxes(
    placements: []graph.NodePlacement,
    cross_x: bool,
    node_gap: f32,
) bool {
    var ei: usize = 0;
    while (ei < placements.len) : (ei += 1) {
        const pi = placements[ei];
        const a: Rect = .{ .x = pi.x, .y = pi.y, .w = pi.w, .h = pi.h };
        var ej = ei + 1;
        while (ej < placements.len) : (ej += 1) {
            const pj = placements[ej];
            const b: Rect = .{ .x = pj.x, .y = pj.y, .w = pj.w, .h = pj.h };
            if (!rectsOverlap(a, b)) continue;
            const a_center = (rectCrossMin(a, cross_x) + rectCrossMax(a, cross_x)) * 0.5;
            const b_center = (rectCrossMin(b, cross_x) + rectCrossMax(b, cross_x)) * 0.5;
            const delta: f32 = if (b_center >= a_center)
                rectCrossMax(a, cross_x) + node_gap - rectCrossMin(b, cross_x)
            else
                rectCrossMin(a, cross_x) - node_gap - rectCrossMax(b, cross_x);
            shiftPlacement(&placements[ej], delta, cross_x);
            return true;
        }
    }
    return false;
}

/// Separate unrelated subgraph boxes, keep stray entities out of cluster
/// boxes, and push apart any entities that collide after a subtree shift.
fn separateClusters(
    arena: Allocator,
    m: *const Model,
    owners: []const ?u32,
    placements: []graph.NodePlacement,
    measurer: text_mod.TextMeasurer,
    th: Theme,
) !void {
    if (m.subgraphs.len == 0) return;
    const cross_x = directionUsesCrossX(m.direction);
    const gap = clusterGap(th);
    const node_gap: f32 = 8;
    const rects = try arena.alloc(?Rect, m.subgraphs.len);
    const max_rounds: u32 = @intCast(@min(256, 16 + 4 * (m.subgraphs.len + m.entities.len)));
    var round: u32 = 0;
    while (round < max_rounds) : (round += 1) {
        fillClusterRects(rects, m, placements, measurer);
        if (separateClusterBoxes(m, owners, placements, rects, cross_x, gap)) continue;
        if (separateClusterNodes(m, owners, placements, rects, cross_x, gap)) continue;
        if (separateNodeBoxes(placements, cross_x, node_gap)) continue;
        break;
    }
}

fn unitVec(a: Point, b: Point) Point {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const len = @sqrt(dx * dx + dy * dy);
    if (len <= 1e-6) return .{ .x = 1, .y = 0 };
    return .{ .x = dx / len, .y = dy / len };
}

fn perpVec(p: Point) Point {
    return .{ .x = -p.y, .y = p.x };
}

fn addVec(a: Point, b: Point, scale: f32) Point {
    return .{ .x = a.x + b.x * scale, .y = a.y + b.y * scale };
}

fn cardExtent(card: Cardinality) f32 {
    return switch (card) {
        .only_one => 12,
        .zero_or_one => 18,
        .one_or_more => 16,
        .zero_or_more => 22,
    };
}

fn drawCardMarker(
    canvas: *Canvas,
    th: Theme,
    card: Cardinality,
    tip: Point,
    away: Point,
) !void {
    const color = th.line_color;
    const perp = perpVec(away);
    const bar_paint: scene.Paint = .{
        .stroke = color,
        .stroke_width = 1.25,
        .line_cap = .round,
    };
    switch (card) {
        .only_one => {
            for ([_]f32{ 5, 10 }) |dist| {
                const center = addVec(tip, away, dist);
                try canvas.addLine(
                    addVec(center, perp, 6),
                    addVec(center, perp, -6),
                    bar_paint,
                );
            }
            return;
        },
        .zero_or_one => {
            const bar_center = addVec(tip, away, 6);
            try canvas.addLine(
                addVec(bar_center, perp, 6),
                addVec(bar_center, perp, -6),
                bar_paint,
            );
            try drawHollowCircle(canvas, th, addVec(tip, away, 13), 4);
        },
        .one_or_more => {
            try drawCrowFoot(canvas, th, tip, away, 10);
            const bar_center = addVec(tip, away, 14);
            try canvas.addLine(
                addVec(bar_center, perp, 6),
                addVec(bar_center, perp, -6),
                bar_paint,
            );
        },
        .zero_or_more => {
            try drawCrowFoot(canvas, th, tip, away, 10);
            try drawHollowCircle(canvas, th, addVec(tip, away, 17), 4);
        },
    }
}

fn drawHollowCircle(canvas: *Canvas, th: Theme, center: Point, radius: f32) !void {
    try canvas.addEllipse(.{
        .x = center.x - radius,
        .y = center.y - radius,
        .w = radius * 2,
        .h = radius * 2,
    }, .{
        .fill = th.background,
        .stroke = th.line_color,
        .stroke_width = 1.25,
    });
}

fn drawCrowFoot(
    canvas: *Canvas,
    th: Theme,
    tip: Point,
    away: Point,
    length: f32,
) !void {
    const perp = perpVec(away);
    const apex = addVec(tip, away, length);
    const near = addVec(tip, away, 1);
    const offsets = [_]f32{ -6, 0, 6 };
    const ops = try canvas.arena.alloc(scene.PathOp, 6);
    for (offsets, 0..) |offset, i| {
        ops[i * 2] = .{ .move_to = apex };
        ops[i * 2 + 1] = .{ .line_to = addVec(near, perp, offset) };
    }
    try canvas.addPath(ops, .{
        .stroke = th.line_color,
        .stroke_width = 1.25,
        .line_cap = .round,
        .line_join = .round,
    });
}

fn segmentLen(a: anytype, b: anytype) f32 {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    return @sqrt(dx * dx + dy * dy);
}

const PolySample = struct {
    point: Point,
    dir: Point,
};

fn polylineSample(points: []const Point, fraction: f32) PolySample {
    if (points.len == 0) return .{ .point = .{ .x = 0, .y = 0 }, .dir = .{ .x = 1, .y = 0 } };
    if (points.len == 1) return .{ .point = points[0], .dir = .{ .x = 1, .y = 0 } };
    const t = math.clamp(fraction, 0.0, 1.0);
    var total: f32 = 0;
    for (0..points.len - 1) |i| total += segmentLen(points[i], points[i + 1]);
    if (total <= 1e-6) return .{ .point = points[0], .dir = .{ .x = 1, .y = 0 } };
    var remaining = total * t;
    for (0..points.len - 1) |i| {
        const seg = segmentLen(points[i], points[i + 1]);
        if (seg <= 1e-6) continue;
        if (remaining <= seg or i + 1 == points.len - 1) {
            const ratio = math.clamp(remaining / seg, 0.0, 1.0);
            return .{
                .point = .{
                    .x = points[i].x + (points[i + 1].x - points[i].x) * ratio,
                    .y = points[i].y + (points[i + 1].y - points[i].y) * ratio,
                },
                .dir = unitVec(points[i], points[i + 1]),
            };
        }
        remaining -= seg;
    }
    const last = points.len - 1;
    return .{ .point = points[last], .dir = unitVec(points[last - 1], points[last]) };
}

fn rectAt(center: Point, w: f32, h: f32) Rect {
    return .{ .x = center.x - w * 0.5, .y = center.y - h * 0.5, .w = w, .h = h };
}

fn labelBlocked(rect: Rect, blockers: []const Rect) bool {
    for (blockers) |blocker| {
        if (rectsOverlapGap(rect, blocker, label_gap)) return true;
    }
    return false;
}

fn chooseLabelRect(
    points: []const Point,
    w: f32,
    h: f32,
    blockers: []const Rect,
) Rect {
    const fractions = [_]f32{ 0.5, 0.42, 0.58, 0.34, 0.66, 0.26, 0.74, 0.18, 0.82, 0.1, 0.9 };
    for (fractions) |fraction| {
        const sample = polylineSample(points, fraction);
        const rect = rectAt(sample.point, w, h);
        if (!labelBlocked(rect, blockers)) return rect;
    }
    const offsets = [_]f32{
        -(h * 0.5 + 10), h * 0.5 + 10,
        -(w * 0.5 + 10), w * 0.5 + 10,
        -(h * 0.5 + 24), h * 0.5 + 24,
        -(w * 0.5 + 24), w * 0.5 + 24,
        -(w * 0.5 + 28), w * 0.5 + 28,
        -(h * 0.5 + 38), h * 0.5 + 38,
    };
    for (fractions) |fraction| {
        const sample = polylineSample(points, fraction);
        const normal: Point = .{ .x = -sample.dir.y, .y = sample.dir.x };
        for (offsets) |offset| {
            const center = addVec(sample.point, normal, offset);
            const rect = rectAt(center, w, h);
            if (!labelBlocked(rect, blockers)) return rect;
        }
    }
    const fallback = polylineSample(points, 0.5);
    return rectAt(fallback.point, w, h);
}

fn markerRect(raw_tip: Point, trimmed_tip: Point) Rect {
    var min_x = @min(raw_tip.x, trimmed_tip.x);
    var max_x = @max(raw_tip.x, trimmed_tip.x);
    var min_y = @min(raw_tip.y, trimmed_tip.y);
    var max_y = @max(raw_tip.y, trimmed_tip.y);
    if (@abs(raw_tip.x - trimmed_tip.x) <= @abs(raw_tip.y - trimmed_tip.y)) {
        min_x -= 8;
        max_x += 8;
        min_y -= 3;
        max_y += 3;
    } else {
        min_x -= 3;
        max_x += 3;
        min_y -= 8;
        max_y += 8;
    }
    return .{ .x = min_x, .y = min_y, .w = max_x - min_x, .h = max_y - min_y };
}

fn appendMarkerBlockers(
    blockers: *std.ArrayList(Rect),
    arena: Allocator,
    raw: []const Point,
    trimmed: []const Point,
    trim_start: f32,
    trim_end: f32,
) !void {
    if (raw.len < 2 or trimmed.len < 2) return;
    if (trim_start > 0) {
        try blockers.append(arena, markerRect(raw[0], trimmed[0]));
    }
    if (trim_end > 0) {
        try blockers.append(arena, markerRect(raw[raw.len - 1], trimmed[trimmed.len - 1]));
    }
}

fn routePoints(
    arena: Allocator,
    rel: Relationship,
    source_points: []const graph.Point,
    placements: []const graph.NodePlacement,
) ![]const Point {
    if (source_points.len != 1) {
        const out = try arena.alloc(Point, source_points.len);
        for (source_points, 0..) |p, i| out[i] = .{ .x = p.x, .y = p.y };
        return out;
    }
    const p = placements[rel.from];
    const pts = try arena.alloc(Point, 5);
    const cy = p.y + p.h * 0.3;
    pts[0] = .{ .x = p.x + p.w, .y = cy };
    pts[1] = .{ .x = p.x + p.w + 22, .y = cy };
    pts[2] = .{ .x = p.x + p.w + 22, .y = p.y - 22 };
    pts[3] = .{ .x = p.x + p.w * 0.55, .y = p.y - 22 };
    pts[4] = .{ .x = p.x + p.w * 0.55, .y = p.y };
    return pts;
}

fn trimPoints(
    arena: Allocator,
    raw: []const Point,
    trim_start: f32,
    trim_end: f32,
) ![]const Point {
    if (raw.len < 2) return raw;
    const out = try arena.dupe(Point, raw);
    const first_len = @sqrt(
        (raw[1].x - raw[0].x) * (raw[1].x - raw[0].x) +
            (raw[1].y - raw[0].y) * (raw[1].y - raw[0].y),
    );
    if (trim_start > 0 and first_len > 1e-6) {
        const amount = @min(trim_start, first_len * 0.45);
        out[0] = addVec(raw[0], unitVec(raw[0], raw[1]), amount);
    }
    const last_i = raw.len - 1;
    const last_len = @sqrt(
        (raw[last_i].x - raw[last_i - 1].x) * (raw[last_i].x - raw[last_i - 1].x) +
            (raw[last_i].y - raw[last_i - 1].y) * (raw[last_i].y - raw[last_i - 1].y),
    );
    if (trim_end > 0 and last_len > 1e-6) {
        const amount = @min(trim_end, last_len * 0.45);
        out[last_i] = addVec(
            raw[last_i],
            unitVec(raw[last_i], raw[last_i - 1]),
            amount,
        );
    }
    return out;
}

fn drawRelationship(
    canvas: *Canvas,
    th: Theme,
    rel: Relationship,
    source_points: []const graph.Point,
    placements: []const graph.NodePlacement,
    blockers: *std.ArrayList(Rect),
) !void {
    const raw = try routePoints(canvas.arena, rel, source_points, placements);
    if (raw.len == 0) return;
    const trim1 = cardExtent(rel.left);
    const trim2 = cardExtent(rel.right);
    const trimmed = try trimPoints(canvas.arena, raw, trim1, trim2);
    const ops = try canvas.arena.alloc(scene.PathOp, trimmed.len);
    ops[0] = .{ .move_to = trimmed[0] };
    for (trimmed[1..], 1..) |pt, i| ops[i] = .{ .line_to = pt };
    const dashed = rel.identification == .non_identifying;
    try canvas.addPath(ops, .{
        .stroke = th.line_color,
        .stroke_width = th.stroke_width,
        .dash = if (dashed) &dotted_dash else &.{},
        .line_join = .round,
    });
    if (raw.len >= 2) {
        try drawCardMarker(canvas, th, rel.left, raw[0], unitVec(raw[0], raw[1]));
        const last = raw.len - 1;
        try drawCardMarker(
            canvas,
            th,
            rel.right,
            raw[last],
            unitVec(raw[last], raw[last - 1]),
        );
    }
    if (rel.label.len > 0) {
        try appendMarkerBlockers(blockers, canvas.arena, raw, trimmed, trim1, trim2);
        try drawLabelWithBackground(canvas, th, rel.label, trimmed, blockers);
    }
}

fn drawLabelWithBackground(
    canvas: *Canvas,
    th: Theme,
    label: []const u8,
    points: []const Point,
    blockers: *std.ArrayList(Rect),
) !void {
    const width = canvas.measurer.width(label, label_size, .{}) * text_slack;
    const line_h = label_size * label_line_ratio;
    const w = width + 2 * label_pad_x;
    const h = line_h + 2 * label_pad_y;
    const bg = chooseLabelRect(points, w, h, blockers.items);
    try canvas.addRect(bg, 2, .{ .fill = th.primary_color });
    try canvas.addText(.{
        .pos = .{ .x = bg.x + bg.w * 0.5, .y = bg.y + bg.h * 0.5 },
        .text = label,
        .size = label_size,
        .anchor = .middle,
        .baseline = .middle,
        .color = th.text_color,
    });
    try blockers.append(canvas.arena, bg);
}

fn crossCenter(p: graph.NodePlacement, cross_x: bool) f32 {
    return if (cross_x) p.x + p.w * 0.5 else p.y + p.h * 0.5;
}

fn shiftRoute(
    arena: Allocator,
    points: []const graph.Point,
    shift_from: f32,
    shift_to: f32,
    cross_x: bool,
) ![]const graph.Point {
    if (points.len < 2) return points;
    if (@abs(shift_from) < 1e-4 and @abs(shift_to) < 1e-4) return points;
    var total: f32 = 0;
    for (0..points.len - 1) |i| total += segmentLen(points[i], points[i + 1]);
    const out = try arena.alloc(graph.Point, points.len);
    var cumulative: f32 = 0;
    for (points, 0..) |p, index| {
        if (index > 0) cumulative += segmentLen(points[index - 1], p);
        const t: f32 = if (total > 1e-6)
            cumulative / total
        else
            @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(points.len - 1));
        const delta = shift_from * (1 - t) + shift_to * t;
        out[index] = if (cross_x)
            .{ .x = p.x + delta, .y = p.y }
        else
            .{ .x = p.x, .y = p.y + delta };
    }
    return out;
}

/// Lay out a parsed ER model into a scene owned by `arena`.
fn runLayout(
    arena: Allocator,
    m: *const Model,
    owners: []const ?u32,
    nodes: []const graph.NodeInput,
    edges: []const graph.EdgeInput,
    th: Theme,
    measurer: text_mod.TextMeasurer,
    cross_x: bool,
) !graph.Result {
    var rank_spacing = th.rank_spacing;
    var result: graph.Result = undefined;
    var attempt: u32 = 0;
    while (true) {
        result = try graph.layout(arena, nodes, edges, .{
            .direction = m.direction,
            .node_spacing = th.node_spacing,
            .rank_spacing = rank_spacing,
        });
        if (m.subgraphs.len == 0 or attempt >= 3) break;
        const extra = try verticalClusterExtra(
            arena,
            m,
            owners,
            result.nodes,
            measurer,
            cross_x,
        );
        if (extra <= 0.01) break;
        rank_spacing += extra + clusterGap(th);
        attempt += 1;
    }
    return result;
}

fn buildBlockers(
    arena: Allocator,
    m: *const Model,
    placements: []const graph.NodePlacement,
    cluster_rects: []const ?Rect,
    measurer: text_mod.TextMeasurer,
) !std.ArrayList(Rect) {
    var blockers: std.ArrayList(Rect) = .empty;
    for (placements) |p| {
        try blockers.append(arena, .{ .x = p.x, .y = p.y, .w = p.w, .h = p.h });
    }
    for (m.subgraphs, 0..) |sg, i| {
        const r = cluster_rects[i] orelse continue;
        try blockers.append(arena, clusterTitleRect(measurer, r, sg.title));
    }
    return blockers;
}

fn drawRelations(
    arena: Allocator,
    canvas: *Canvas,
    th: Theme,
    m: *const Model,
    placements: []const graph.NodePlacement,
    routes: []const graph.Route,
    shifts: []const f32,
    cross_x: bool,
    blockers: *std.ArrayList(Rect),
) !void {
    for (m.relationships, 0..) |rel, i| {
        if (i >= routes.len) continue;
        const route_points = try shiftRoute(
            arena,
            routes[i].points,
            shifts[rel.from],
            shifts[rel.to],
            cross_x,
        );
        try drawRelationship(canvas, th, rel, route_points, placements, blockers);
    }
}

pub fn layout(arena: Allocator, m: *const Model, opts: Options) !scene.Scene {
    if (m.relationships.len > opts.limits.max_edges) return error.TooManyEdges;
    const th = opts.theme;
    const measurer = opts.measurer;
    const styles = try arena.alloc(Style, m.entities.len);
    const nodes = try arena.alloc(graph.NodeInput, m.entities.len);
    for (m.entities, 0..) |e, i| {
        styles[i] = try resolveStyle(arena, m, e);
        const box = measureEntity(measurer, e);
        nodes[i] = .{ .size = .{ .w = box.w, .h = box.h } };
    }
    const edges = try arena.alloc(graph.EdgeInput, m.relationships.len);
    for (m.relationships, 0..) |rel, i| {
        edges[i] = .{ .from = rel.from, .to = rel.to, .min_len = 1 };
    }
    const owners = try buildOwners(arena, m);
    const cross_x = directionUsesCrossX(m.direction);
    const result = try runLayout(arena, m, owners, nodes, edges, th, measurer, cross_x);
    const placements = try arena.dupe(graph.NodePlacement, result.nodes);
    try separateClusters(arena, m, owners, placements, measurer, th);
    const cluster_rects = try computeClusterRects(arena, m, placements, measurer);
    const shifts = try arena.alloc(f32, placements.len);
    for (placements, 0..) |p, i| {
        shifts[i] = crossCenter(p, cross_x) - crossCenter(result.nodes[i], cross_x);
    }
    var canvas: Canvas = .{ .arena = arena, .measurer = measurer };
    try drawClusterBoxes(&canvas, th, m, cluster_rects);
    for (m.entities, 0..) |e, i| {
        try drawEntityBox(&canvas, th, e, styles[i], placements[i]);
    }
    var blockers = try buildBlockers(arena, m, placements, cluster_rects, measurer);
    try drawRelations(
        arena,
        &canvas,
        th,
        m,
        placements,
        result.routes,
        shifts,
        cross_x,
        &blockers,
    );
    try drawClusterTitles(&canvas, th, m, cluster_rects);
    return finishScene(arena, &canvas, th, m.title, m.desc);
}

fn finishScene(
    arena: Allocator,
    canvas: *Canvas,
    th: Theme,
    title: ?[]const u8,
    desc: ?[]const u8,
) !scene.Scene {
    const content = try canvas.normalize();
    const pad = @max(th.diagram_padding, 8) + 4;
    const final_items = try arena.alloc(scene.Item, content.items.len);
    for (content.items, 0..) |item, i| {
        final_items[i] = try translateItem(arena, item, pad, pad);
    }
    const view_w = @max(content.w + 2 * pad, 32);
    const view_h = @max(content.h + 2 * pad, 32);
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = view_w, .h = view_h },
        .items = final_items,
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = title,
        .desc = desc,
    };
}

/// Parse preprocessed ER text and lay it out in one call.
pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const m = try parse(arena, text);
    return layout(arena, &m, opts);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testArena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

fn stripDoc(arena: Allocator, src: []const u8) ![]const u8 {
    var start: usize = 0;
    if (mem.startsWith(u8, src, "---\n")) {
        if (mem.find(u8, src[4..], "\n---\n")) |pos| start = 4 + pos + 5;
    }
    var out: std.ArrayList(u8) = .empty;
    var lines = mem.splitScalar(u8, src[start..], '\n');
    while (lines.next()) |line| {
        const trimmed = mem.trimStart(u8, line, " \t");
        if (mem.startsWith(u8, trimmed, "%%")) continue;
        try out.appendSlice(arena, line);
        try out.append(arena, '\n');
    }
    return out.items;
}

fn expectPointInside(vb: Rect, p: Point) !void {
    try testing.expect(p.isFinite());
    try testing.expect(p.x >= vb.x - 0.05);
    try testing.expect(p.x <= vb.x + vb.w + 0.05);
    try testing.expect(p.y >= vb.y - 0.05);
    try testing.expect(p.y <= vb.y + vb.h + 0.05);
}

fn expectFiniteScene(sc: *const scene.Scene) !void {
    try testing.expect(sc.view_box.isFinite());
    try testing.expect(sc.view_box.w > 0);
    try testing.expect(sc.view_box.h > 0);
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                try testing.expect(r.rect.isFinite());
                try expectPointInside(sc.view_box, .{ .x = r.rect.x, .y = r.rect.y });
                try expectPointInside(sc.view_box, .{
                    .x = r.rect.x + r.rect.w,
                    .y = r.rect.y + r.rect.h,
                });
            },
            .ellipse => |e| {
                try testing.expect(e.rect.isFinite());
                try expectPointInside(sc.view_box, .{
                    .x = e.rect.x + e.rect.w,
                    .y = e.rect.y + e.rect.h,
                });
            },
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
    try testing.expect(mem.find(u8, bytes, "Infinity") == null);
}

fn checkScene(arena: Allocator, source: []const u8) ![]const u8 {
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(&sc, &out.writer);
    const bytes = out.written();
    try expectSvgValid(bytes);
    return bytes;
}

fn appendUnescaped(arena: Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') {
            const rest = raw[i..];
            if (mem.startsWith(u8, rest, "&amp;")) {
                try out.append(arena, '&');
                i += 5;
                continue;
            }
            if (mem.startsWith(u8, rest, "&lt;")) {
                try out.append(arena, '<');
                i += 4;
                continue;
            }
            if (mem.startsWith(u8, rest, "&gt;")) {
                try out.append(arena, '>');
                i += 4;
                continue;
            }
            if (mem.startsWith(u8, rest, "&quot;")) {
                try out.append(arena, '"');
                i += 6;
                continue;
            }
            if (mem.startsWith(u8, rest, "&apos;")) {
                try out.append(arena, '\'');
                i += 6;
                continue;
            }
        }
        try out.append(arena, raw[i]);
        i += 1;
    }
}

fn textHaystack(arena: Allocator, svg_bytes: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var cursor: usize = 0;
    while (mem.find(u8, svg_bytes[cursor..], "<text ")) |pos| {
        const start = cursor + pos;
        const tag_end = mem.findScalarPos(u8, svg_bytes, start, '>') orelse break;
        const content_start = tag_end + 1;
        const close = mem.find(u8, svg_bytes[content_start..], "</text>") orelse break;
        try appendUnescaped(arena, &out, svg_bytes[content_start .. content_start + close]);
        try out.append(arena, '\n');
        cursor = content_start + close + 7;
    }
    return out.items;
}

fn expectLabelPresent(hay: []const u8, label: []const u8) !void {
    const trimmed = mem.trim(u8, label, " \t\r");
    if (trimmed.len == 0) return;
    if (mem.find(u8, hay, label) != null) return;
    if (mem.find(u8, hay, trimmed) != null) return;
    return error.TestUnexpectedResult;
}

fn expectModelLabels(m: *const Model, hay: []const u8) !void {
    for (m.entities) |e| {
        try expectLabelPresent(hay, e.label);
        for (e.attributes) |attr| {
            try expectLabelPresent(hay, attr.type);
            try expectLabelPresent(hay, attr.name);
            if (attr.keys_text.len > 0) try expectLabelPresent(hay, attr.keys_text);
            if (attr.comment) |comment| try expectLabelPresent(hay, comment);
        }
    }
    for (m.relationships) |rel| {
        if (rel.label.len > 0) try expectLabelPresent(hay, rel.label);
    }
    for (m.subgraphs) |sg| try expectLabelPresent(hay, sg.title);
}

test "er: symbolic and textual cardinalities parse on both sides" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\erDiagram
        \\CUSTOMER ||--o{ ORDER : places
        \\ORDER ||..|{ LINE-ITEM : contains
        \\A |o--o| B : one
        \\A }o--}| B : two
        \\A ||--|| B : three
        \\A o{..o| B : four
        \\CAR 1 to zero or more NAMED-DRIVER : allows
        \\PERSON many(0) optionally to 0+ NAMED-DRIVER : is
        \\a many to 1 1: label
        \\CUSTOMER 1--one or more DELIVERY-ADDRESS : has
    ;
    const m = try parse(arena, source);
    try testing.expectEqual(@as(usize, 10), m.relationships.len);
    const r0 = m.relationships[0];
    try testing.expectEqual(Cardinality.only_one, r0.left);
    try testing.expectEqual(Cardinality.zero_or_more, r0.right);
    try testing.expectEqual(Identification.identifying, r0.identification);
    try testing.expectEqualStrings("places", r0.label);
    try testing.expectEqual(Identification.non_identifying, m.relationships[1].identification);
    try testing.expectEqual(Cardinality.one_or_more, m.relationships[1].right);
    try testing.expectEqual(Cardinality.zero_or_one, m.relationships[2].left);
    try testing.expectEqual(Cardinality.zero_or_one, m.relationships[2].right);
    try testing.expectEqual(Cardinality.zero_or_more, m.relationships[3].left);
    try testing.expectEqual(Cardinality.one_or_more, m.relationships[3].right);
    try testing.expectEqual(Cardinality.only_one, m.relationships[4].left);
    try testing.expectEqual(Cardinality.only_one, m.relationships[4].right);
    try testing.expectEqual(Cardinality.zero_or_more, m.relationships[5].left);
    try testing.expectEqual(Cardinality.zero_or_one, m.relationships[5].right);
    try testing.expectEqual(Identification.non_identifying, m.relationships[5].identification);
    try testing.expectEqual(Cardinality.only_one, m.relationships[6].left);
    try testing.expectEqual(Cardinality.zero_or_more, m.relationships[6].right);
    try testing.expectEqual(Identification.identifying, m.relationships[6].identification);
    try testing.expectEqual(Cardinality.zero_or_more, m.relationships[7].left);
    try testing.expectEqual(Cardinality.zero_or_more, m.relationships[7].right);
    try testing.expectEqual(Identification.non_identifying, m.relationships[7].identification);
    try testing.expectEqual(Cardinality.only_one, m.relationships[8].right);
    try testing.expectEqual(Cardinality.one_or_more, m.relationships[9].right);
}

test "er: entities, aliases, attributes, keys, comments" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\erDiagram
        \\p[Person] {
        \\  string firstName
        \\  string? middleName
        \\  string `geo.accuracy` PK "the comment"
        \\  public.geometry(point,4326) location
        \\  string registrationNumber PK, FK
        \\}
        \\a["Customer Account"] {
        \\  string email UK
        \\}
        \\p ||--o| a : has
        \\"This ❤ Unicode"
    ;
    const m = try parse(arena, source);
    try testing.expectEqual(@as(usize, 3), m.entities.len);
    const person = m.entities[0];
    try testing.expectEqualStrings("p", person.id);
    try testing.expectEqualStrings("Person", person.label);
    try testing.expectEqual(@as(usize, 5), person.attributes.len);
    try testing.expectEqualStrings("string?", person.attributes[1].type);
    try testing.expectEqualStrings("geo.accuracy", person.attributes[2].name);
    try testing.expectEqualStrings("the comment", person.attributes[2].comment.?);
    try testing.expectEqualStrings("public.geometry(point,4326)", person.attributes[3].type);
    try testing.expectEqualStrings("PK, FK", person.attributes[4].keys_text);
    const account = m.entities[1];
    try testing.expectEqualStrings("Customer Account", account.label);
    try testing.expectEqualStrings("UK", account.attributes[0].keys_text);
    const unicode_entity = m.entities[2];
    try testing.expectEqualStrings("This ❤ Unicode", unicode_entity.label);
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(&sc, &out.writer);
    const hay = try textHaystack(arena, out.written());
    try expectModelLabels(&m, hay);
}

test "er: subgraphs nest and referenced subgraph ids become entities" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\erDiagram
        \\subgraph TOP
        \\  direction TB
        \\  subgraph B1
        \\    I1 ||--|| F1 : links
        \\  end
        \\  subgraph B2
        \\    I2 ||--|| F2 : links
        \\  end
        \\end
        \\A ||--|| TOP : links
        \\TOP ||--|| B : links
        \\B1 ||--|| B2 : links
    ;
    const m = try parse(arena, source);
    try testing.expectEqual(@as(usize, 3), m.subgraphs.len);
    try testing.expectEqual(@as(?u32, 0), m.subgraphs[1].parent);
    try testing.expectEqual(@as(?u32, 0), m.subgraphs[2].parent);
    try testing.expect(m.subgraphs[0].members.len == 0);
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(&sc, &out.writer);
    const hay = try textHaystack(arena, out.written());
    try expectModelLabels(&m, hay);
    try expectLabelPresent(hay, "TOP");
    try expectLabelPresent(hay, "B1");
}

test "er: styles apply from classDef default, inline and style" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\erDiagram
        \\  id1||--||id2 : label
        \\  style id1 fill:#f9f,stroke:#333,stroke-width:4px
        \\  style id2 fill:#bbf,stroke:#f66,stroke-width:2px,color:#fff,stroke-dasharray: 5 5
        \\  HOUSE:::someclass
        \\  classDef default fill:#f96
        \\  classDef someclass fill:#0f0
    ;
    const m = try parse(arena, source);
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var found_pink = false;
    var found_blue_dashed = false;
    var found_green = false;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const fill = r.paint.fill orelse continue;
                if (fill.r == 0xFF and fill.g == 0x99 and fill.b == 0xFF) found_pink = true;
                if (fill.r == 0xBB and fill.g == 0xBB and fill.b == 0xFF) {
                    found_blue_dashed = r.paint.dash.len == 2;
                }
                if (fill.r == 0x00 and fill.g == 0xFF and fill.b == 0x00) found_green = true;
            },
            else => {},
        }
    }
    try testing.expect(found_pink);
    try testing.expect(found_blue_dashed);
    try testing.expect(found_green);
    _ = m;
}

test "er: all 25 docs examples render deterministic with labels" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/er-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    const docs = parsed.array.items;
    try testing.expectEqual(@as(usize, 25), docs.len);
    for (docs) |doc| {
        const source = try stripDoc(arena, doc.string);
        const first = try checkScene(arena, source);
        const second = try checkScene(arena, source);
        try testing.expectEqualStrings(first, second);
        const m = try parse(arena, source);
        const hay = try textHaystack(arena, first);
        try expectModelLabels(&m, hay);
    }
}

test "er: generated 40 entities and 40 relationships render finite" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "erDiagram\n");
    for (0..40) |i| {
        try source.appendSlice(arena, try arena.print(
            "  E{d} {{\n    int id PK\n    string name\n  }}\n",
            .{i},
        ));
    }
    for (0..39) |i| {
        try source.appendSlice(arena, try arena.print(
            "  E{d} ||--o{{ E{d} : rel{d}\n",
            .{ i, i + 1, i },
        ));
    }
    const first = try checkScene(arena, source.items);
    const second = try checkScene(arena, source.items);
    try testing.expectEqualStrings(first, second);
    try testing.expect(mem.find(u8, first, "E39") != null);
    try testing.expect(mem.find(u8, first, "rel38") != null);
}

test "er: malformed input returns clean errors" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectError(error.SyntaxError, renderScene(arena, "not a diagram", .{}));
    try testing.expectError(
        error.SyntaxError,
        renderScene(arena, "erDiagram\nCUSTOMER {\n string name\n", .{}),
    );
    try testing.expectError(
        error.SyntaxError,
        renderScene(arena, "erDiagram\nsubgraph A\n CUSTOMER\n", .{}),
    );
}

fn sceneRects(
    arena: Allocator,
    sc: *const scene.Scene,
    fill: Color,
    stroked: bool,
) ![]Rect {
    var list: std.ArrayList(Rect) = .empty;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const f = r.paint.fill orelse continue;
                if (f.r != fill.r or f.g != fill.g or f.b != fill.b) continue;
                if ((r.paint.stroke != null) != stroked) continue;
                try list.append(arena, r.rect);
            },
            else => {},
        }
    }
    return list.toOwnedSlice(arena);
}

fn textItemIndex(sc: *const scene.Scene, needle: []const u8, size: f32) ?usize {
    for (sc.items, 0..) |item, index| {
        switch (item) {
            .text => |t| {
                if (t.size == size and mem.eql(u8, t.text, needle)) return index;
            },
            else => {},
        }
    }
    return null;
}

const er_subgraphs_14 =
    \\erDiagram
    \\    subgraph title1
    \\        CUSTOMER
    \\        CUSTOMER {
    \\            string name
    \\            string custNumber
    \\            string sector
    \\        }
    \\    end
    \\    subgraph title2
    \\        CAR ||--o{ NAMED-DRIVER : allows
    \\        subgraph title3
    \\            PERSON
    \\            PERSON {
    \\                string firstName
    \\                string lastName
    \\                int age
    \\            }
    \\        end
    \\    end
;

const er_subgraphs_18 =
    \\erDiagram
    \\    subgraph title1
    \\        A1 ||--|| A2 : links
    \\    end
    \\    subgraph title2
    \\        B1 ||--|| B2 : links
    \\    end
    \\    subgraph title3
    \\        C1 ||--|| C2 : links
    \\    end
    \\    title1 ||--|| title2 : links
    \\    title2 ||--|| title3 : links
    \\    title2 ||--|| C2 : links
;

test "er: subgraph boxes enclose members, stay apart, and clear titles" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const th = theme_mod.default;
    const sources = [_][]const u8{ er_subgraphs_14, er_subgraphs_18 };
    for (sources) |source| {
        const m = try parse(arena, source);
        const owners = try buildOwners(arena, &m);
        const sc = try renderScene(arena, source, .{});
        try expectFiniteScene(&sc);
        const clusters = try sceneRects(arena, &sc, th.secondary_color, true);
        const entities = try sceneRects(arena, &sc, th.primary_color, true);
        const pills = try sceneRects(arena, &sc, th.primary_color, false);
        try testing.expectEqual(m.subgraphs.len, clusters.len);
        try testing.expectEqual(m.entities.len, entities.len);
        try testing.expect(pills.len >= 1);
        for (m.subgraphs, 0..) |sg, ni| {
            const box = clusters[ni];
            for (entities, 0..) |node, ei| {
                if (!entityInSubgraph(&m, owners, @intCast(ni), ei)) continue;
                try testing.expect(box.x <= node.x - 10);
                try testing.expect(box.y <= node.y - 20);
                try testing.expect(box.x + box.w >= node.x + node.w + 10);
                try testing.expect(box.y + box.h >= node.y + node.h + 8);
            }
            const title = clusterTitleRect(text_mod.TextMeasurer.default, box, sg.title);
            for (pills) |pill| try testing.expect(!rectsOverlapGap(pill, title, 0));
            const title_index = textItemIndex(&sc, sg.title, label_size) orelse
                return error.TestUnexpectedResult;
            var last_pill: ?usize = null;
            for (sc.items, 0..) |item, index| {
                switch (item) {
                    .rect => |r| {
                        const f = r.paint.fill orelse continue;
                        const is_label = f.r == th.primary_color.r and
                            f.g == th.primary_color.g and
                            f.b == th.primary_color.b and r.paint.stroke == null;
                        if (is_label) last_pill = index;
                    },
                    else => {},
                }
            }
            if (last_pill) |pill_index| try testing.expect(title_index > pill_index);
        }
        for (m.subgraphs, 0..) |_, ai| {
            for (m.subgraphs, 0..) |_, bi| {
                if (ai >= bi) continue;
                if (subgraphRelated(&m, @intCast(ai), @intCast(bi))) continue;
                try testing.expect(!rectsOverlapGap(clusters[ai], clusters[bi], 20));
            }
        }
        for (m.subgraphs, 0..) |_, ni| {
            for (entities, 0..) |node, ei| {
                if (entityInSubgraph(&m, owners, @intCast(ni), ei)) continue;
                try testing.expect(!rectsOverlap(clusters[ni], node));
            }
        }
    }
}

test "er: attributes and label pills reserve fallback-font padding" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const sc = try renderScene(arena, er_subgraphs_14, .{});
    try expectFiniteScene(&sc);
    const entities = try sceneRects(arena, &sc, theme_mod.default.primary_color, true);
    try testing.expectEqual(@as(usize, 4), entities.len);
    const customer = entities[0];
    const name_index = textItemIndex(&sc, "custNumber", attr_size) orelse
        return error.TestUnexpectedResult;
    const name = switch (sc.items[name_index]) {
        .text => |value| value,
        else => return error.TestUnexpectedResult,
    };
    const fallback_w = text_mod.TextMeasurer.default.width(name.text, name.size, .{}) * 1.10;
    try testing.expect(name.pos.x + fallback_w <= customer.x + customer.w - 4);
    const pills = try sceneRects(arena, &sc, theme_mod.default.primary_color, false);
    try testing.expectEqual(@as(usize, 1), pills.len);
    const label_w = text_mod.TextMeasurer.default.width("allows", label_size, .{});
    try testing.expect(pills[0].w >= label_w * 1.10 + 10);
    try testing.expect(pills[0].h >= label_size * label_line_ratio + 5);
}

test "er: empty diagram renders positive viewBox" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const sc = try renderScene(arena, "erDiagram\n", .{});
    try expectFiniteScene(&sc);
}
