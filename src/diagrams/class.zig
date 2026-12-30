//! Class diagram module: parser, model, and scene layout.
//!
//! `parse` turns preprocessed class-diagram text into an arena-owned `Model`;
//! `layout` places classes with the generic layered graph engine and emits an
//! allocator-free `scene.Scene`; `renderScene` is parse plus layout.
//!
//! Syntax follows `mermaid@12.1.0` (`grammar/class/classDiagram.jison`):
//! classes, members, annotations, relation markers and cardinalities, notes,
//! namespaces, `classDef`/`class`/`cssClass`/`style`/inline `:::class`, and
//! `direction`. Frontmatter config is stripped by `preprocess.zig` and ignored
//! here, so namespace clusters are always hierarchical.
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

pub const MarkerKind = enum { none, extension, dependency, composition, aggregation, lollipop };

pub const LineKind = enum { solid, dotted };

pub const MemberKind = enum { attribute, method, separator };

pub const Member = struct {
    text: []const u8,
    kind: MemberKind,
};

pub const Relation = struct {
    from: u32,
    to: u32,
    type1: MarkerKind,
    type2: MarkerKind,
    line: LineKind,
    card1: ?[]const u8,
    card2: ?[]const u8,
    label: ?[]const u8,

    pub fn init(from: u32, to: u32) Relation {
        return .{
            .from = from,
            .to = to,
            .type1 = .none,
            .type2 = .none,
            .line = .solid,
            .card1 = null,
            .card2 = null,
            .label = null,
        };
    }
};

pub const Note = struct {
    target: ?u32 = null,
    text: []const u8,
};

pub const Namespace = struct {
    id: []const u8,
    label: []const u8,
    parent: ?u32,
    explicit: bool,
};

pub const ClassDef = struct {
    name: []const u8,
    raw: []const u8,
};

pub const ClassInfo = struct {
    id: []const u8,
    label: []const u8,
    annotation: ?[]const u8,
    attributes: []const Member,
    methods: []const Member,
    css: []const []const u8,
    styles: []const []const u8,
    namespace: ?u32,

    pub fn init(id: []const u8, label: []const u8) ClassInfo {
        return .{
            .id = id,
            .label = label,
            .annotation = null,
            .attributes = &.{},
            .methods = &.{},
            .css = &.{},
            .styles = &.{},
            .namespace = null,
        };
    }
};

pub const Model = struct {
    classes: []const ClassInfo,
    relations: []const Relation,
    notes: []const Note,
    namespaces: []const Namespace,
    class_defs: []const ClassDef,
    direction: Direction,
    title: ?[]const u8,
    desc: ?[]const u8,

    pub const empty: Model = .{
        .classes = &.{},
        .relations = &.{},
        .notes = &.{},
        .namespaces = &.{},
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
    bold: bool = false,
    italic: bool = false,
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
    } else if (std.ascii.eqlIgnoreCase(prop, "font-weight")) {
        if (std.ascii.eqlIgnoreCase(stripImportant(value), "bold")) out.bold = true;
    } else if (std.ascii.eqlIgnoreCase(prop, "font-style")) {
        if (std.ascii.eqlIgnoreCase(stripImportant(value), "italic")) out.italic = true;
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

fn resolveStyle(arena: Allocator, m: *const Model, c: ClassInfo) !Style {
    var style: Style = .{};
    for (m.class_defs) |def| {
        if (mem.eql(u8, def.name, "default")) try applyStyle(arena, &style, def.raw);
    }
    for (c.css) |css_name| {
        for (m.class_defs) |def| {
            if (mem.eql(u8, def.name, css_name)) try applyStyle(arena, &style, def.raw);
        }
    }
    for (c.styles) |raw| try applyStyle(arena, &style, raw);
    return style;
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

const DraftClass = struct {
    id: []const u8,
    label: []const u8,
    annotation: ?[]const u8 = null,
    attributes: std.ArrayList(Member) = .empty,
    methods: std.ArrayList(Member) = .empty,
    css: std.ArrayList([]const u8) = .empty,
    styles: std.ArrayList([]const u8) = .empty,
    namespace: ?u32 = null,
};

const DraftNamespace = struct {
    id: []const u8,
    label: []const u8,
    parent: ?u32,
    explicit: bool,
};

const Frame = struct {
    class_body: bool,
    class_idx: u32 = 0,
    ns_idx: u32 = 0,
    prev_ns: ?u32 = null,
};

const Endpoint = struct {
    name: []const u8,
    card: ?[]const u8 = null,
    label: ?[]const u8 = null,
    css: ?[]const u8 = null,
};

const Parser = struct {
    arena: Allocator,
    classes: std.ArrayList(DraftClass) = .empty,
    class_index: std.StringHashMapUnmanaged(u32) = .empty,
    relations: std.ArrayList(Relation) = .empty,
    notes: std.ArrayList(Note) = .empty,
    namespaces: std.ArrayList(DraftNamespace) = .empty,
    namespace_index: std.StringHashMapUnmanaged(u32) = .empty,
    class_defs: std.ArrayList(ClassDef) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    current_ns: ?u32 = null,
    direction: Direction = .TB,
    title: ?[]const u8 = null,
    desc: ?[]const u8 = null,
    seen_header: bool = false,

    fn run(self: *Parser, text: []const u8) !void {
        var lines: LineIter = .{ .rest = text };
        while (lines.next()) |raw_line| {
            const line = stripInlineComment(raw_line);
            const trimmed = mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0) continue;
            if (mem.startsWith(u8, trimmed, "%%")) continue;
            if (!self.seen_header) {
                if (mem.startsWith(u8, trimmed, "classDiagram")) {
                    self.seen_header = true;
                    continue;
                }
                return error.SyntaxError;
            }
            try self.handleLine(line, trimmed);
        }
        if (!self.seen_header) return error.SyntaxError;
        if (self.frames.items.len > 0) return error.SyntaxError;
    }

    fn handleLine(self: *Parser, _: []const u8, trimmed: []const u8) !void {
        if (self.frames.items.len > 0) {
            const top = &self.frames.items[self.frames.items.len - 1];
            if (top.class_body) {
                if (mem.eql(u8, trimmed, "}")) {
                    _ = self.frames.pop();
                    return;
                }
                try self.addBodyLine(top.class_idx, trimmed);
                return;
            }
            if (mem.eql(u8, trimmed, "}")) {
                self.current_ns = top.prev_ns;
                _ = self.frames.pop();
                return;
            }
        } else if (mem.eql(u8, trimmed, "}")) {
            return;
        }
        try self.statement(trimmed);
    }

    fn statement(self: *Parser, trimmed: []const u8) !void {
        if (wordStarts(trimmed, "namespace")) return self.parseNamespace(trimmed);
        if (wordStarts(trimmed, "classDef")) return self.parseClassDef(trimmed);
        if (wordStarts(trimmed, "cssClass")) return self.parseCssClass(trimmed);
        if (wordStarts(trimmed, "style")) return self.parseStyleStmt(trimmed);
        if (wordStarts(trimmed, "class")) return self.parseClassDecl(trimmed);
        if (wordStarts(trimmed, "direction")) return self.parseDirection(trimmed);
        if (wordStarts(trimmed, "note")) return self.parseNote(trimmed);
        if (wordStarts(trimmed, "click") or wordStarts(trimmed, "callback") or
            wordStarts(trimmed, "link"))
        {
            return;
        }
        if (mem.startsWith(u8, trimmed, "accTitle")) {
            self.title = afterColonValue(trimmed, "accTitle");
            return;
        }
        if (mem.startsWith(u8, trimmed, "accDescr")) {
            self.desc = afterColonValue(trimmed, "accDescr");
            return;
        }
        if (mem.startsWith(u8, trimmed, "<<")) return self.parseAnnotationStmt(trimmed);
        const op = findOperator(trimmed);
        const colon = findStatementColon(trimmed);
        if (colon != null and (op == null or colon.? < op.?.index)) {
            return self.parseMemberStmt(trimmed, colon.?);
        }
        if (op) |match| return self.parseRelation(trimmed, match);
    }

    fn parseDirection(self: *Parser, trimmed: []const u8) void {
        const rest = mem.trim(u8, trimmed["direction".len..], " \t");
        if (parseDirectionWord(rest)) |dir| self.direction = dir;
    }

    fn parseClassDef(self: *Parser, trimmed: []const u8) !void {
        const rest = mem.trim(u8, trimmed["classDef".len..], " \t");
        if (rest.len == 0) return;
        const split = firstWhitespace(rest) orelse rest.len;
        const name = rest[0..split];
        const raw = mem.trim(u8, rest[split..], " \t");
        try self.class_defs.append(self.arena, .{ .name = name, .raw = raw });
    }

    fn parseCssClass(self: *Parser, trimmed: []const u8) !void {
        const rest = mem.trim(u8, trimmed["cssClass".len..], " \t");
        if (rest.len == 0) return;
        var ids_text: []const u8 = undefined;
        var after: []const u8 = undefined;
        if (rest[0] == '"') {
            const close = mem.findScalarPos(u8, rest, 1, '"') orelse return;
            ids_text = rest[1..close];
            after = mem.trim(u8, rest[close + 1 ..], " \t");
        } else {
            const split = firstWhitespace(rest) orelse rest.len;
            ids_text = rest[0..split];
            after = mem.trim(u8, rest[split..], " \t");
        }
        const class_name = firstToken(after) orelse return;
        var it = mem.tokenizeAny(u8, ids_text, ", \t");
        while (it.next()) |id| {
            const idx = try self.getOrCreateClass(id);
            try self.classes.items[idx].css.append(self.arena, class_name);
        }
    }

    fn parseStyleStmt(self: *Parser, trimmed: []const u8) !void {
        const rest = mem.trim(u8, trimmed["style".len..], " \t");
        if (rest.len == 0) return;
        const split = firstWhitespace(rest) orelse rest.len;
        const ids_text = rest[0..split];
        const raw = mem.trim(u8, rest[split..], " \t");
        if (raw.len == 0) return;
        var it = mem.tokenizeAny(u8, ids_text, ", \t");
        while (it.next()) |id| {
            const idx = try self.getOrCreateClass(id);
            try self.classes.items[idx].styles.append(self.arena, raw);
        }
    }

    fn parseNote(self: *Parser, trimmed: []const u8) !void {
        if (wordStarts(trimmed, "note for")) {
            const rest = mem.trim(u8, trimmed["note for".len..], " \t");
            const target_raw = firstToken(rest) orelse return error.SyntaxError;
            const after = mem.trim(u8, rest[target_raw.len..], " \t");
            const text = try parseQuoted(after);
            const target_name = stripBackticks(target_raw);
            const idx = try self.getOrCreateClass(target_name);
            try self.notes.append(self.arena, .{ .target = idx, .text = text });
            return;
        }
        const rest = mem.trim(u8, trimmed["note".len..], " \t");
        if (rest.len == 0 or rest[0] != '"') return;
        const text = try parseQuoted(rest);
        try self.notes.append(self.arena, .{ .target = null, .text = text });
    }

    fn parseAnnotationStmt(self: *Parser, trimmed: []const u8) !void {
        const close = mem.find(u8, trimmed, ">>") orelse return;
        const ann = trimmed[0 .. close + 2];
        const rest = mem.trim(u8, trimmed[close + 2 ..], " \t");
        if (rest.len == 0) return;
        const name = stripBackticks(rest);
        const idx = try self.getOrCreateClass(name);
        self.classes.items[idx].annotation = ann;
    }

    fn parseMemberStmt(self: *Parser, trimmed: []const u8, colon: usize) !void {
        const left = mem.trim(u8, trimmed[0..colon], " \t");
        const right = mem.trim(u8, trimmed[colon + 1 ..], " \t");
        if (left.len == 0) return;
        const name = stripBackticks(left);
        const idx = try self.getOrCreateClass(name);
        if (right.len == 0) return;
        try self.addMember(idx, right);
    }

    fn parseNamespace(self: *Parser, trimmed: []const u8) !void {
        const rest = mem.trim(u8, trimmed["namespace".len..], " \t");
        var name_end = rest.len;
        for (rest, 0..) |ch, i| {
            if (ch == '[' or ch == '{') {
                name_end = i;
                break;
            }
        }
        const raw_name = mem.trim(u8, rest[0..name_end], " \t");
        if (raw_name.len == 0) return error.SyntaxError;
        var custom_label: ?[]const u8 = null;
        var rest_after_name = mem.trimStart(u8, rest[name_end..], " \t");
        if (rest_after_name.len > 0 and rest_after_name[0] == '[') {
            const close = mem.findScalar(u8, rest_after_name, ']') orelse
                return error.SyntaxError;
            const inner = mem.trim(u8, rest_after_name[1..close], " \t");
            if (inner.len >= 2 and inner[0] == '"' and inner[inner.len - 1] == '"') {
                custom_label = inner[1 .. inner.len - 1];
            } else if (inner.len > 0) {
                custom_label = inner;
            }
            rest_after_name = mem.trimStart(u8, rest_after_name[close + 1 ..], " \t");
        }
        if (rest_after_name.len == 0 or rest_after_name[0] != '{') {
            return error.SyntaxError;
        }
        const ns_idx = try self.ensureNamespace(raw_name, custom_label);
        try self.frames.append(self.arena, .{
            .class_body = false,
            .ns_idx = ns_idx,
            .prev_ns = self.current_ns,
        });
        self.current_ns = ns_idx;
    }

    fn parseClassDecl(self: *Parser, trimmed: []const u8) !void {
        const rest = mem.trim(u8, trimmed["class".len..], " \t");
        var pos: usize = 0;
        const name = try readClassName(rest, &pos);
        if (name.len == 0) return error.SyntaxError;
        var label: ?[]const u8 = null;
        var annotation: ?[]const u8 = null;
        var css: ?[]const u8 = null;
        var open_block = false;
        while (true) {
            while (pos < rest.len and (rest[pos] == ' ' or rest[pos] == '\t')) pos += 1;
            if (pos >= rest.len) break;
            if (mem.startsWith(u8, rest[pos..], ":::")) {
                pos += 3;
                const start = pos;
                while (pos < rest.len and !std.ascii.isWhitespace(rest[pos]) and
                    rest[pos] != '{' and rest[pos] != '<')
                {
                    pos += 1;
                }
                css = rest[start..pos];
                continue;
            }
            if (rest[pos] == '[') {
                const close = mem.findScalarPos(u8, rest, pos, ']') orelse
                    return error.SyntaxError;
                const inner = mem.trim(u8, rest[pos + 1 .. close], " \t");
                if (inner.len >= 2 and inner[0] == '"' and inner[inner.len - 1] == '"') {
                    label = inner[1 .. inner.len - 1];
                } else if (inner.len > 0) {
                    label = inner;
                }
                pos = close + 1;
                continue;
            }
            if (mem.startsWith(u8, rest[pos..], "<<")) {
                const close = mem.findPos(u8, rest, pos, ">>") orelse
                    return error.SyntaxError;
                annotation = rest[pos .. close + 2];
                pos = close + 2;
                continue;
            }
            if (rest[pos] == '{') {
                const after = mem.trim(u8, rest[pos + 1 ..], " \t");
                open_block = !mem.startsWith(u8, after, "}");
                break;
            }
            if (rest[pos] == '}') break;
            pos += 1;
        }
        const idx = try self.getOrCreateClass(name);
        if (label) |value| self.classes.items[idx].label = value;
        if (annotation) |value| self.classes.items[idx].annotation = value;
        if (css) |value| try self.classes.items[idx].css.append(self.arena, value);
        if (self.current_ns) |ns| self.classes.items[idx].namespace = ns;
        if (open_block) {
            try self.frames.append(self.arena, .{ .class_body = true, .class_idx = idx });
        }
    }

    fn addBodyLine(self: *Parser, class_idx: u32, line: []const u8) !void {
        if (mem.startsWith(u8, line, "<<")) {
            const close = mem.find(u8, line, ">>") orelse return;
            self.classes.items[class_idx].annotation = line[0 .. close + 2];
            return;
        }
        try self.addMember(class_idx, line);
    }

    fn addMember(self: *Parser, class_idx: u32, raw: []const u8) !void {
        const text = mem.trim(u8, raw, " \t\r");
        if (text.len == 0) return;
        const kind: MemberKind = if (isSeparatorLine(text))
            .separator
        else if (mem.findScalar(u8, text, '(') != null or
            mem.findScalar(u8, text, ')') != null)
            .method
        else
            .attribute;
        const member: Member = .{
            .text = if (kind == .method) try normalizeMethodText(self.arena, text) else text,
            .kind = kind,
        };
        if (kind == .method) {
            try self.classes.items[class_idx].methods.append(self.arena, member);
        } else {
            try self.classes.items[class_idx].attributes.append(self.arena, member);
        }
    }

    fn parseRelation(self: *Parser, line: []const u8, match: OpMatch) !void {
        const left = mem.trim(u8, line[0..match.index], " \t");
        const right = mem.trim(u8, line[match.index + match.len ..], " \t");
        if (left.len == 0 or right.len == 0) return error.SyntaxError;
        const from_ep = parseLeftEndpoint(left);
        const to_ep = parseRightEndpoint(right);
        if (from_ep.name.len == 0 or to_ep.name.len == 0) return error.SyntaxError;
        const from_idx = try self.getOrCreateClass(from_ep.name);
        const to_idx = try self.getOrCreateClass(to_ep.name);
        if (from_ep.css) |css| try self.classes.items[from_idx].css.append(self.arena, css);
        if (to_ep.css) |css| try self.classes.items[to_idx].css.append(self.arena, css);
        try self.relations.append(self.arena, .{
            .from = from_idx,
            .to = to_idx,
            .type1 = match.op.type1,
            .type2 = match.op.type2,
            .line = match.op.line,
            .card1 = from_ep.card,
            .card2 = to_ep.card,
            .label = to_ep.label,
        });
    }

    fn getOrCreateClass(self: *Parser, raw_name: []const u8) !u32 {
        const name = mem.trim(u8, raw_name, " \t");
        if (self.class_index.get(name)) |idx| return idx;
        const idx: u32 = @intCast(self.classes.items.len);
        try self.classes.append(self.arena, .{ .id = name, .label = name });
        try self.class_index.put(self.arena, name, idx);
        return idx;
    }

    fn ensureNamespace(self: *Parser, raw_name: []const u8, custom: ?[]const u8) !u32 {
        const base = if (self.current_ns) |ns| self.namespaces.items[ns].id else "";
        const full = if (base.len > 0)
            try self.arena.print("{s}.{s}", .{ base, raw_name })
        else
            raw_name;
        var parent: ?u32 = null;
        var seg_start: usize = 0;
        var idx: u32 = 0;
        var i: usize = 0;
        while (i <= full.len) : (i += 1) {
            const at_end = i == full.len;
            if (!at_end and full[i] != '.') continue;
            const seg = full[seg_start..i];
            const prefix = full[0..i];
            const is_leaf = at_end;
            if (self.namespace_index.get(prefix)) |existing| {
                idx = existing;
                if (is_leaf and custom != null) self.namespaces.items[idx].label = custom.?;
            } else {
                idx = @intCast(self.namespaces.items.len);
                const label: []const u8 = if (is_leaf) (custom orelse seg) else seg;
                try self.namespaces.append(self.arena, .{
                    .id = prefix,
                    .label = label,
                    .parent = parent,
                    .explicit = is_leaf,
                });
                try self.namespace_index.put(self.arena, prefix, idx);
            }
            if (is_leaf) self.namespaces.items[idx].explicit = true;
            parent = idx;
            seg_start = i + 1;
        }
        return idx;
    }

    fn finish(self: *Parser) !Model {
        const classes = try self.arena.alloc(ClassInfo, self.classes.items.len);
        for (self.classes.items, 0..) |*draft, i| {
            classes[i] = .{
                .id = draft.id,
                .label = draft.label,
                .annotation = draft.annotation,
                .attributes = try draft.attributes.toOwnedSlice(self.arena),
                .methods = try draft.methods.toOwnedSlice(self.arena),
                .css = try draft.css.toOwnedSlice(self.arena),
                .styles = try draft.styles.toOwnedSlice(self.arena),
                .namespace = draft.namespace,
            };
        }
        const namespaces = try self.arena.alloc(Namespace, self.namespaces.items.len);
        for (self.namespaces.items, 0..) |draft, i| {
            namespaces[i] = .{
                .id = draft.id,
                .label = draft.label,
                .parent = draft.parent,
                .explicit = draft.explicit,
            };
        }
        return .{
            .classes = classes,
            .relations = try self.relations.toOwnedSlice(self.arena),
            .notes = try self.notes.toOwnedSlice(self.arena),
            .namespaces = namespaces,
            .class_defs = try self.class_defs.toOwnedSlice(self.arena),
            .direction = self.direction,
            .title = self.title,
            .desc = self.desc,
        };
    }
};

const LineIter = struct {
    rest: []const u8,

    fn next(self: *LineIter) ?[]const u8 {
        if (self.rest.len == 0) return null;
        const end = mem.findScalar(u8, self.rest, '\n') orelse self.rest.len;
        const line = self.rest[0..end];
        self.rest = if (end >= self.rest.len) "" else self.rest[end + 1 ..];
        return line;
    }
};

const OpInfo = struct {
    text: []const u8,
    type1: MarkerKind,
    type2: MarkerKind,
    line: LineKind,
};

const OpMatch = struct {
    index: usize,
    len: usize,
    op: OpInfo,
};

const relation_ops = [_]OpInfo{
    .{ .text = "<|--|>", .type1 = .extension, .type2 = .extension, .line = .solid },
    .{ .text = "<|..|>", .type1 = .extension, .type2 = .extension, .line = .dotted },
    .{ .text = "<|--", .type1 = .extension, .type2 = .none, .line = .solid },
    .{ .text = "<|..", .type1 = .extension, .type2 = .none, .line = .dotted },
    .{ .text = "--|>", .type1 = .none, .type2 = .extension, .line = .solid },
    .{ .text = "..|>", .type1 = .none, .type2 = .extension, .line = .dotted },
    .{ .text = "--()", .type1 = .none, .type2 = .lollipop, .line = .solid },
    .{ .text = "..()", .type1 = .none, .type2 = .lollipop, .line = .dotted },
    .{ .text = "()--", .type1 = .lollipop, .type2 = .none, .line = .solid },
    .{ .text = "()..", .type1 = .lollipop, .type2 = .none, .line = .dotted },
    .{ .text = "-->", .type1 = .none, .type2 = .dependency, .line = .solid },
    .{ .text = "..>", .type1 = .none, .type2 = .dependency, .line = .dotted },
    .{ .text = "--*", .type1 = .none, .type2 = .composition, .line = .solid },
    .{ .text = "..*", .type1 = .none, .type2 = .composition, .line = .dotted },
    .{ .text = "--o", .type1 = .none, .type2 = .aggregation, .line = .solid },
    .{ .text = "..o", .type1 = .none, .type2 = .aggregation, .line = .dotted },
    .{ .text = "<--", .type1 = .dependency, .type2 = .none, .line = .solid },
    .{ .text = "<..", .type1 = .dependency, .type2 = .none, .line = .dotted },
    .{ .text = "*--", .type1 = .composition, .type2 = .none, .line = .solid },
    .{ .text = "*..", .type1 = .composition, .type2 = .none, .line = .dotted },
    .{ .text = "o--", .type1 = .aggregation, .type2 = .none, .line = .solid },
    .{ .text = "o..", .type1 = .aggregation, .type2 = .none, .line = .dotted },
    .{ .text = "--", .type1 = .none, .type2 = .none, .line = .solid },
    .{ .text = "..", .type1 = .none, .type2 = .none, .line = .dotted },
};

fn isWordChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn findOperator(line: []const u8) ?OpMatch {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == '"') {
            const close = mem.findScalarPos(u8, line, i + 1, '"') orelse return null;
            i = close + 1;
            continue;
        }
        if (line[i] == '`') {
            const close = mem.findScalarPos(u8, line, i + 1, '`') orelse return null;
            i = close + 1;
            continue;
        }
        for (relation_ops) |op| {
            if (!mem.startsWith(u8, line[i..], op.text)) continue;
            if (op.text[0] == 'o' and i > 0 and isWordChar(line[i - 1])) continue;
            if (op.text[op.text.len - 1] == 'o') {
                const after = i + op.text.len;
                if (after < line.len and isWordChar(line[after])) continue;
            }
            return .{ .index = i, .len = op.text.len, .op = op };
        }
        i += 1;
    }
    return null;
}

fn findStatementColon(line: []const u8) ?usize {
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == '"') {
            const close = mem.findScalarPos(u8, line, i + 1, '"') orelse return null;
            i = close + 1;
            continue;
        }
        if (line[i] == '`') {
            const close = mem.findScalarPos(u8, line, i + 1, '`') orelse return null;
            i = close + 1;
            continue;
        }
        if (line[i] == ':') {
            if (i + 2 < line.len and line[i + 1] == ':' and line[i + 2] == ':') {
                i += 3;
                continue;
            }
            return i;
        }
        i += 1;
    }
    return null;
}

fn readClassName(rest: []const u8, pos: *usize) ![]const u8 {
    if (pos.* >= rest.len) return error.SyntaxError;
    if (rest[pos.*] == '`') {
        const close = mem.findScalarPos(u8, rest, pos.* + 1, '`') orelse
            return error.SyntaxError;
        const name = rest[pos.* + 1 .. close];
        pos.* = close + 1;
        return name;
    }
    const start = pos.*;
    while (pos.* < rest.len) : (pos.* += 1) {
        const ch = rest[pos.*];
        if (std.ascii.isWhitespace(ch) or ch == '[' or ch == '{' or ch == '}' or
            ch == ':' or ch == '<')
        {
            break;
        }
    }
    return rest[start..pos.*];
}

fn parseLeftEndpoint(text: []const u8) Endpoint {
    var pos: usize = 0;
    while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
    var name: []const u8 = "";
    if (pos < text.len and text[pos] == '`') {
        if (mem.findScalarPos(u8, text, pos + 1, '`')) |close| {
            name = text[pos + 1 .. close];
            pos = close + 1;
        }
    } else {
        const start = pos;
        while (pos < text.len and !std.ascii.isWhitespace(text[pos]) and
            text[pos] != ':' and text[pos] != '"')
        {
            pos += 1;
        }
        name = text[start..pos];
    }
    while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
    var css: ?[]const u8 = null;
    if (mem.startsWith(u8, text[pos..], ":::")) {
        pos += 3;
        const start = pos;
        while (pos < text.len and !std.ascii.isWhitespace(text[pos]) and text[pos] != '"') {
            pos += 1;
        }
        css = text[start..pos];
    }
    while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
    var card: ?[]const u8 = null;
    if (pos < text.len and text[pos] == '"') {
        if (mem.findScalarPos(u8, text, pos + 1, '"')) |close| {
            card = text[pos + 1 .. close];
            pos = close + 1;
        }
    }
    return .{ .name = name, .css = css, .card = card };
}

fn parseRightEndpoint(text: []const u8) Endpoint {
    var pos: usize = 0;
    while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
    var card: ?[]const u8 = null;
    if (pos < text.len and text[pos] == '"') {
        if (mem.findScalarPos(u8, text, pos + 1, '"')) |close| {
            card = text[pos + 1 .. close];
            pos = close + 1;
        }
    }
    while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
    var name: []const u8 = "";
    if (pos < text.len and text[pos] == '`') {
        if (mem.findScalarPos(u8, text, pos + 1, '`')) |close| {
            name = text[pos + 1 .. close];
            pos = close + 1;
        }
    } else {
        const start = pos;
        while (pos < text.len and !std.ascii.isWhitespace(text[pos]) and
            text[pos] != ':' and text[pos] != '"')
        {
            pos += 1;
        }
        name = text[start..pos];
    }
    while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
    var css: ?[]const u8 = null;
    if (mem.startsWith(u8, text[pos..], ":::")) {
        pos += 3;
        const start = pos;
        while (pos < text.len and !std.ascii.isWhitespace(text[pos]) and text[pos] != ':') {
            pos += 1;
        }
        css = text[start..pos];
    }
    while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
    var label: ?[]const u8 = null;
    if (pos < text.len and text[pos] == ':') {
        const value = mem.trim(u8, text[pos + 1 ..], " \t");
        if (value.len > 0) label = value;
    }
    return .{ .name = name, .css = css, .card = card, .label = label };
}

fn wordStarts(line: []const u8, keyword: []const u8) bool {
    if (!mem.startsWith(u8, line, keyword)) return false;
    if (line.len == keyword.len) return true;
    const next = line[keyword.len];
    return std.ascii.isWhitespace(next) or next == ':' or next == '"' or next == '{';
}

fn firstWhitespace(text: []const u8) ?usize {
    for (text, 0..) |ch, i| {
        if (std.ascii.isWhitespace(ch)) return i;
    }
    return null;
}

fn firstToken(text: []const u8) ?[]const u8 {
    const trimmed = mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return null;
    const split = firstWhitespace(trimmed) orelse trimmed.len;
    return trimmed[0..split];
}

fn stripBackticks(text: []const u8) []const u8 {
    const trimmed = mem.trim(u8, text, " \t");
    if (trimmed.len >= 2 and trimmed[0] == '`' and trimmed[trimmed.len - 1] == '`') {
        return trimmed[1 .. trimmed.len - 1];
    }
    return trimmed;
}

fn parseQuoted(text: []const u8) ![]const u8 {
    if (text.len == 0 or text[0] != '"') return error.SyntaxError;
    const close = mem.findScalarPos(u8, text, 1, '"') orelse return error.SyntaxError;
    return text[1..close];
}

fn stripInlineComment(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i + 1 < line.len) : (i += 1) {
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
        if (line[i] == '%' and line[i + 1] == '%') {
            return mem.trimEnd(u8, line[0..i], " \t");
        }
    }
    return line;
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

fn normalizeMethodText(arena: Allocator, text: []const u8) ![]const u8 {
    const close = mem.findScalar(u8, text, ')') orelse return text;
    const rest = mem.trim(u8, text[close + 1 ..], " \t");
    if (rest.len == 0 or rest[0] == ':') return text;
    const head = mem.trimEnd(u8, text[0 .. close + 1], " \t");
    return arena.print("{s} : {s}", .{ head, rest });
}

fn displayAnnotation(arena: Allocator, raw: []const u8) ![]const u8 {
    if (raw.len >= 4 and mem.startsWith(u8, raw, "<<") and mem.endsWith(u8, raw, ">>")) {
        return arena.print("«{s}»", .{raw[2 .. raw.len - 2]});
    }
    return raw;
}

fn isSeparatorLine(text: []const u8) bool {
    if (text.len < 2) return false;
    const pairs = [_][2]u8{ .{ '.', '.' }, .{ '=', '=' }, .{ '_', '_' }, .{ '-', '-' } };
    for (pairs) |pair| {
        if (text[0] == pair[0] and text[1] == pair[1]) return true;
    }
    return false;
}

/// Parse preprocessed class diagram text into a model owned by `arena`.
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

    fn addText(self: *Canvas, corner: scene.Text) !void {
        try self.addItem(.{ .text = corner });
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

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------

const title_size: f32 = 16;
const title_row: f32 = 24;
const ann_size: f32 = 12;
const ann_row: f32 = 18;
const member_size: f32 = 14;
const member_row: f32 = 20;
const pad_x: f32 = 12;
const pad_y: f32 = 8;
const cluster_pad_x: f32 = 18;
const cluster_pad_top: f32 = 6;
const cluster_pad_bottom: f32 = 14;
const cluster_title_h: f32 = 24;
const dotted_dash = [_]f32{ 4, 4 };
const note_dash = [_]f32{ 4, 4 };
const min_box_width: f32 = 80;
/// Text metrics come from Arial tables while the browser picks its own
/// fallback face. Reserve 12% so wider fallback glyphs (DejaVu and friends)
/// stay inside boxes, columns, and label pills.
const text_slack: f32 = 1.12;
const label_size: f32 = 14;
const label_pad_x: f32 = 6;
const label_pad_y: f32 = 3;
const label_line_ratio: f32 = 1.45;
const label_gap: f32 = 2;

const BoxMetrics = struct {
    w: f32,
    h: f32,
    header_h: f32,
};

fn measureWidths(
    arena: Allocator,
    measurer: text_mod.TextMeasurer,
    c: ClassInfo,
) !struct { title: f32, ann: f32, attr: f32, method: f32 } {
    const title_w = measurer.width(c.label, title_size, .{ .bold = true }) * text_slack;
    const ann_w: f32 = if (c.annotation) |ann|
        measurer.width(try displayAnnotation(arena, ann), ann_size, .{}) * text_slack
    else
        0;
    var attr_w: f32 = 0;
    for (c.attributes) |member| {
        attr_w = @max(attr_w, measurer.width(member.text, member_size, .{}) * text_slack);
    }
    var method_w: f32 = 0;
    for (c.methods) |member| {
        method_w = @max(method_w, measurer.width(member.text, member_size, .{}) * text_slack);
    }
    return .{ .title = title_w, .ann = ann_w, .attr = attr_w, .method = method_w };
}

fn measureClass(arena: Allocator, measurer: text_mod.TextMeasurer, c: ClassInfo) !BoxMetrics {
    const widths = try measureWidths(arena, measurer, c);
    const content_w = @max(@max(widths.title, widths.ann), @max(widths.attr, widths.method));
    const w = @max(content_w + 2 * pad_x, min_box_width);
    const header_h = pad_y + title_row + (if (c.annotation != null) ann_row else 0) + pad_y;
    var h = header_h;
    if (c.attributes.len > 0) h += 8 + @as(f32, @floatFromInt(c.attributes.len)) * member_row;
    if (c.methods.len > 0) h += 8 + @as(f32, @floatFromInt(c.methods.len)) * member_row;
    return .{ .w = w, .h = h, .header_h = header_h };
}

fn paintFor(th: Theme, style: Style) scene.Paint {
    return .{
        .fill = if (style.fill_none) null else (style.fill orelse th.primary_color),
        .stroke = if (style.stroke_none) null else (style.stroke orelse th.primary_border),
        .stroke_width = style.stroke_width orelse th.stroke_width,
        .dash = style.dash orelse &.{},
    };
}

fn textColorOf(th: Theme, style: Style) Color {
    return style.text_color orelse th.primary_text;
}

fn drawClassBox(
    canvas: *Canvas,
    th: Theme,
    c: ClassInfo,
    style: Style,
    place: graph.NodePlacement,
) !void {
    const rect: Rect = .{ .x = place.x, .y = place.y, .w = place.w, .h = place.h };
    try canvas.addRect(rect, 0, paintFor(th, style));
    const metrics = try measureClass(canvas.arena, canvas.measurer, c);
    const color = textColorOf(th, style);
    const cx = rect.x + rect.w * 0.5;
    const title_y = rect.y + pad_y + title_row * 0.5;
    try canvas.addText(.{
        .pos = .{ .x = cx, .y = title_y },
        .text = c.label,
        .size = title_size,
        .anchor = .middle,
        .baseline = .middle,
        .weight = .bold,
        .color = color,
    });
    if (c.annotation) |ann| {
        try canvas.addText(.{
            .pos = .{ .x = cx, .y = rect.y + pad_y + title_row + ann_row * 0.5 },
            .text = try displayAnnotation(canvas.arena, ann),
            .size = ann_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = style.text_color orelse th.primary_border,
        });
    }
    const divider_color = if (style.stroke_none)
        th.primary_border
    else
        (style.stroke orelse th.primary_border);
    const divider_paint: scene.Paint = .{
        .stroke = divider_color,
        .stroke_width = th.stroke_width,
    };
    var cursor = rect.y + metrics.header_h;
    if (c.attributes.len > 0) {
        try canvas.addLine(
            .{ .x = rect.x, .y = cursor },
            .{ .x = rect.x + rect.w, .y = cursor },
            divider_paint,
        );
        cursor += 4;
        for (c.attributes) |member| {
            try drawMemberRow(canvas, rect, cursor, member, style, th, color);
            cursor += member_row;
        }
        cursor += 4;
    }
    if (c.methods.len > 0) {
        try canvas.addLine(
            .{ .x = rect.x, .y = cursor },
            .{ .x = rect.x + rect.w, .y = cursor },
            divider_paint,
        );
        cursor += 4;
        for (c.methods) |member| {
            try drawMemberRow(canvas, rect, cursor, member, style, th, color);
            cursor += member_row;
        }
    }
}

fn drawMemberRow(
    canvas: *Canvas,
    rect: Rect,
    row_y: f32,
    member: Member,
    style: Style,
    th: Theme,
    color: Color,
) !void {
    if (member.kind == .separator) {
        try canvas.addText(.{
            .pos = .{ .x = rect.x + rect.w * 0.5, .y = row_y + member_row * 0.5 },
            .text = member.text,
            .size = member_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = style.text_color orelse th.primary_border,
        });
        return;
    }
    try canvas.addText(.{
        .pos = .{ .x = rect.x + pad_x, .y = row_y + member_row * 0.5 },
        .text = member.text,
        .size = member_size,
        .anchor = .start,
        .baseline = .middle,
        .color = color,
    });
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
    var index: usize = m.namespaces.len;
    while (index > 0) {
        index -= 1;
        var group_box: ?Rect = null;
        for (m.classes, 0..) |c, ci| {
            if (c.namespace == @as(?u32, @intCast(index))) {
                const p = placements[ci];
                group_box = rectUnion(group_box, .{ .x = p.x, .y = p.y, .w = p.w, .h = p.h });
            }
        }
        for (m.namespaces, 0..) |ns, ni| {
            if (ns.parent == @as(?u32, @intCast(index))) {
                if (rects[ni]) |child| group_box = rectUnion(group_box, child);
            }
        }
        if (group_box) |u| {
            const label_w = measurer.width(
                m.namespaces[index].label,
                label_size,
                .{ .bold = true },
            ) * text_slack;
            const w = @max(u.w + 2 * cluster_pad_x, label_w + 20);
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
    const rects = try arena.alloc(?Rect, m.namespaces.len);
    fillClusterRects(rects, m, placements, measurer);
    return rects;
}

fn drawClusterBoxes(
    canvas: *Canvas,
    th: Theme,
    m: *const Model,
    rects: []const ?Rect,
) !void {
    for (m.namespaces, 0..) |_, i| {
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
    for (m.namespaces, 0..) |ns, i| {
        const r = rects[i] orelse continue;
        try canvas.addText(.{
            .pos = .{ .x = r.x + 10, .y = r.y + cluster_title_h * 0.5 + 2 },
            .text = ns.label,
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

fn namespaceRelated(m: *const Model, a: u32, b: u32) bool {
    var current: ?u32 = a;
    var steps: u32 = 0;
    while (current) |idx| {
        if (idx == b) return true;
        if (steps > m.namespaces.len) break;
        current = m.namespaces[idx].parent;
        steps += 1;
    }
    current = b;
    steps = 0;
    while (current) |idx| {
        if (idx == a) return true;
        if (steps > m.namespaces.len) break;
        current = m.namespaces[idx].parent;
        steps += 1;
    }
    return false;
}

fn classInNamespace(m: *const Model, ns_idx: u32, ci: usize) bool {
    var current = m.classes[ci].namespace;
    var steps: u32 = 0;
    while (current) |idx| {
        if (idx == ns_idx) return true;
        if (steps > m.namespaces.len) break;
        current = m.namespaces[idx].parent;
        steps += 1;
    }
    return false;
}

fn namespaceBounds(m: *const Model, placements: []const graph.NodePlacement, ns_idx: u32) ?Rect {
    var bounds: ?Rect = null;
    for (m.classes, 0..) |_, ci| {
        if (!classInNamespace(m, ns_idx, ci)) continue;
        const p = placements[ci];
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

fn shiftNamespace(
    placements: []graph.NodePlacement,
    m: *const Model,
    ns_idx: u32,
    delta: f32,
    cross_x: bool,
) void {
    for (placements, 0..) |*p, ci| {
        if (!classInNamespace(m, ns_idx, ci)) continue;
        shiftPlacement(p, delta, cross_x);
    }
}

fn clusterGap(th: Theme) f32 {
    return @max(th.node_spacing * 0.5, 12);
}

/// Rank spacing needed so nested namespace title bands do not overlap the
/// nodes of the rank above. The first layout exposes the real overlap; the
/// caller reruns the engine with the enlarged spacing so routes stay valid.
fn verticalClusterExtra(
    arena: Allocator,
    m: *const Model,
    placements: []const graph.NodePlacement,
    measurer: text_mod.TextMeasurer,
    cross_x: bool,
) !f32 {
    if (m.namespaces.len == 0) return 0;
    const rects = try arena.alloc(?Rect, m.namespaces.len);
    fillClusterRects(rects, m, placements, measurer);
    var extra: f32 = 0;
    for (m.namespaces, 0..) |_, ni| {
        const box = rects[ni] orelse continue;
        const content = namespaceBounds(m, placements, @intCast(ni)) orelse continue;
        for (m.classes, 0..) |_, ci| {
            if (classInNamespace(m, @intCast(ni), ci)) continue;
            const p = placements[ci];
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

/// Push unrelated namespace boxes apart along the cross axis until boxes have
/// a gap. Returns true when a pair was moved.
fn separateClusterBoxes(
    m: *const Model,
    placements: []graph.NodePlacement,
    rects: []const ?Rect,
    cross_x: bool,
    gap: f32,
) bool {
    var ai: usize = 0;
    while (ai < m.namespaces.len) : (ai += 1) {
        const a = rects[ai] orelse continue;
        var bi = ai + 1;
        while (bi < m.namespaces.len) : (bi += 1) {
            if (namespaceRelated(m, @intCast(ai), @intCast(bi))) continue;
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
            shiftNamespace(placements, m, @intCast(bi), delta, cross_x);
            return true;
        }
    }
    return false;
}

fn separateClusterNodes(
    m: *const Model,
    placements: []graph.NodePlacement,
    rects: []const ?Rect,
    cross_x: bool,
    gap: f32,
) bool {
    for (m.namespaces, 0..) |_, ni| {
        const box = rects[ni] orelse continue;
        for (placements, 0..) |p, ci| {
            if (classInNamespace(m, @intCast(ni), ci)) continue;
            const node: Rect = .{ .x = p.x, .y = p.y, .w = p.w, .h = p.h };
            if (!rectsOverlap(box, node)) continue;
            const delta = escapeClusterDelta(node, box, rects, cross_x, gap);
            shiftPlacement(&placements[ci], delta, cross_x);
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
    var ci: usize = 0;
    while (ci < placements.len) : (ci += 1) {
        const pi = placements[ci];
        const a: Rect = .{ .x = pi.x, .y = pi.y, .w = pi.w, .h = pi.h };
        var cj = ci + 1;
        while (cj < placements.len) : (cj += 1) {
            const pj = placements[cj];
            const b: Rect = .{ .x = pj.x, .y = pj.y, .w = pj.w, .h = pj.h };
            if (!rectsOverlap(a, b)) continue;
            const a_center = (rectCrossMin(a, cross_x) + rectCrossMax(a, cross_x)) * 0.5;
            const b_center = (rectCrossMin(b, cross_x) + rectCrossMax(b, cross_x)) * 0.5;
            const delta: f32 = if (b_center >= a_center)
                rectCrossMax(a, cross_x) + node_gap - rectCrossMin(b, cross_x)
            else
                rectCrossMin(a, cross_x) - node_gap - rectCrossMax(b, cross_x);
            shiftPlacement(&placements[cj], delta, cross_x);
            return true;
        }
    }
    return false;
}

/// Push unrelated namespace boxes and stray nodes apart along the cross axis
/// until boxes have a gap and no non-member node sits inside a cluster box.
fn separateClusters(
    arena: Allocator,
    m: *const Model,
    placements: []graph.NodePlacement,
    measurer: text_mod.TextMeasurer,
    th: Theme,
) !void {
    if (m.namespaces.len == 0) return;
    const cross_x = directionUsesCrossX(m.direction);
    const gap = clusterGap(th);
    const node_gap: f32 = 8;
    const rects = try arena.alloc(?Rect, m.namespaces.len);
    const max_rounds: u32 = @intCast(@min(256, 16 + 4 * (m.namespaces.len + m.classes.len)));
    var round: u32 = 0;
    while (round < max_rounds) : (round += 1) {
        fillClusterRects(rects, m, placements, measurer);
        if (separateClusterBoxes(m, placements, rects, cross_x, gap)) continue;
        if (separateClusterNodes(m, placements, rects, cross_x, gap)) continue;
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

fn markerExtent(kind: MarkerKind) f32 {
    return switch (kind) {
        .none => 0,
        .extension => 12,
        .dependency => 10,
        .composition => 16,
        .aggregation => 16,
        .lollipop => 8,
    };
}

fn drawMarker(
    canvas: *Canvas,
    kind: MarkerKind,
    tip: Point,
    away: Point,
    color: Color,
    background: Color,
) !void {
    if (kind == .none) return;
    switch (kind) {
        .none => {},
        .extension, .aggregation, .composition => {
            const len: f32 = if (kind == .extension) 12 else 16;
            const half: f32 = if (kind == .extension) 6 else 5;
            const perp = perpVec(away);
            const base = addVec(tip, away, len);
            const left = addVec(base, perp, half);
            const right = addVec(base, perp, -half);
            const ops = try canvas.arena.alloc(scene.PathOp, 4);
            ops[0] = .{ .move_to = tip };
            ops[1] = .{ .line_to = left };
            ops[2] = .{ .line_to = right };
            ops[3] = .close;
            const paint: scene.Paint = switch (kind) {
                .extension => .{
                    .fill = background,
                    .stroke = color,
                    .stroke_width = 1.25,
                    .line_join = .round,
                },
                .aggregation => .{
                    .fill = background,
                    .stroke = color,
                    .stroke_width = 1.25,
                    .line_join = .round,
                },
                else => .{
                    .fill = color,
                    .stroke = color,
                    .stroke_width = 1.0,
                    .line_join = .round,
                },
            };
            try canvas.addPath(ops, paint);
        },
        .dependency => {
            const perp = perpVec(away);
            const back = addVec(tip, away, 10);
            const left = addVec(back, perp, 5);
            const right = addVec(back, perp, -5);
            const ops = try canvas.arena.alloc(scene.PathOp, 3);
            ops[0] = .{ .move_to = left };
            ops[1] = .{ .line_to = tip };
            ops[2] = .{ .line_to = right };
            try canvas.addPath(ops, .{
                .stroke = color,
                .stroke_width = 1.25,
                .line_cap = .round,
                .line_join = .round,
            });
        },
        .lollipop => {
            const center = addVec(tip, away, 4);
            try canvas.addEllipse(.{
                .x = center.x - 4,
                .y = center.y - 4,
                .w = 8,
                .h = 8,
            }, .{
                .fill = background,
                .stroke = color,
                .stroke_width = 1.25,
            });
        },
    }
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

/// Bounding box of one arrowhead, padded so a label pill stays clear of it.
fn markerRect(raw_tip: Point, trimmed_tip: Point) Rect {
    var min_x = @min(raw_tip.x, trimmed_tip.x);
    var max_x = @max(raw_tip.x, trimmed_tip.x);
    var min_y = @min(raw_tip.y, trimmed_tip.y);
    var max_y = @max(raw_tip.y, trimmed_tip.y);
    if (@abs(raw_tip.x - trimmed_tip.x) <= @abs(raw_tip.y - trimmed_tip.y)) {
        min_x -= 7;
        max_x += 7;
        min_y -= 3;
        max_y += 3;
    } else {
        min_x -= 3;
        max_x += 3;
        min_y -= 7;
        max_y += 7;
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

fn routePoints(
    arena: Allocator,
    rel: Relation,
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

fn drawRelation(
    canvas: *Canvas,
    th: Theme,
    rel: Relation,
    source_points: []const graph.Point,
    placements: []const graph.NodePlacement,
    blockers: *std.ArrayList(Rect),
) !void {
    const raw = try routePoints(canvas.arena, rel, source_points, placements);
    if (raw.len == 0) return;
    const color = th.line_color;
    const background = th.background;
    const trim1 = markerExtent(rel.type1);
    const trim2 = markerExtent(rel.type2);
    const trimmed = try trimPoints(canvas.arena, raw, trim1, trim2);
    const ops = try canvas.arena.alloc(scene.PathOp, trimmed.len);
    ops[0] = .{ .move_to = trimmed[0] };
    for (trimmed[1..], 1..) |pt, i| ops[i] = .{ .line_to = pt };
    try canvas.addPath(ops, .{
        .stroke = color,
        .stroke_width = th.stroke_width,
        .dash = if (rel.line == .dotted) &dotted_dash else &.{},
        .line_join = .round,
    });
    if (raw.len >= 2) {
        const d_start = unitVec(raw[0], raw[1]);
        const d_end = unitVec(raw[raw.len - 1], raw[raw.len - 2]);
        try drawMarker(canvas, rel.type1, raw[0], d_start, color, background);
        try drawMarker(canvas, rel.type2, raw[raw.len - 1], d_end, color, background);
        try drawCardinality(canvas, th, rel.card1, raw[0], d_start, trim1);
        try drawCardinality(canvas, th, rel.card2, raw[raw.len - 1], d_end, trim2);
    }
    if (rel.label) |label| {
        if (label.len > 0) {
            try appendMarkerBlockers(blockers, canvas.arena, raw, trimmed, trim1, trim2);
            try drawLabelWithBackground(canvas, th, label, trimmed, blockers);
        }
    }
}

fn drawCardinality(
    canvas: *Canvas,
    th: Theme,
    card: ?[]const u8,
    tip: Point,
    away: Point,
    extent: f32,
) !void {
    const text = card orelse return;
    if (text.len == 0) return;
    const perp = perpVec(away);
    const base = addVec(tip, away, extent + 12);
    const pos = addVec(base, perp, 8);
    try canvas.addText(.{
        .pos = pos,
        .text = text,
        .size = 12,
        .anchor = .middle,
        .baseline = .middle,
        .color = th.text_color,
    });
}

fn drawLabelWithBackground(
    canvas: *Canvas,
    th: Theme,
    label: []const u8,
    points: []const Point,
    blockers: *std.ArrayList(Rect),
) !void {
    const lines = try splitLabelLines(canvas.arena, label);
    if (lines.len == 0) return;
    var max_w: f32 = 0;
    for (lines) |line| {
        max_w = @max(max_w, canvas.measurer.width(line, label_size, .{}) * text_slack);
    }
    const line_h = label_size * label_line_ratio;
    const w = max_w + 2 * label_pad_x;
    const h = @as(f32, @floatFromInt(lines.len)) * line_h + 2 * label_pad_y;
    const bg = chooseLabelRect(points, w, h, blockers.items);
    try canvas.addRect(bg, 2, .{ .fill = th.primary_color });
    for (lines, 0..) |line, i| {
        const index: f32 = @floatFromInt(i);
        const y = bg.y + label_pad_y + (index + 0.5) * line_h;
        try canvas.addText(.{
            .pos = .{ .x = bg.x + bg.w * 0.5, .y = y },
            .text = line,
            .size = label_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = th.text_color,
        });
    }
    try blockers.append(canvas.arena, bg);
}

fn splitLabelLines(arena: Allocator, text: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\n') {
            try appendTrimmedLine(arena, &lines, text[start..i]);
            i += 1;
            start = i;
            continue;
        }
        if (text[i] == '<') {
            if (matchBrTag(text, i)) |after| {
                try appendTrimmedLine(arena, &lines, text[start..i]);
                i = after;
                start = i;
                continue;
            }
        }
        i += 1;
    }
    try appendTrimmedLine(arena, &lines, text[start..]);
    return lines.toOwnedSlice(arena);
}

fn appendTrimmedLine(
    arena: Allocator,
    lines: *std.ArrayList([]const u8),
    raw: []const u8,
) !void {
    const clean = mem.trim(u8, raw, " \t\r");
    if (clean.len == 0) return;
    try lines.append(arena, clean);
}

fn matchBrTag(text: []const u8, at: usize) ?usize {
    if (at + 3 > text.len) return null;
    if (!std.ascii.eqlIgnoreCase(text[at .. at + 3], "<br")) return null;
    var i = at + 3;
    if (i < text.len and text[i] == ' ') i += 1;
    if (i < text.len and text[i] == '/') i += 1;
    if (i < text.len and text[i] == '>') return i + 1;
    return null;
}

const NoteLayout = struct {
    rect: Rect,
    lines: []const []const u8,
    target: ?u32,
};

fn noteBox(
    arena: Allocator,
    measurer: text_mod.TextMeasurer,
    text: []const u8,
) !struct { w: f32, h: f32, lines: []const []const u8 } {
    const lines = try splitLabelLines(arena, text);
    var max_w: f32 = 0;
    for (lines) |line| max_w = @max(max_w, measurer.width(line, 14, .{}) * text_slack);
    const w = @max(max_w + 16, 60);
    const h = @as(f32, @floatFromInt(@max(lines.len, 1))) * 20 + 12;
    return .{ .w = w, .h = h, .lines = lines };
}

fn drawNoteBox(canvas: *Canvas, th: Theme, note: NoteLayout) !void {
    try canvas.addRect(note.rect, 0, .{
        .fill = th.note_bkg,
        .stroke = th.note_border,
        .stroke_width = th.stroke_width,
    });
    for (note.lines, 0..) |line, i| {
        const index: f32 = @floatFromInt(i);
        try canvas.addText(.{
            .pos = .{
                .x = note.rect.x + 8,
                .y = note.rect.y + 6 + (index + 0.5) * 20,
            },
            .text = line,
            .size = 14,
            .anchor = .start,
            .baseline = .middle,
            .color = th.text_color,
        });
    }
}

fn computeContentRight(
    graph_width: f32,
    placements: []const graph.NodePlacement,
    cluster_rects: []const ?Rect,
) f32 {
    var right = graph_width;
    for (placements) |p| right = @max(right, p.x + p.w);
    for (cluster_rects) |maybe| {
        if (maybe) |r| right = @max(right, r.x + r.w);
    }
    return right;
}

fn computeContentBottom(
    graph_height: f32,
    placements: []const graph.NodePlacement,
    cluster_rects: []const ?Rect,
) f32 {
    var bottom = graph_height;
    for (placements) |p| bottom = @max(bottom, p.y + p.h);
    for (cluster_rects) |maybe| {
        if (maybe) |r| bottom = @max(bottom, r.y + r.h);
    }
    return bottom;
}

fn layoutNotes(
    arena: Allocator,
    measurer: text_mod.TextMeasurer,
    m: *const Model,
    placements: []const graph.NodePlacement,
    cluster_rects: []const ?Rect,
) ![]NoteLayout {
    const result = try arena.alloc(NoteLayout, m.notes.len);
    const right = computeContentRight(0, placements, cluster_rects);
    var y_cursor: f32 = 0;
    var bottom = computeContentBottom(0, placements, cluster_rects);
    for (m.notes, 0..) |note, i| {
        const box = try noteBox(arena, measurer, note.text);
        if (note.target) |target| {
            const rect: Rect = .{
                .x = right + 36,
                .y = y_cursor,
                .w = box.w,
                .h = box.h,
            };
            y_cursor += box.h + 16;
            bottom = @max(bottom, rect.y + rect.h);
            result[i] = .{ .rect = rect, .lines = box.lines, .target = target };
        } else {
            result[i] = .{
                .rect = .{ .x = 0, .y = 0, .w = box.w, .h = box.h },
                .lines = box.lines,
                .target = null,
            };
        }
    }
    var floating_y = bottom + 24;
    for (result) |*note| {
        if (note.target != null) continue;
        note.rect.y = floating_y;
        floating_y += note.rect.h + 16;
    }
    return result;
}

fn drawNoteConnectors(
    canvas: *Canvas,
    th: Theme,
    notes: []const NoteLayout,
    placements: []const graph.NodePlacement,
) !void {
    for (notes) |note| {
        const target = note.target orelse continue;
        const p = placements[target];
        const start: Point = .{ .x = p.x + p.w, .y = p.y + p.h * 0.5 };
        const end: Point = .{ .x = note.rect.x, .y = note.rect.y + note.rect.h * 0.5 };
        try canvas.addLine(start, end, .{
            .stroke = th.line_color,
            .stroke_width = th.stroke_width,
            .dash = &note_dash,
        });
    }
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

/// Lay out a parsed class model into a scene owned by `arena`.
fn runLayout(
    arena: Allocator,
    m: *const Model,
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
        if (m.namespaces.len == 0 or attempt >= 3) break;
        const extra = try verticalClusterExtra(arena, m, result.nodes, measurer, cross_x);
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
    for (m.namespaces, 0..) |ns, i| {
        const r = cluster_rects[i] orelse continue;
        try blockers.append(arena, clusterTitleRect(measurer, r, ns.label));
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
    for (m.relations, 0..) |rel, i| {
        if (i >= routes.len) continue;
        const route_points = try shiftRoute(
            arena,
            routes[i].points,
            shifts[rel.from],
            shifts[rel.to],
            cross_x,
        );
        try drawRelation(canvas, th, rel, route_points, placements, blockers);
    }
}

pub fn layout(arena: Allocator, m: *const Model, opts: Options) !scene.Scene {
    if (m.relations.len > opts.limits.max_edges) return error.TooManyEdges;
    const th = opts.theme;
    const measurer = opts.measurer;
    const styles = try arena.alloc(Style, m.classes.len);
    const nodes = try arena.alloc(graph.NodeInput, m.classes.len);
    for (m.classes, 0..) |c, i| {
        styles[i] = try resolveStyle(arena, m, c);
        const box = try measureClass(arena, measurer, c);
        nodes[i] = .{
            .size = .{ .w = box.w, .h = box.h },
            .rank_group = c.namespace,
        };
    }
    const edges = try arena.alloc(graph.EdgeInput, m.relations.len);
    for (m.relations, 0..) |rel, i| {
        edges[i] = .{ .from = rel.from, .to = rel.to, .min_len = 1 };
    }
    const cross_x = directionUsesCrossX(m.direction);
    const result = try runLayout(arena, m, nodes, edges, th, measurer, cross_x);
    const placements = try arena.dupe(graph.NodePlacement, result.nodes);
    try separateClusters(arena, m, placements, measurer, th);
    const cluster_rects = try computeClusterRects(arena, m, placements, measurer);
    const shifts = try arena.alloc(f32, placements.len);
    for (placements, 0..) |p, i| {
        shifts[i] = crossCenter(p, cross_x) - crossCenter(result.nodes[i], cross_x);
    }
    var canvas: Canvas = .{ .arena = arena, .measurer = measurer };
    try drawClusterBoxes(&canvas, th, m, cluster_rects);
    for (m.classes, 0..) |c, i| {
        try drawClassBox(&canvas, th, c, styles[i], placements[i]);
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
    const notes = try layoutNotes(arena, measurer, m, placements, cluster_rects);
    try drawNoteConnectors(&canvas, th, notes, placements);
    for (notes) |note| try drawNoteBox(&canvas, th, note);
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

/// Parse preprocessed class text and lay it out in one call.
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
    if (label.len == 0) return;
    const trimmed = mem.trim(u8, label, " \t\r");
    if (trimmed.len == 0) return;
    if (mem.find(u8, hay, label) != null) return;
    if (mem.find(u8, hay, trimmed) != null) return;
    return error.TestUnexpectedResult;
}

fn expectLinesPresent(arena: Allocator, hay: []const u8, label: []const u8) !void {
    const lines = try splitLabelLines(arena, label);
    for (lines) |line| try expectLabelPresent(hay, line);
}

fn expectModelLabels(arena: Allocator, m: *const Model, hay: []const u8) !void {
    for (m.classes) |c| {
        try expectLabelPresent(hay, c.label);
        if (c.annotation) |ann| try expectLabelPresent(hay, try displayAnnotation(arena, ann));
        for (c.attributes) |member| try expectLabelPresent(hay, member.text);
        for (c.methods) |member| try expectLabelPresent(hay, member.text);
    }
    for (m.relations) |rel| {
        if (rel.label) |label| try expectLinesPresent(arena, hay, label);
        if (rel.card1) |card| try expectLabelPresent(hay, card);
        if (rel.card2) |card| try expectLabelPresent(hay, card);
    }
    for (m.notes) |note| try expectLinesPresent(arena, hay, note.text);
    for (m.namespaces) |ns| try expectLabelPresent(hay, ns.label);
}

fn findClass(m: *const Model, id: []const u8) ?ClassInfo {
    for (m.classes) |c| {
        if (mem.eql(u8, c.id, id)) return c;
    }
    return null;
}

test "class: relation operators parse both directions and line styles" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\classDiagram
        \\classA <|-- classB
        \\classC *-- classD
        \\classE o-- classF
        \\classG <-- classH
        \\classI -- classJ
        \\classK <.. classL
        \\classM <|.. classN
        \\classO .. classP
        \\classQ --|> classR
        \\classS --* classT
        \\classU --o classV
        \\classW --> classX
        \\classY ..> classZ
        \\classA2 ..|> classB2
        \\classC2 --() bar
        \\bar ()-- classD2
        \\Animal <|--|> Zebra
    ;
    const m = try parse(arena, source);
    try testing.expectEqual(@as(usize, 17), m.relations.len);
    const r0 = m.relations[0];
    try testing.expectEqual(MarkerKind.extension, r0.type1);
    try testing.expectEqual(MarkerKind.none, r0.type2);
    try testing.expectEqual(LineKind.solid, r0.line);
    try testing.expectEqual(MarkerKind.composition, m.relations[1].type1);
    try testing.expectEqual(MarkerKind.aggregation, m.relations[2].type1);
    try testing.expectEqual(MarkerKind.dependency, m.relations[3].type1);
    try testing.expectEqual(MarkerKind.none, m.relations[4].type1);
    try testing.expectEqual(MarkerKind.none, m.relations[4].type2);
    try testing.expectEqual(LineKind.dotted, m.relations[7].line);
    try testing.expectEqual(MarkerKind.extension, m.relations[8].type2);
    try testing.expectEqual(MarkerKind.composition, m.relations[9].type2);
    try testing.expectEqual(MarkerKind.aggregation, m.relations[10].type2);
    try testing.expectEqual(MarkerKind.dependency, m.relations[11].type2);
    try testing.expectEqual(LineKind.dotted, m.relations[12].line);
    try testing.expectEqual(MarkerKind.extension, m.relations[13].type2);
    try testing.expectEqual(LineKind.dotted, m.relations[13].line);
    try testing.expectEqual(MarkerKind.lollipop, m.relations[14].type2);
    try testing.expectEqual(MarkerKind.lollipop, m.relations[15].type1);
    try testing.expectEqual(MarkerKind.extension, m.relations[16].type1);
    try testing.expectEqual(MarkerKind.extension, m.relations[16].type2);
}

test "class: cardinalities, labels, members, annotations, notes" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\classDiagram
        \\note "General note"
        \\note for Duck "can fly<br>can swim"
        \\class Animal
        \\class Duck["Duck label"] {
        \\  <<interface>>
        \\  +String name
        \\  +quack()
        \\}
        \\<<abstract>> Animal
        \\Animal : +int age
        \\Animal: +isMammal()
        \\Customer "1" --> "*" Order : places
        \\Galaxy --> "many" Star : Contains
        \\Student "1" --o "1" IdCard : carries
    ;
    const m = try parse(arena, source);
    try testing.expectEqual(@as(usize, 8), m.classes.len);
    const duck = findClass(&m, "Duck").?;
    try testing.expectEqualStrings("Duck label", duck.label);
    try testing.expectEqualStrings("<<interface>>", duck.annotation.?);
    try testing.expectEqual(@as(usize, 1), duck.attributes.len);
    try testing.expectEqual(@as(usize, 1), duck.methods.len);
    try testing.expectEqualStrings("+String name", duck.attributes[0].text);
    try testing.expectEqualStrings("+quack()", duck.methods[0].text);
    const animal = findClass(&m, "Animal").?;
    try testing.expectEqualStrings("<<abstract>>", animal.annotation.?);
    try testing.expectEqual(@as(usize, 1), animal.attributes.len);
    try testing.expectEqual(@as(usize, 1), animal.methods.len);
    const rel = m.relations[0];
    try testing.expectEqualStrings("1", rel.card1.?);
    try testing.expectEqualStrings("*", rel.card2.?);
    try testing.expectEqualStrings("places", rel.label.?);
    try testing.expectEqualStrings("many", m.relations[1].card2.?);
    try testing.expectEqual(MarkerKind.aggregation, m.relations[2].type2);
    try testing.expectEqual(@as(usize, 2), m.notes.len);
    try testing.expect(m.notes[0].target == null);
    try testing.expect(m.notes[1].target != null);
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(&sc, &out.writer);
    const hay = try textHaystack(arena, out.written());
    try expectModelLabels(arena, &m, hay);
}

test "class: namespaces cluster and custom label" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\classDiagram
        \\namespace Platform {
        \\  namespace Auth {
        \\    class UserService {
        \\      +login()
        \\    }
        \\  }
        \\  class Gateway {
        \\    +route()
        \\  }
        \\}
        \\Gateway --> UserService : delegates
    ;
    const m = try parse(arena, source);
    try testing.expectEqual(@as(usize, 2), m.namespaces.len);
    try testing.expectEqual(@as(usize, 2), m.classes.len);
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var secondary: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                if (r.paint.fill) |fill| {
                    if (fill.r == 0xFF and fill.g == 0xFF and fill.b == 0xDE) secondary += 1;
                }
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 2), secondary);
}

test "class: style overrides via classDef, default and inline style" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\classDiagram
        \\  class Animal:::pink
        \\  class Mineral
        \\  classDef default fill:#f96,color:red
        \\  classDef pink color:#f9f
        \\  style Mineral fill:#bbf,stroke:#f66,stroke-width:2px,color:#fff,stroke-dasharray: 5 5
    ;
    const m = try parse(arena, source);
    try testing.expectEqual(@as(usize, 2), m.classes.len);
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var mineral_fill: ?Color = null;
    var mineral_dash: usize = 0;
    var animal_text: ?Color = null;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const fill = r.paint.fill orelse continue;
                if (fill.r == 0xBB and fill.g == 0xBB and fill.b == 0xFF) {
                    mineral_fill = fill;
                    mineral_dash = r.paint.dash.len;
                    try testing.expectEqual(@as(f32, 2), r.paint.stroke_width);
                }
            },
            .text => |t| {
                if (mem.eql(u8, t.text, "Animal")) animal_text = t.color;
            },
            else => {},
        }
    }
    try testing.expect(mineral_fill != null);
    try testing.expectEqual(@as(usize, 2), mineral_dash);
    try testing.expect(animal_text != null);
    try testing.expectEqual(@as(u8, 0xFF), animal_text.?.r);
    try testing.expectEqual(@as(u8, 0x99), animal_text.?.g);
    try testing.expectEqual(@as(u8, 0xFF), animal_text.?.b);
}

test "class: notes render with dashed connector and yellow box" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\classDiagram
        \\  class A
        \\  note for A "first<br>second"
        \\  note "floating"
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var note_boxes: usize = 0;
    var dashed: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const fill = r.paint.fill orelse continue;
                if (fill.r == 0xFF and fill.g == 0xF5 and fill.b == 0xAD) note_boxes += 1;
            },
            .path => |p| {
                if (p.paint.dash.len > 0) dashed += 1;
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 2), note_boxes);
    try testing.expect(dashed >= 1);
}

test "class: all 38 docs examples render deterministic with labels" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/class-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    const docs = parsed.array.items;
    try testing.expectEqual(@as(usize, 38), docs.len);
    for (docs) |doc| {
        const source = try stripDoc(arena, doc.string);
        const first = try checkScene(arena, source);
        const second = try checkScene(arena, source);
        try testing.expectEqualStrings(first, second);
        const m = try parse(arena, source);
        const hay = try textHaystack(arena, first);
        try expectModelLabels(arena, &m, hay);
    }
}

test "class: generated 50 classes and 50 relations render finite" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "classDiagram\n");
    for (0..50) |i| {
        try source.appendSlice(arena, try arena.print(
            "  class C{d} {{\n    +int field{d}\n    +method{d}()\n  }}\n",
            .{ i, i, i },
        ));
    }
    for (0..49) |i| {
        try source.appendSlice(arena, try arena.print(
            "  C{d} --> C{d} : rel{d}\n",
            .{ i, i + 1, i },
        ));
    }
    const first = try checkScene(arena, source.items);
    const second = try checkScene(arena, source.items);
    try testing.expectEqualStrings(first, second);
    try testing.expect(mem.find(u8, first, "C49") != null);
    try testing.expect(mem.find(u8, first, "rel48") != null);
}

test "class: malformed input returns clean errors" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectError(error.SyntaxError, renderScene(arena, "not a diagram", .{}));
    try testing.expectError(
        error.SyntaxError,
        renderScene(arena, "classDiagram\nclass A {", .{}),
    );
    try testing.expectError(
        error.SyntaxError,
        renderScene(arena, "classDiagram\nnamespace X {\nclass A\n", .{}),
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

const class_cluster_20 =
    \\classDiagram
    \\    namespace Platform {
    \\        namespace Auth {
    \\            class UserService {
    \\                +login()
    \\                +logout()
    \\            }
    \\        }
    \\        namespace Data {
    \\            class Repository {
    \\                +find()
    \\                +save()
    \\            }
    \\        }
    \\        class Gateway {
    \\            +route()
    \\        }
    \\    }
    \\    Gateway --> UserService : delegates
    \\    Gateway --> Repository : delegates
;

const class_cluster_21 =
    \\classDiagram
    \\    namespace Company.Engineering.Backend {
    \\        class Developer {
    \\            +writeCode()
    \\        }
    \\    }
    \\    namespace Company.Engineering.Frontend {
    \\        class Designer {
    \\            +createMockup()
    \\        }
    \\    }
    \\    namespace Company {
    \\        class CEO {
    \\            +makeDecisions()
    \\        }
    \\    }
    \\    CEO --> Developer : oversees
    \\    CEO --> Designer : oversees
;

test "class: namespace clusters enclose members, keep gaps, and clear labels" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const th = theme_mod.default;
    const sources = [_][]const u8{ class_cluster_20, class_cluster_21 };
    for (sources) |source| {
        const m = try parse(arena, source);
        const sc = try renderScene(arena, source, .{});
        try expectFiniteScene(&sc);
        const clusters = try sceneRects(arena, &sc, th.secondary_color, true);
        const classes = try sceneRects(arena, &sc, th.primary_color, true);
        const pills = try sceneRects(arena, &sc, th.primary_color, false);
        try testing.expectEqual(m.namespaces.len, clusters.len);
        try testing.expectEqual(m.classes.len, classes.len);
        try testing.expect(pills.len >= 2);
        for (m.namespaces, 0..) |ns, ni| {
            const box = clusters[ni];
            for (m.classes, 0..) |_, ci| {
                if (!classInNamespace(&m, @intCast(ni), ci)) continue;
                const node = classes[ci];
                try testing.expect(box.x <= node.x - 10);
                try testing.expect(box.y <= node.y - 20);
                try testing.expect(box.x + box.w >= node.x + node.w + 10);
                try testing.expect(box.y + box.h >= node.y + node.h + 8);
            }
            const title = clusterTitleRect(text_mod.TextMeasurer.default, box, ns.label);
            for (pills) |pill| try testing.expect(!rectsOverlapGap(pill, title, 0));
            const title_index = textItemIndex(&sc, ns.label, label_size) orelse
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
        for (m.namespaces, 0..) |_, ai| {
            for (m.namespaces, 0..) |_, bi| {
                if (ai >= bi) continue;
                if (namespaceRelated(&m, @intCast(ai), @intCast(bi))) continue;
                try testing.expect(!rectsOverlapGap(clusters[ai], clusters[bi], 20));
            }
        }
        for (m.namespaces, 0..) |_, ni| {
            for (m.classes, 0..) |_, ci| {
                if (classInNamespace(&m, @intCast(ni), ci)) continue;
                try testing.expect(!rectsOverlap(clusters[ni], classes[ci]));
            }
        }
    }
}

test "class: member text keeps fallback-font headroom inside its box" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\classDiagram
        \\class Duck{
        \\    +String beakColor
        \\    +swim()
        \\    +quack()
        \\}
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    const boxes = try sceneRects(arena, &sc, theme_mod.default.primary_color, true);
    try testing.expectEqual(@as(usize, 1), boxes.len);
    const box = boxes[0];
    const text_index = textItemIndex(&sc, "+String beakColor", member_size) orelse
        return error.TestUnexpectedResult;
    const text = switch (sc.items[text_index]) {
        .text => |value| value,
        else => return error.TestUnexpectedResult,
    };
    const fallback_w = text_mod.TextMeasurer.default.width(text.text, text.size, .{}) * 1.10;
    try testing.expect(text.pos.x + fallback_w <= box.x + box.w - 6);
}

test "class: empty diagram renders positive viewBox" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const sc = try renderScene(arena, "classDiagram\n", .{});
    try expectFiniteScene(&sc);
}
