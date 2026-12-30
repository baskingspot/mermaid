//! State diagram module: parser, model, and scene layout.
//!
//! `parse` turns preprocessed `stateDiagram` / `stateDiagram-v2` text into an
//! arena-owned `Model`; `layout` lays each scope out with the generic layered
//! graph engine and emits an allocator-free `scene.Scene`; `renderScene` is
//! parse plus layout.
//!
//! Supported syntax follows `mermaid@12.1.0` (`grammar/state/stateDiagram.jison`):
//! transitions, `[*]` start/end pseudo states, state descriptions, nested
//! composite states, concurrent regions (`--`), `<<choice>>` / `<<fork>>` /
//! `<<join>>`, notes (single line and block), `direction`, and
//! `classDef` / `class` / `style` / inline `:::class`.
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

pub const StateKind = enum { normal, composite, start, end, choice, fork, join };

pub const Side = enum { left, right };

pub const Transition = struct {
    from: u32,
    to: u32,
    label: ?[]const u8 = null,
};

pub const Note = struct {
    target: ?u32,
    side: Side,
    text: []const u8,

    pub fn init(text: []const u8) Note {
        return .{
            .text = text,
            .target = null,
            .side = .right,
        };
    }
};

pub const Region = struct {
    states: []const u32,
    transitions: []const Transition,
    notes: []const Note,

    pub const empty: Region = .{
        .states = &.{},
        .transitions = &.{},
        .notes = &.{},
    };
};

pub const StateInfo = struct {
    id: []const u8,
    label: []const u8,
    kind: StateKind,
    parent: ?u32,
    scope: ?u32,
    css: []const []const u8,
    styles: []const []const u8,

    pub fn init(id: []const u8, label: []const u8) StateInfo {
        return .{
            .id = id,
            .label = label,
            .kind = .normal,
            .parent = null,
            .scope = null,
            .css = &.{},
            .styles = &.{},
        };
    }
};

pub const Scope = struct {
    parent_state: ?u32,
    direction: Direction,
    regions: []const Region,

    pub const empty: Scope = .{
        .parent_state = null,
        .direction = .TB,
        .regions = &.{},
    };
};

pub const ClassDef = struct {
    name: []const u8,
    raw: []const u8,
};

pub const Model = struct {
    states: []const StateInfo,
    scopes: []const Scope,
    class_defs: []const ClassDef,
    title: ?[]const u8,
    desc: ?[]const u8,

    pub const empty: Model = .{
        .states = &.{},
        .scopes = &.{},
        .class_defs = &.{},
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
    .{ "blue", Color{ .r = 0x00, .g = 0x80, .b = 0xFF, .a = 1.0 } },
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

fn resolveStyle(arena: Allocator, m: *const Model, s: StateInfo) !Style {
    var style: Style = .{};
    for (m.class_defs) |def| {
        if (mem.eql(u8, def.name, "default")) try applyStyle(arena, &style, def.raw);
    }
    for (s.css) |css_name| {
        for (m.class_defs) |def| {
            if (mem.eql(u8, def.name, css_name)) try applyStyle(arena, &style, def.raw);
        }
    }
    for (s.styles) |raw| try applyStyle(arena, &style, raw);
    return style;
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

const DraftRegion = struct {
    states: std.ArrayList(u32) = .empty,
    transitions: std.ArrayList(Transition) = .empty,
    notes: std.ArrayList(Note) = .empty,
};

const DraftScope = struct {
    parent_state: ?u32 = null,
    parent_scope: ?u32 = null,
    own_direction: ?Direction = null,
    regions: std.ArrayList(DraftRegion) = .empty,
};

const DraftState = struct {
    id: []const u8,
    label: []const u8,
    has_description: bool = false,
    kind: StateKind = .normal,
    parent: ?u32 = null,
    scope: ?u32 = null,
    css: std.ArrayList([]const u8) = .empty,
    styles: std.ArrayList([]const u8) = .empty,
};

const PendingCss = struct {
    id: []const u8,
    class_name: []const u8,
};

const PendingStyle = struct {
    id: []const u8,
    raw: []const u8,
};

const Frame = struct {
    scope_idx: u32,
    region_idx: u32,
};

const Parser = struct {
    arena: Allocator,
    states: std.ArrayList(DraftState) = .empty,
    scopes: std.ArrayList(DraftScope) = .empty,
    frames: std.ArrayList(Frame) = .empty,
    class_defs: std.ArrayList(ClassDef) = .empty,
    pending_css: std.ArrayList(PendingCss) = .empty,
    pending_styles: std.ArrayList(PendingStyle) = .empty,
    title: ?[]const u8 = null,
    desc: ?[]const u8 = null,
    seen_header: bool = false,

    fn run(self: *Parser, text: []const u8) !void {
        try self.scopes.append(self.arena, .{ .regions = blk: {
            var regions: std.ArrayList(DraftRegion) = .empty;
            try regions.append(self.arena, .{});
            break :blk regions;
        } });
        try self.frames.append(self.arena, .{ .scope_idx = 0, .region_idx = 0 });
        var lines: std.ArrayList([]const u8) = .empty;
        var it = mem.splitScalar(u8, text, '\n');
        while (it.next()) |line| {
            const without_cr = mem.trimEnd(u8, line, "\r");
            try lines.append(self.arena, without_cr);
        }
        var i: usize = 0;
        while (i < lines.items.len) : (i += 1) {
            const line = stripInlineComment(lines.items[i]);
            const trimmed = mem.trim(u8, line, " \t");
            if (trimmed.len == 0) continue;
            if (mem.startsWith(u8, trimmed, "%%")) continue;
            if (!self.seen_header) {
                if (mem.startsWith(u8, trimmed, "stateDiagram")) {
                    self.seen_header = true;
                    continue;
                }
                return error.SyntaxError;
            }
            try self.lineDispatch(lines.items, &i, trimmed);
        }
        if (!self.seen_header) return error.SyntaxError;
        if (self.frames.items.len > 1) return error.SyntaxError;
    }

    fn lineDispatch(
        self: *Parser,
        lines: []const []const u8,
        i: *usize,
        trimmed: []const u8,
    ) !void {
        if (mem.eql(u8, trimmed, "}")) {
            if (self.frames.items.len <= 1) return error.SyntaxError;
            _ = self.frames.pop();
            return;
        }
        if (mem.startsWith(u8, trimmed, "note") and wordBoundary(trimmed, "note")) {
            try self.parseNote(lines, i, trimmed);
            return;
        }
        if (mem.startsWith(u8, trimmed, "accTitle")) {
            self.title = afterColonValue(trimmed, "accTitle");
            return;
        }
        if (mem.startsWith(u8, trimmed, "accDescr")) {
            try self.parseAccDescr(lines, i, trimmed);
            return;
        }
        if (wordStarts(trimmed, "hide") or wordStarts(trimmed, "scale") or
            wordStarts(trimmed, "click"))
        {
            return;
        }
        try self.statement(trimmed);
    }

    fn parseAccDescr(
        self: *Parser,
        lines: []const []const u8,
        i: *usize,
        trimmed: []const u8,
    ) !void {
        var rest = mem.trimStart(u8, trimmed["accDescr".len..], " \t");
        if (rest.len > 0 and rest[0] == ':') {
            self.desc = mem.trim(u8, rest[1..], " \t");
            return;
        }
        if (rest.len == 0 or rest[0] != '{') return;
        rest = rest[1..];
        var buffer: std.ArrayList(u8) = .empty;
        if (mem.findScalar(u8, rest, '}')) |close| {
            try buffer.appendSlice(self.arena, mem.trim(u8, rest[0..close], " \t"));
            self.desc = buffer.items;
            return;
        }
        try buffer.appendSlice(self.arena, mem.trim(u8, rest, " \t"));
        var j = i.* + 1;
        while (j < lines.len) : (j += 1) {
            const raw = mem.trim(u8, lines[j], " \t\r");
            if (mem.findScalar(u8, raw, '}')) |close| {
                const text = mem.trim(u8, raw[0..close], " \t");
                if (text.len > 0) {
                    try buffer.append(self.arena, '\n');
                    try buffer.appendSlice(self.arena, text);
                }
                i.* = j;
                break;
            }
            if (raw.len > 0) {
                if (buffer.items.len > 0) try buffer.append(self.arena, '\n');
                try buffer.appendSlice(self.arena, raw);
            }
        }
        self.desc = buffer.items;
    }

    fn currentScope(self: *Parser) u32 {
        const len = self.frames.items.len;
        return self.frames.items[len - 1].scope_idx;
    }

    fn currentRegion(self: *Parser) u32 {
        const len = self.frames.items.len;
        return self.frames.items[len - 1].region_idx;
    }

    fn currentParent(self: *Parser) ?u32 {
        return self.scopes.items[self.currentScope()].parent_state;
    }

    fn statement(self: *Parser, trimmed: []const u8) !void {
        if (mem.eql(u8, trimmed, "--")) {
            try self.pushConcurrentRegion();
            return;
        }
        if (wordStarts(trimmed, "direction")) {
            const rest = mem.trim(u8, trimmed["direction".len..], " \t");
            if (parseDirectionWord(rest)) |dir| {
                self.scopes.items[self.currentScope()].own_direction = dir;
            }
            return;
        }
        if (wordStarts(trimmed, "classDef")) return self.parseClassDef(trimmed);
        if (wordStarts(trimmed, "style")) return self.parseStyleStmt(trimmed);
        if (wordStarts(trimmed, "class")) return self.parseClassStmt(trimmed);
        if (wordStarts(trimmed, "state")) return self.parseStateDecl(trimmed);
        if (mem.find(u8, trimmed, "-->") != null) return self.parseTransition(trimmed);
        if (findStatementColon(trimmed)) |colon| {
            const left = mem.trim(u8, trimmed[0..colon], " \t");
            const right = mem.trim(u8, trimmed[colon + 1 ..], " \t");
            if (left.len == 0) return;
            const ref = splitStateRef(left);
            const idx = try self.getOrCreateState(ref.id);
            if (ref.css) |css| try self.states.items[idx].css.append(self.arena, css);
            if (right.len > 0) {
                self.states.items[idx].label = right;
                self.states.items[idx].has_description = true;
            }
            return;
        }
        const ref = splitStateRef(trimmed);
        if (ref.id.len == 0) return;
        if (mem.findScalar(u8, ref.id, ' ') != null) return;
        const idx = try self.getOrCreateState(ref.id);
        if (ref.css) |css| try self.states.items[idx].css.append(self.arena, css);
    }

    fn pushConcurrentRegion(self: *Parser) !void {
        const frame = &self.frames.items[self.frames.items.len - 1];
        const scope_idx = frame.scope_idx;
        try self.scopes.items[scope_idx].regions.append(self.arena, .{});
        frame.region_idx = @intCast(self.scopes.items[scope_idx].regions.items.len - 1);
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

    fn parseStateDecl(self: *Parser, trimmed: []const u8) !void {
        const rest = mem.trim(u8, trimmed["state".len..], " \t");
        if (rest.len == 0) return;
        if (rest[0] == '"') {
            const close = mem.findScalarPos(u8, rest, 1, '"') orelse
                return error.SyntaxError;
            const desc = rest[1..close];
            var after = mem.trim(u8, rest[close + 1 ..], " \t");
            if (!startsWithWord(after, "as")) return error.SyntaxError;
            after = mem.trim(u8, after["as".len..], " \t");
            const id_end = tokenEnd(after, 0);
            if (id_end == 0) return error.SyntaxError;
            const ref = splitStateRef(after[0..id_end]);
            const tail = mem.trim(u8, after[id_end..], " \t");
            const idx = try self.getOrCreateState(ref.id);
            self.states.items[idx].label = desc;
            self.states.items[idx].has_description = true;
            if (ref.css) |css| try self.states.items[idx].css.append(self.arena, css);
            if (tail.len > 0 and tail[0] == '{') try self.openComposite(idx);
            return;
        }
        const id_end = tokenEnd(rest, 0);
        if (id_end == 0) return;
        const id_token = rest[0..id_end];
        const ref = splitStateRef(id_token);
        var after = mem.trim(u8, rest[id_end..], " \t");
        if (after.len == 0) {
            const idx = try self.getOrCreateState(ref.id);
            if (ref.css) |css| try self.states.items[idx].css.append(self.arena, css);
            return;
        }
        if (mem.startsWith(u8, after, "<<") or mem.startsWith(u8, after, "[[")) {
            const close_tok: []const u8 = if (mem.startsWith(u8, after, "[[")) "]]" else ">>";
            const open_len: usize = 2;
            const close = mem.find(u8, after[open_len..], close_tok) orelse
                return error.SyntaxError;
            const kind_text = after[open_len .. open_len + close];
            const idx = try self.getOrCreateState(ref.id);
            if (std.ascii.eqlIgnoreCase(kind_text, "choice")) {
                self.states.items[idx].kind = .choice;
            } else if (std.ascii.eqlIgnoreCase(kind_text, "fork")) {
                self.states.items[idx].kind = .fork;
            } else if (std.ascii.eqlIgnoreCase(kind_text, "join")) {
                self.states.items[idx].kind = .join;
            }
            if (ref.css) |css| try self.states.items[idx].css.append(self.arena, css);
            return;
        }
        if (after[0] == '{') {
            const idx = try self.getOrCreateState(ref.id);
            if (ref.css) |css| try self.states.items[idx].css.append(self.arena, css);
            try self.openComposite(idx);
            return;
        }
        after = mem.trim(u8, after, " \t");
        const idx = try self.getOrCreateState(ref.id);
        if (ref.css) |css| try self.states.items[idx].css.append(self.arena, css);
    }

    fn openComposite(self: *Parser, state_idx: u32) !void {
        var scope_idx = self.states.items[state_idx].scope;
        if (scope_idx == null) {
            const new_idx: u32 = @intCast(self.scopes.items.len);
            var regions: std.ArrayList(DraftRegion) = .empty;
            try regions.append(self.arena, .{});
            try self.scopes.append(self.arena, .{
                .parent_state = state_idx,
                .parent_scope = self.currentScope(),
                .regions = regions,
            });
            self.states.items[state_idx].scope = new_idx;
            self.states.items[state_idx].kind = .composite;
            scope_idx = new_idx;
        } else {
            self.states.items[state_idx].kind = .composite;
        }
        try self.frames.append(self.arena, .{ .scope_idx = scope_idx.?, .region_idx = 0 });
    }

    fn parseTransition(self: *Parser, trimmed: []const u8) !void {
        const arrow = mem.find(u8, trimmed, "-->") orelse return;
        const left_text = mem.trim(u8, trimmed[0..arrow], " \t");
        const right_text = mem.trim(u8, trimmed[arrow + 3 ..], " \t");
        if (left_text.len == 0 or right_text.len == 0) return error.SyntaxError;
        const left_ref = splitStateRef(left_text);
        const right_ref = parseRightStateRef(right_text);
        if (left_ref.id.len == 0 or right_ref.id.len == 0) return error.SyntaxError;
        const from_idx = if (mem.eql(u8, left_ref.id, "[*]"))
            try self.createPseudo(.start)
        else
            try self.getOrCreateState(left_ref.id);
        const to_idx = if (mem.eql(u8, right_ref.id, "[*]"))
            try self.createPseudo(.end)
        else
            try self.getOrCreateState(right_ref.id);
        if (left_ref.css) |css| try self.states.items[from_idx].css.append(self.arena, css);
        if (right_ref.css) |css| try self.states.items[to_idx].css.append(self.arena, css);
        const scope_idx = self.currentScope();
        const region_idx = self.currentRegion();
        try self.scopes.items[scope_idx].regions.items[region_idx].transitions.append(
            self.arena,
            .{ .from = from_idx, .to = to_idx, .label = right_ref.label },
        );
    }

    fn createPseudo(self: *Parser, kind: StateKind) !u32 {
        const idx: u32 = @intCast(self.states.items.len);
        const parent = self.currentParent();
        try self.states.append(self.arena, .{
            .id = "[*]",
            .label = "[*]",
            .kind = kind,
            .parent = parent,
        });
        const scope_idx = self.currentScope();
        const region_idx = self.currentRegion();
        try self.scopes.items[scope_idx].regions.items[region_idx].states.append(
            self.arena,
            idx,
        );
        return idx;
    }

    fn getOrCreateState(self: *Parser, id: []const u8) !u32 {
        const scope_idx = self.currentScope();
        const region_idx = self.currentRegion();
        for (self.scopes.items[scope_idx].regions.items[region_idx].states.items) |idx| {
            if (mem.eql(u8, self.states.items[idx].id, id)) return idx;
        }
        const idx: u32 = @intCast(self.states.items.len);
        const parent = self.currentParent();
        try self.states.append(self.arena, .{
            .id = id,
            .label = id,
            .parent = parent,
        });
        try self.scopes.items[scope_idx].regions.items[region_idx].states.append(
            self.arena,
            idx,
        );
        return idx;
    }

    fn parseNote(self: *Parser, lines: []const []const u8, i: *usize, trimmed: []const u8) !void {
        const rest = mem.trim(u8, trimmed["note".len..], " \t");
        if (rest.len == 0) return;
        if (rest[0] == '"') {
            const close = mem.findScalarPos(u8, rest, 1, '"') orelse return;
            const text = mem.trim(u8, rest[1..close], " \t");
            const ref = splitStateRef(text);
            _ = ref;
            try self.appendNote(null, .right, text);
            return;
        }
        var side: Side = .right;
        var after: []const u8 = undefined;
        if (mem.startsWith(u8, rest, "left of")) {
            side = .left;
            after = mem.trim(u8, rest["left of".len..], " \t");
        } else if (mem.startsWith(u8, rest, "right of")) {
            side = .right;
            after = mem.trim(u8, rest["right of".len..], " \t");
        } else {
            return;
        }
        const id_end = tokenEnd(after, 0);
        if (id_end == 0) return;
        const id = after[0..id_end];
        const remainder = mem.trim(u8, after[id_end..], " \t");
        const target = try self.getOrCreateState(id);
        if (remainder.len > 0 and remainder[0] == ':') {
            const text = mem.trim(u8, remainder[1..], " \t");
            try self.appendNote(target, side, text);
            return;
        }
        var buffer: std.ArrayList(u8) = .empty;
        var j = i.* + 1;
        while (j < lines.len) : (j += 1) {
            const raw = mem.trim(u8, lines[j], " \t\r");
            if (mem.eql(u8, raw, "end note") or mem.startsWith(u8, raw, "end note ")) {
                i.* = j;
                break;
            }
            if (raw.len > 0) {
                if (buffer.items.len > 0) try buffer.append(self.arena, '\n');
                try buffer.appendSlice(self.arena, raw);
            }
        }
        try self.appendNote(target, side, buffer.items);
    }

    fn appendNote(self: *Parser, target: ?u32, side: Side, text: []const u8) !void {
        const scope_idx = self.currentScope();
        const region_idx = self.currentRegion();
        try self.scopes.items[scope_idx].regions.items[region_idx].notes.append(
            self.arena,
            .{ .target = target, .side = side, .text = text },
        );
    }

    fn finish(self: *Parser) !Model {
        for (self.pending_css.items) |pending| {
            for (self.states.items) |*state| {
                if (mem.eql(u8, state.id, pending.id)) {
                    try state.css.append(self.arena, pending.class_name);
                }
            }
        }
        for (self.pending_styles.items) |pending| {
            for (self.states.items) |*state| {
                if (mem.eql(u8, state.id, pending.id)) {
                    try state.styles.append(self.arena, pending.raw);
                }
            }
        }
        const states = try self.arena.alloc(StateInfo, self.states.items.len);
        for (self.states.items, 0..) |*draft, i| {
            states[i] = .{
                .id = draft.id,
                .label = draft.label,
                .kind = draft.kind,
                .parent = draft.parent,
                .scope = draft.scope,
                .css = try draft.css.toOwnedSlice(self.arena),
                .styles = try draft.styles.toOwnedSlice(self.arena),
            };
        }
        const scopes = try self.arena.alloc(Scope, self.scopes.items.len);
        for (scopes, 0..) |*slot, i| {
            const draft = &self.scopes.items[i];
            const regions = try self.arena.alloc(Region, draft.regions.items.len);
            for (draft.regions.items, 0..) |*draft_region, ri| {
                regions[ri] = .{
                    .states = try draft_region.states.toOwnedSlice(self.arena),
                    .transitions = try draft_region.transitions.toOwnedSlice(self.arena),
                    .notes = try draft_region.notes.toOwnedSlice(self.arena),
                };
            }
            var direction: Direction = .TB;
            if (draft.own_direction) |own| {
                direction = own;
            } else if (draft.parent_scope) |parent| {
                direction = scopes[parent].direction;
            }
            slot.* = .{
                .parent_state = draft.parent_state,
                .direction = direction,
                .regions = regions,
            };
        }
        return .{
            .states = states,
            .scopes = scopes,
            .class_defs = try self.class_defs.toOwnedSlice(self.arena),
            .title = self.title,
            .desc = self.desc,
        };
    }
};

fn wordBoundary(line: []const u8, keyword: []const u8) bool {
    if (!mem.startsWith(u8, line, keyword)) return false;
    if (line.len == keyword.len) return true;
    return std.ascii.isWhitespace(line[keyword.len]);
}

fn wordStarts(line: []const u8, keyword: []const u8) bool {
    if (!mem.startsWith(u8, line, keyword)) return false;
    if (line.len == keyword.len) return true;
    const next = line[keyword.len];
    return std.ascii.isWhitespace(next);
}

fn startsWithWord(line: []const u8, keyword: []const u8) bool {
    return wordStarts(line, keyword);
}

fn tokenEnd(text: []const u8, start: usize) usize {
    var pos = start;
    while (pos < text.len) : (pos += 1) {
        const ch = text[pos];
        if (std.ascii.isWhitespace(ch) or ch == ':' or ch == '{' or ch == '}') break;
    }
    return pos - start;
}

const StateRef = struct {
    id: []const u8,
    css: ?[]const u8 = null,
    label: ?[]const u8 = null,
};

fn splitStateRef(text: []const u8) StateRef {
    var end = text.len;
    var css: ?[]const u8 = null;
    if (mem.find(u8, text, ":::")) |pos| {
        end = pos;
        const start = pos + 3;
        var cend = start;
        while (cend < text.len and !std.ascii.isWhitespace(text[cend]) and
            text[cend] != ':')
        {
            cend += 1;
        }
        if (cend > start) css = text[start..cend];
    }
    const id = mem.trim(u8, text[0..end], " \t");
    return .{ .id = id, .css = css };
}

fn parseRightStateRef(text: []const u8) StateRef {
    var pos: usize = 0;
    while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
    const start = pos;
    while (pos < text.len) : (pos += 1) {
        if (mem.startsWith(u8, text[pos..], ":::")) break;
        const ch = text[pos];
        if (std.ascii.isWhitespace(ch) or ch == ':') break;
    }
    const id = text[start..pos];
    var css: ?[]const u8 = null;
    if (mem.startsWith(u8, text[pos..], ":::")) {
        pos += 3;
        const cstart = pos;
        while (pos < text.len and !std.ascii.isWhitespace(text[pos]) and text[pos] != ':') {
            pos += 1;
        }
        if (pos > cstart) css = text[cstart..pos];
    }
    while (pos < text.len and std.ascii.isWhitespace(text[pos])) pos += 1;
    var label: ?[]const u8 = null;
    if (pos < text.len and text[pos] == ':') {
        const value = mem.trim(u8, text[pos + 1 ..], " \t");
        if (value.len > 0) label = value;
    }
    return .{ .id = id, .css = css, .label = label };
}

fn findStatementColon(line: []const u8) ?usize {
    var i: usize = 0;
    while (i < line.len) {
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

fn firstWhitespace(text: []const u8) ?usize {
    for (text, 0..) |ch, i| {
        if (std.ascii.isWhitespace(ch)) return i;
    }
    return null;
}

fn stripInlineComment(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i + 1 < line.len) : (i += 1) {
        if (line[i] == '"') {
            const close = mem.findScalarPos(u8, line, i + 1, '"') orelse return line;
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

/// Parse preprocessed state diagram text into a model owned by `arena`.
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

fn appendTranslated(canvas: *Canvas, items: []const scene.Item, dx: f32, dy: f32) !void {
    for (items) |item| {
        try canvas.addItem(try translateItem(canvas.arena, item, dx, dy));
    }
}

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------

const label_size: f32 = 16;
const label_row: f32 = 22;
const state_pad_y: f32 = 9;
const edge_label_size: f32 = 14;
const edge_label_pad_x: f32 = 6;
const edge_label_pad_y: f32 = 3;
const edge_label_gap: f32 = 8;
/// The built-in advance table is Arial, but the SVG asks for Trebuchet or a
/// fallback sans such as DejaVu, which runs about 10% wider. Size text
/// backgrounds against the wider face so fallback glyphs stay inside them.
const text_fallback_scale: f32 = 1.10;
const parallel_offset: f32 = 22;
const port_margin: f32 = 3;
const note_text_size: f32 = 14;
const note_row: f32 = 20;
const note_pad_x: f32 = 8;
const note_pad_y: f32 = 6;
const note_node_gap: f32 = 30;
const composite_title_size: f32 = 16;
const composite_title_row: f32 = 24;
const composite_pad_x: f32 = 16;
const composite_pad_top: f32 = 8;
const composite_pad_bottom: f32 = 14;
const arrow_len: f32 = 10;
const arrow_half: f32 = 5.5;
const arrow_notch: f32 = 5;
const dotted_dash = [_]f32{ 5, 5 };
const note_dash = [_]f32{5};
const max_depth: u32 = 32;

const LayoutError = error{
    OutOfMemory,
    NestingTooDeep,
    SyntaxError,
    InvalidEdgeIndex,
    InvalidNodeSize,
    InvalidOptions,
    InvalidGeometry,
    GraphTooLarge,
};

const CompositeLayout = struct {
    w: f32,
    h: f32,
    items: []const scene.Item,
};

const LayoutCtx = struct {
    arena: Allocator,
    m: *const Model,
    th: Theme,
    measurer: text_mod.TextMeasurer,
    styles: []Style,
    composite_cache: []?CompositeLayout,
};

fn paintFor(th: Theme, style: Style, default_fill: Color) scene.Paint {
    return .{
        .fill = if (style.fill_none) null else (style.fill orelse default_fill),
        .stroke = if (style.stroke_none) null else (style.stroke orelse th.primary_border),
        .stroke_width = style.stroke_width orelse th.stroke_width,
        .dash = style.dash orelse &.{},
    };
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

const LabelBox = struct {
    lines: []const []const u8,
    w: f32,
    h: f32,
};

fn measureLabelBox(
    arena: Allocator,
    measurer: text_mod.TextMeasurer,
    text: []const u8,
    size: f32,
    row: f32,
    pad: f32,
    min_w: f32,
) !LabelBox {
    const lines = try splitLabelLines(arena, text);
    var max_w: f32 = 0;
    for (lines) |line| max_w = @max(max_w, measurer.width(line, size, .{}));
    const line_count = @max(lines.len, 1);
    const w = @max(max_w + 2 * pad, min_w);
    const h = @as(f32, @floatFromInt(line_count)) * row + 2 * pad;
    return .{ .lines = lines, .w = w, .h = h };
}

fn normalStateSize(
    ctx: *LayoutCtx,
    state: StateInfo,
) !struct { w: f32, h: f32 } {
    const box = try measureLabelBox(
        ctx.arena,
        ctx.measurer,
        state.label,
        label_size,
        label_row,
        state_pad_y,
        56,
    );
    return .{ .w = @max(box.w, 56), .h = @max(box.h, 40) };
}

fn stateSize(
    ctx: *LayoutCtx,
    state_idx: u32,
    direction: Direction,
    depth: u32,
) LayoutError!graph.Size {
    const state = ctx.m.states[state_idx];
    return switch (state.kind) {
        .normal => blk: {
            const size = try normalStateSize(ctx, state);
            break :blk .{ .w = size.w, .h = size.h };
        },
        .composite => blk: {
            const inner = try layoutComposite(ctx, state_idx, depth + 1);
            break :blk .{ .w = inner.w, .h = inner.h };
        },
        .start => .{ .w = 16, .h = 16 },
        .end => .{ .w = 18, .h = 18 },
        .choice => .{ .w = 36, .h = 36 },
        .fork, .join => blk: {
            const horizontal = direction == .LR or direction == .RL;
            break :blk if (horizontal) .{ .w = 8, .h = 64 } else .{ .w = 64, .h = 8 };
        },
    };
}

fn layoutComposite(
    ctx: *LayoutCtx,
    state_idx: u32,
    depth: u32,
) LayoutError!CompositeLayout {
    if (ctx.composite_cache[state_idx]) |cached| return cached;
    if (depth > max_depth) return error.NestingTooDeep;
    const state = ctx.m.states[state_idx];
    const scope_idx = state.scope orelse return error.SyntaxError;
    const inner = try layoutScope(ctx, scope_idx, depth);
    const style = ctx.styles[state_idx];
    const title = try measureLabelBox(
        ctx.arena,
        ctx.measurer,
        state.label,
        composite_title_size,
        composite_title_row,
        0,
        0,
    );
    const title_w = title.w;
    const title_h: f32 = @max(
        @as(f32, @floatFromInt(@max(title.lines.len, 1))) * composite_title_row,
        composite_title_row,
    );
    const box_w = @max(
        @max(inner.w + 2 * composite_pad_x, title_w + 2 * composite_pad_x),
        90,
    );
    const box_h = composite_pad_top + title_h + inner.h + composite_pad_bottom;
    var canvas: Canvas = .{ .arena = ctx.arena, .measurer = ctx.measurer };
    const box_rect: Rect = .{ .x = 0, .y = 0, .w = box_w, .h = box_h };
    try canvas.addRect(
        box_rect,
        ctx.th.radius,
        paintFor(ctx.th, style, ctx.th.background),
    );
    const title_color = style.text_color orelse ctx.th.primary_text;
    for (title.lines, 0..) |line, i| {
        const index: f32 = @floatFromInt(i);
        try canvas.addText(.{
            .pos = .{
                .x = composite_pad_x,
                .y = composite_pad_top + (index + 0.5) * composite_title_row,
            },
            .text = line,
            .size = composite_title_size,
            .anchor = .start,
            .baseline = .middle,
            .weight = if (style.bold) .bold else .normal,
            .color = title_color,
        });
    }
    if (inner.items.len > 0) {
        const dx = composite_pad_x + (box_w - 2 * composite_pad_x - inner.w) * 0.5;
        const dy = composite_pad_top + title_h;
        try appendTranslated(&canvas, inner.items, dx, dy);
    }
    const layout_now = try canvas.normalize();
    const result: CompositeLayout = .{
        .w = layout_now.w,
        .h = layout_now.h,
        .items = layout_now.items,
    };
    ctx.composite_cache[state_idx] = result;
    return result;
}

fn layoutScope(ctx: *LayoutCtx, scope_idx: u32, depth: u32) LayoutError!Layout {
    const scope = ctx.m.scopes[scope_idx];
    if (scope.regions.len == 0) return .{ .items = &.{}, .w = 0, .h = 0 };
    if (scope.regions.len == 1) {
        return layoutRegion(ctx, scope, 0, depth);
    }
    var region_layouts = try ctx.arena.alloc(Layout, scope.regions.len);
    var total_w: f32 = 0;
    for (scope.regions, 0..) |_, ri| {
        region_layouts[ri] = try layoutRegion(ctx, scope, ri, depth);
        total_w = @max(total_w, region_layouts[ri].w);
    }
    var canvas: Canvas = .{ .arena = ctx.arena, .measurer = ctx.measurer };
    var y_cursor: f32 = 0;
    const gap: f32 = 16;
    const divider_x0: f32 = 12;
    const divider_x1: f32 = @max(total_w - 12, divider_x0 + 1);
    for (region_layouts, 0..) |region, ri| {
        const dx = (total_w - region.w) * 0.5;
        try appendTranslated(&canvas, region.items, dx, y_cursor);
        y_cursor += region.h;
        if (ri + 1 < region_layouts.len) {
            const dy = y_cursor + gap * 0.5;
            try canvas.addLine(
                .{ .x = divider_x0, .y = dy },
                .{ .x = divider_x1, .y = dy },
                .{
                    .stroke = ctx.th.primary_border,
                    .stroke_width = ctx.th.stroke_width,
                    .dash = &dotted_dash,
                },
            );
            y_cursor += gap;
        }
    }
    return canvas.normalize();
}

const PlannedTransition = struct {
    tr: Transition,
    from_i: u32,
    to_i: u32,
    count: u32 = 1,
    ordinal: u32 = 0,
};

fn transitionPairKey(a: u32, b: u32) u64 {
    const lo: u32 = @min(a, b);
    const hi: u32 = @max(a, b);
    return (@as(u64, lo) << 32) | hi;
}

/// Filter transitions to the nodes present in this region and record how many
/// transitions share each unordered endpoint pair, plus this edge's ordinal in
/// that group. Reciprocal and parallel edges get distinct routes and label
/// sides from this.
fn planTransitions(
    ctx: *LayoutCtx,
    region: Region,
    local_index: []const u32,
    no_index: u32,
) LayoutError![]PlannedTransition {
    var planned: std.ArrayList(PlannedTransition) = .empty;
    for (region.transitions) |tr| {
        const from_i = local_index[tr.from];
        const to_i = local_index[tr.to];
        if (from_i == no_index or to_i == no_index) continue;
        try planned.append(ctx.arena, .{ .tr = tr, .from_i = from_i, .to_i = to_i });
    }
    const items = planned.items;
    var counts: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    for (items) |item| {
        const entry = try counts.getOrPut(ctx.arena, transitionPairKey(item.from_i, item.to_i));
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += 1;
    }
    var seen: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    for (items) |*item| {
        const key = transitionPairKey(item.from_i, item.to_i);
        item.count = counts.get(key) orelse 1;
        const entry = try seen.getOrPut(ctx.arena, key);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        item.ordinal = entry.value_ptr.*;
        entry.value_ptr.* += 1;
    }
    return planned.toOwnedSlice(ctx.arena);
}

fn layoutRegion(
    ctx: *LayoutCtx,
    scope: Scope,
    region_idx: usize,
    depth: u32,
) LayoutError!Layout {
    const region = scope.regions[region_idx];
    const states = region.states;
    const nodes = try ctx.arena.alloc(graph.NodeInput, states.len);
    for (states, 0..) |state_idx, i| {
        const size = try stateSize(ctx, state_idx, scope.direction, depth);
        nodes[i] = .{ .size = size };
    }
    const no_index = math.maxInt(u32);
    const local_index = try ctx.arena.alloc(u32, ctx.m.states.len);
    @memset(local_index, no_index);
    for (states, 0..) |state_idx, i| local_index[state_idx] = @intCast(i);
    const planned = try planTransitions(ctx, region, local_index, no_index);
    const edges = try ctx.arena.alloc(graph.EdgeInput, planned.len);
    for (planned, 0..) |item, i| {
        edges[i] = .{ .from = item.from_i, .to = item.to_i, .min_len = 1 };
    }
    const result = try graph.layout(ctx.arena, nodes, edges, .{
        .direction = scope.direction,
        .node_spacing = if (depth == 0)
            ctx.th.node_spacing
        else
            @max(ctx.th.node_spacing * 0.6, 24),
        .rank_spacing = if (depth == 0)
            ctx.th.rank_spacing
        else
            @max(ctx.th.rank_spacing * 0.6, 24),
    });
    var canvas: Canvas = .{ .arena = ctx.arena, .measurer = ctx.measurer };
    for (states, 0..) |state_idx, i| {
        const placement = result.nodes[i];
        try drawStateNode(ctx, &canvas, state_idx, placement);
    }
    for (planned, 0..) |item, ti| {
        const route = if (ti < result.routes.len) result.routes[ti] else continue;
        try drawTransition(
            ctx,
            &canvas,
            item,
            route.points,
            result.nodes[item.from_i],
            result.nodes[item.to_i],
        );
    }
    try drawRegionNotes(ctx, &canvas, region, result, local_index, no_index, depth);
    return canvas.normalize();
}

fn drawStateNode(
    ctx: *LayoutCtx,
    canvas: *Canvas,
    state_idx: u32,
    place: graph.NodePlacement,
) !void {
    const state = ctx.m.states[state_idx];
    const style = ctx.styles[state_idx];
    const rect: Rect = .{ .x = place.x, .y = place.y, .w = place.w, .h = place.h };
    switch (state.kind) {
        .normal => {
            try canvas.addRect(
                rect,
                ctx.th.radius,
                paintFor(ctx.th, style, ctx.th.primary_color),
            );
            const box = try measureLabelBox(
                ctx.arena,
                ctx.measurer,
                state.label,
                label_size,
                label_row,
                state_pad_y,
                56,
            );
            const color = style.text_color orelse ctx.th.primary_text;
            const center_x = rect.x + rect.w * 0.5;
            const total_h: f32 = @as(f32, @floatFromInt(box.lines.len)) * label_row;
            const start_y = rect.y + (rect.h - total_h) * 0.5;
            for (box.lines, 0..) |line, i| {
                const index: f32 = @floatFromInt(i);
                try canvas.addText(.{
                    .pos = .{
                        .x = center_x,
                        .y = start_y + (index + 0.5) * label_row,
                    },
                    .text = line,
                    .size = label_size,
                    .anchor = .middle,
                    .baseline = .middle,
                    .weight = if (style.bold) .bold else .normal,
                    .color = color,
                });
            }
        },
        .composite => {
            if (ctx.composite_cache[state_idx]) |cached| {
                try appendTranslated(canvas, cached.items, place.x, place.y);
            }
        },
        .start => {
            const fill = if (style.fill_none)
                null
            else
                (style.fill orelse ctx.th.state_start);
            try canvas.addEllipse(rect, .{
                .fill = fill,
                .stroke = if (style.stroke_none) null else (style.stroke orelse fill),
                .stroke_width = style.stroke_width orelse ctx.th.stroke_width,
            });
        },
        .end => {
            const color = style.stroke orelse ctx.th.state_end;
            try canvas.addEllipse(rect, .{
                .fill = null,
                .stroke = color,
                .stroke_width = 2,
            });
            const cx = rect.x + rect.w * 0.5;
            const cy = rect.y + rect.h * 0.5;
            const inner: Rect = .{ .x = cx - 4, .y = cy - 4, .w = 8, .h = 8 };
            try canvas.addEllipse(inner, .{ .fill = color });
        },
        .choice => {
            const cx = rect.x + rect.w * 0.5;
            const cy = rect.y + rect.h * 0.5;
            const ops = try ctx.arena.alloc(scene.PathOp, 5);
            ops[0] = .{ .move_to = .{ .x = cx, .y = rect.y } };
            ops[1] = .{ .line_to = .{ .x = rect.x + rect.w, .y = cy } };
            ops[2] = .{ .line_to = .{ .x = cx, .y = rect.y + rect.h } };
            ops[3] = .{ .line_to = .{ .x = rect.x, .y = cy } };
            ops[4] = .close;
            try canvas.addPath(
                ops,
                paintFor(ctx.th, style, ctx.th.primary_color),
            );
        },
        .fork, .join => {
            const fill = if (style.fill_none)
                null
            else
                (style.fill orelse ctx.th.line_color);
            try canvas.addRect(rect, 2, .{
                .fill = fill,
                .stroke = if (style.stroke_none) null else style.stroke,
                .stroke_width = style.stroke_width orelse 1,
            });
        },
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

fn routeToScenePoints(arena: Allocator, source_points: []const graph.Point) ![]Point {
    const out = try arena.alloc(Point, source_points.len);
    for (source_points, 0..) |p, i| out[i] = .{ .x = p.x, .y = p.y };
    return out;
}

fn selfLoopPoints(arena: Allocator, r: graph.NodePlacement, ordinal: u32) ![]const Point {
    const extra: f32 = @as(f32, @floatFromInt(ordinal)) * 16;
    const pts = try arena.alloc(Point, 5);
    const cy = r.y + r.h * 0.3;
    pts[0] = .{ .x = r.x + r.w, .y = cy };
    pts[1] = .{ .x = r.x + r.w + 22 + extra, .y = cy };
    pts[2] = .{ .x = r.x + r.w + 22 + extra, .y = r.y - 22 - extra };
    pts[3] = .{ .x = r.x + r.w * 0.55, .y = r.y - 22 - extra };
    pts[4] = .{ .x = r.x + r.w * 0.55, .y = r.y };
    return pts;
}

fn trimEnd(arena: Allocator, points: []const Point, extent: f32) ![]const Point {
    if (points.len < 2) return points;
    const out = try arena.dupe(Point, points);
    const last = out.len - 1;
    const dx = out[last].x - out[last - 1].x;
    const dy = out[last].y - out[last - 1].y;
    const len = @sqrt(dx * dx + dy * dy);
    if (len > 1e-6) {
        const amount = @min(extent, len * 0.45);
        out[last] = addVec(out[last], unitVec(out[last], out[last - 1]), amount);
    }
    return out;
}

fn smoothOps(arena: Allocator, points: []const Point) ![]scene.PathOp {
    if (points.len == 1) {
        const ops = try arena.alloc(scene.PathOp, 2);
        ops[0] = .{ .move_to = points[0] };
        ops[1] = .{ .line_to = .{ .x = points[0].x + 1, .y = points[0].y } };
        return ops;
    }
    if (points.len == 2) {
        const ops = try arena.alloc(scene.PathOp, 2);
        ops[0] = .{ .move_to = points[0] };
        ops[1] = .{ .line_to = points[1] };
        return ops;
    }
    var list: std.ArrayList(scene.PathOp) = .empty;
    try list.append(arena, .{ .move_to = points[0] });
    for (1..points.len - 1) |i| {
        const next = if (i + 1 < points.len) points[i + 1] else points[i];
        const mid: Point = .{
            .x = (points[i].x + next.x) * 0.5,
            .y = (points[i].y + next.y) * 0.5,
        };
        try list.append(arena, .{ .quad_to = .{ .ctrl = points[i], .to = mid } });
    }
    try list.append(arena, .{ .line_to = points[points.len - 1] });
    return list.toOwnedSlice(arena);
}

fn drawArrowhead(canvas: *Canvas, th: Theme, tip: Point, away: Point) !void {
    const perp = perpVec(away);
    const barb_base = addVec(tip, away, arrow_len);
    const barb1 = addVec(barb_base, perp, arrow_half);
    const notch = addVec(tip, away, arrow_notch);
    const barb2 = addVec(barb_base, perp, -arrow_half);
    const ops = try canvas.arena.alloc(scene.PathOp, 5);
    ops[0] = .{ .move_to = tip };
    ops[1] = .{ .line_to = barb1 };
    ops[2] = .{ .line_to = notch };
    ops[3] = .{ .line_to = barb2 };
    ops[4] = .close;
    try canvas.addPath(ops, .{
        .fill = th.line_color,
        .stroke = th.line_color,
        .stroke_width = 0.75,
        .line_join = .miter,
    });
}

const PolylineSample = struct { point: Point, dir: Point };

const LabelMetrics = struct {
    lines: []const []const u8,
    w: f32,
    h: f32,
};

fn pointDistance(a: Point, b: Point) f32 {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    return @sqrt(dx * dx + dy * dy);
}

fn samplePolylineMidpoint(points: []const Point) PolylineSample {
    if (points.len == 0) {
        return .{ .point = .{ .x = 0, .y = 0 }, .dir = .{ .x = 1, .y = 0 } };
    }
    if (points.len == 1) {
        return .{ .point = points[0], .dir = .{ .x = 1, .y = 0 } };
    }
    var total: f32 = 0;
    for (0..points.len - 1) |i| total += pointDistance(points[i], points[i + 1]);
    if (total <= 1e-6) {
        const last = points.len - 1;
        return .{ .point = points[0], .dir = unitVec(points[0], points[last]) };
    }
    var remaining = total * 0.5;
    for (0..points.len - 1) |i| {
        const a = points[i];
        const b = points[i + 1];
        const seg = pointDistance(a, b);
        if (seg <= 1e-6) continue;
        if (remaining <= seg) {
            const t = remaining / seg;
            return .{
                .point = .{ .x = a.x + (b.x - a.x) * t, .y = a.y + (b.y - a.y) * t },
                .dir = unitVec(a, b),
            };
        }
        remaining -= seg;
    }
    const last = points.len - 1;
    return .{ .point = points[last], .dir = unitVec(points[last - 1], points[last]) };
}

fn measureEdgeLabel(ctx: *LayoutCtx, label: []const u8) !?LabelMetrics {
    const lines = try splitLabelLines(ctx.arena, label);
    if (lines.len == 0) return null;
    var max_w: f32 = 0;
    for (lines) |line| {
        max_w = @max(max_w, ctx.measurer.width(line, edge_label_size, .{}));
    }
    const line_h = edge_label_size * 1.45;
    const total_h: f32 = @as(f32, @floatFromInt(lines.len)) * line_h;
    const safe_w = max_w * text_fallback_scale;
    return .{
        .lines = lines,
        .w = safe_w + 2 * edge_label_pad_x,
        .h = total_h + 2 * edge_label_pad_y,
    };
}

fn drawEdgeLabel(
    ctx: *LayoutCtx,
    canvas: *Canvas,
    box: LabelMetrics,
    center: Point,
) !void {
    const bg: Rect = .{
        .x = center.x - box.w * 0.5,
        .y = center.y - box.h * 0.5,
        .w = box.w,
        .h = box.h,
    };
    try canvas.addRect(bg, 2, .{ .fill = ctx.th.primary_color });
    const line_h = edge_label_size * 1.45;
    const total_h = box.h - 2 * edge_label_pad_y;
    const top = center.y - total_h * 0.5;
    for (box.lines, 0..) |line, i| {
        const index: f32 = @floatFromInt(i);
        try canvas.addText(.{
            .pos = .{ .x = center.x, .y = top + (index + 0.5) * line_h },
            .text = line,
            .size = edge_label_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = ctx.th.text_color,
        });
    }
}

fn labelSupport(box: LabelMetrics, normal: Point) f32 {
    return @abs(normal.x) * box.w * 0.5 + @abs(normal.y) * box.h * 0.5 +
        edge_label_gap;
}

fn labelNormal(dir: Point, side: f32) Point {
    return .{ .x = -dir.y * side, .y = dir.x * side };
}

/// Side for a single labelled edge: near-vertical edges put the pill on the
/// left, and diagonal edges use the outward side of their branch.
fn labelSideForDir(dir: Point) f32 {
    const abs_x = @abs(dir.x);
    const abs_y = @abs(dir.y);
    if (abs_x <= abs_y * 0.35) return 1;
    return if (dir.x > 0) -1 else 1;
}

fn emitEdgeLabelAt(
    ctx: *LayoutCtx,
    canvas: *Canvas,
    label: ?[]const u8,
    anchor: Point,
    normal: Point,
) !void {
    const raw = label orelse return;
    const box = (try measureEdgeLabel(ctx, raw)) orelse return;
    const support = labelSupport(box, normal);
    const center: Point = .{
        .x = anchor.x + normal.x * support,
        .y = anchor.y + normal.y * support,
    };
    try drawEdgeLabel(ctx, canvas, box, center);
}

fn placementRect(place: graph.NodePlacement) Rect {
    return .{ .x = place.x, .y = place.y, .w = place.w, .h = place.h };
}

fn placementCenter(place: graph.NodePlacement) Point {
    return .{ .x = place.x + place.w * 0.5, .y = place.y + place.h * 0.5 };
}

fn clampToRange(value: f32, min: f32, max: f32) f32 {
    return @min(@max(value, min), max);
}

fn parallelRoom(
    from_rect: Rect,
    to_rect: Rect,
    vertical: bool,
) f32 {
    const cross_from = if (vertical) from_rect.w else from_rect.h;
    const cross_to = if (vertical) to_rect.w else to_rect.h;
    const room_from = @max(cross_from * 0.5 - port_margin, 0);
    const room_to = @max(cross_to * 0.5 - port_margin, 0);
    return @min(room_from, room_to);
}

fn parallelStraightPoints(
    from_rect: Rect,
    to_rect: Rect,
    from_center: Point,
    to_center: Point,
    vertical: bool,
    shift: f32,
) [2]Point {
    if (vertical) {
        const margin = port_margin;
        const lo0 = from_rect.x + @min(margin, from_rect.w * 0.5);
        const hi0 = from_rect.x + from_rect.w - @min(margin, from_rect.w * 0.5);
        const lo1 = to_rect.x + @min(margin, to_rect.w * 0.5);
        const hi1 = to_rect.x + to_rect.w - @min(margin, to_rect.w * 0.5);
        const x0 = clampToRange(from_center.x + shift, lo0, hi0);
        const x1 = clampToRange(to_center.x + shift, lo1, hi1);
        const down = to_center.y >= from_center.y;
        const y0 = if (down) from_rect.y + from_rect.h else from_rect.y;
        const y1 = if (down) to_rect.y else to_rect.y + to_rect.h;
        return .{ .{ .x = x0, .y = y0 }, .{ .x = x1, .y = y1 } };
    }
    const margin = port_margin;
    const lo0 = from_rect.y + @min(margin, from_rect.h * 0.5);
    const hi0 = from_rect.y + from_rect.h - @min(margin, from_rect.h * 0.5);
    const lo1 = to_rect.y + @min(margin, to_rect.h * 0.5);
    const hi1 = to_rect.y + to_rect.h - @min(margin, to_rect.h * 0.5);
    const y0 = clampToRange(from_center.y + shift, lo0, hi0);
    const y1 = clampToRange(to_center.y + shift, lo1, hi1);
    const right = to_center.x >= from_center.x;
    const x0 = if (right) from_rect.x + from_rect.w else from_rect.x;
    const x1 = if (right) to_rect.x else to_rect.x + to_rect.w;
    return .{ .{ .x = x0, .y = y0 }, .{ .x = x1, .y = y1 } };
}

/// Perpendicular to the route, oriented so positive `side` shifts right in a
/// vertical layout and down in a horizontal layout.
fn routeNormal(axis: Point, vertical: bool) Point {
    const n = perpVec(axis);
    if (vertical) {
        return if (n.x < 0) .{ .x = -n.x, .y = -n.y } else n;
    }
    return if (n.y < 0) .{ .x = -n.x, .y = -n.y } else n;
}

fn drawParallelTransition(
    ctx: *LayoutCtx,
    canvas: *Canvas,
    tr: Transition,
    from_place: graph.NodePlacement,
    to_place: graph.NodePlacement,
    side: f32,
    magnitude: f32,
) !void {
    const from_rect = placementRect(from_place);
    const to_rect = placementRect(to_place);
    const from_center = placementCenter(from_place);
    const to_center = placementCenter(to_place);
    const axis = unitVec(from_center, to_center);
    const vertical = @abs(axis.y) >= @abs(axis.x);
    const normal = routeNormal(axis, vertical);
    const room = parallelRoom(from_rect, to_rect, vertical);
    const desired = parallel_offset * magnitude;
    var ops: []const scene.PathOp = undefined;
    var label_anchor: Point = undefined;
    var label_normal: Point = undefined;
    if (magnitude <= 1 and room >= 4) {
        const shift = side * @min(desired, room);
        const pts = parallelStraightPoints(
            from_rect,
            to_rect,
            from_center,
            to_center,
            vertical,
            shift,
        );
        const trimmed = try trimEnd(ctx.arena, &pts, arrow_len);
        ops = try smoothOps(ctx.arena, trimmed);
        label_anchor = .{ .x = (pts[0].x + pts[1].x) * 0.5, .y = (pts[0].y + pts[1].y) * 0.5 };
        label_normal = .{ .x = normal.x * side, .y = normal.y * side };
        try drawTransitionStroke(ctx, canvas, ops);
        try drawArrowhead(canvas, ctx.th, pts[1], unitVec(pts[1], pts[0]));
    } else {
        const p0 = boundaryToward(from_rect, from_center, axis);
        const p1 = boundaryToward(to_rect, to_center, .{ .x = -axis.x, .y = -axis.y });
        const axis_len = pointDistance(p0, p1);
        const dir = if (axis_len > 1e-6) unitVec(p0, p1) else axis;
        const bow_normal = routeNormal(dir, vertical);
        const bow: Point = .{
            .x = bow_normal.x * side * desired,
            .y = bow_normal.y * side * desired,
        };
        const c1: Point = .{
            .x = p0.x + dir.x * axis_len * 0.25 + bow.x,
            .y = p0.y + dir.y * axis_len * 0.25 + bow.y,
        };
        const c2: Point = .{
            .x = p1.x - dir.x * axis_len * 0.25 + bow.x,
            .y = p1.y - dir.y * axis_len * 0.25 + bow.y,
        };
        const path_ops = try ctx.arena.alloc(scene.PathOp, 2);
        path_ops[0] = .{ .move_to = p0 };
        path_ops[1] = .{ .cubic_to = .{ .c1 = c1, .c2 = c2, .to = p1 } };
        ops = path_ops;
        label_anchor = .{
            .x = (p0.x + p1.x) * 0.5 + bow.x * 0.75,
            .y = (p0.y + p1.y) * 0.5 + bow.y * 0.75,
        };
        label_normal = .{ .x = bow_normal.x * side, .y = bow_normal.y * side };
        try drawTransitionStroke(ctx, canvas, ops);
        try drawArrowhead(canvas, ctx.th, p1, unitVec(p1, c2));
    }
    try emitEdgeLabelAt(ctx, canvas, tr.label, label_anchor, label_normal);
}

fn boundaryToward(rect: Rect, center: Point, dir: Point) Point {
    const hw = rect.w * 0.5;
    const hh = rect.h * 0.5;
    var t = math.inf(f32);
    if (dir.x != 0) t = @min(t, hw / @abs(dir.x));
    if (dir.y != 0) t = @min(t, hh / @abs(dir.y));
    if (!math.isFinite(t)) return center;
    return .{
        .x = math.clamp(center.x + dir.x * t, rect.x, rect.x + rect.w),
        .y = math.clamp(center.y + dir.y * t, rect.y, rect.y + rect.h),
    };
}

fn drawTransitionStroke(ctx: *LayoutCtx, canvas: *Canvas, ops: []const scene.PathOp) !void {
    try canvas.addPath(ops, .{
        .stroke = ctx.th.line_color,
        .stroke_width = ctx.th.stroke_width,
        .line_join = .round,
        .line_cap = .round,
    });
}

fn drawTransition(
    ctx: *LayoutCtx,
    canvas: *Canvas,
    plan: PlannedTransition,
    source_points: []const graph.Point,
    from_place: graph.NodePlacement,
    to_place: graph.NodePlacement,
) !void {
    if (plan.count > 1 and plan.from_i != plan.to_i) {
        const ordinal = plan.ordinal;
        const side: f32 = if (ordinal % 2 == 0) 1 else -1;
        const magnitude: f32 = @floatFromInt((ordinal >> 1) + 1);
        try drawParallelTransition(
            ctx,
            canvas,
            plan.tr,
            from_place,
            to_place,
            side,
            magnitude,
        );
        return;
    }
    try drawSingleTransition(ctx, canvas, plan, source_points, from_place);
}

fn drawSingleTransition(
    ctx: *LayoutCtx,
    canvas: *Canvas,
    plan: PlannedTransition,
    source_points: []const graph.Point,
    from_place: graph.NodePlacement,
) !void {
    const raw = if (source_points.len == 1)
        try selfLoopPoints(ctx.arena, from_place, plan.ordinal)
    else
        try routeToScenePoints(ctx.arena, source_points);
    if (raw.len == 0) return;
    const trimmed = try trimEnd(ctx.arena, raw, arrow_len);
    const ops = try smoothOps(ctx.arena, trimmed);
    try drawTransitionStroke(ctx, canvas, ops);
    if (raw.len >= 2) {
        const last = raw.len - 1;
        const away = unitVec(raw[last], raw[last - 1]);
        try drawArrowhead(canvas, ctx.th, raw[last], away);
    }
    if (plan.tr.label) |_| {
        const sample = samplePolylineMidpoint(raw);
        const side = labelSideForDir(sample.dir);
        const normal = labelNormal(sample.dir, side);
        try emitEdgeLabelAt(ctx, canvas, plan.tr.label, sample.point, normal);
    }
}

const RegionNote = struct {
    rect: Rect,
    lines: []const []const u8,
    target: ?u32,
    side: Side,
};

fn rectsOverlap(a: Rect, b: Rect) bool {
    const eps: f32 = 2;
    if (a.x + a.w <= b.x + eps or b.x + b.w <= a.x + eps) return false;
    if (a.y + a.h <= b.y + eps or b.y + b.h <= a.y + eps) return false;
    return true;
}

fn noteOverlaps(rect: Rect, rects: []const Rect, count: usize) bool {
    for (rects[0..count]) |other| {
        if (rectsOverlap(rect, other)) return true;
    }
    return false;
}

fn measureNoteBox(ctx: *LayoutCtx, text: []const u8) !LabelBox {
    const lines = try splitLabelLines(ctx.arena, text);
    var max_w: f32 = 0;
    for (lines) |line| {
        max_w = @max(max_w, ctx.measurer.width(line, note_text_size, .{}));
    }
    const safe_w = max_w * text_fallback_scale;
    const w = @max(safe_w + 2 * note_pad_x, 60);
    const line_count = @max(lines.len, 1);
    const h = @as(f32, @floatFromInt(line_count)) * note_row + 2 * note_pad_y;
    return .{ .lines = lines, .w = w, .h = h };
}

fn layoutRegionNotes(
    ctx: *LayoutCtx,
    region: Region,
    result: graph.Result,
    local_index: []const u32,
    no_index: u32,
) ![]RegionNote {
    const notes = try ctx.arena.alloc(RegionNote, region.notes.len);
    if (region.notes.len == 0) return notes;
    var obstacles: std.ArrayList(Rect) = .empty;
    for (result.nodes) |p| {
        try obstacles.append(ctx.arena, .{ .x = p.x, .y = p.y, .w = p.w, .h = p.h });
    }
    var floating_y = result.height + 24;
    for (region.notes, 0..) |note, i| {
        const box = try measureNoteBox(ctx, note.text);
        var placed: ?Rect = null;
        if (note.target) |target| {
            const local = if (target < local_index.len) local_index[target] else no_index;
            if (local != no_index) {
                const p = result.nodes[local];
                var rect: Rect = .{
                    .x = if (note.side == .left)
                        p.x - note_node_gap - box.w
                    else
                        p.x + p.w + note_node_gap,
                    .y = p.y + p.h * 0.5 - box.h * 0.5,
                    .w = box.w,
                    .h = box.h,
                };
                var attempts: usize = 0;
                while (attempts < 64 and noteOverlaps(rect, obstacles.items, obstacles.items.len)) {
                    rect.y += 14;
                    attempts += 1;
                }
                try obstacles.append(ctx.arena, rect);
                placed = rect;
            }
        }
        if (placed == null) {
            const rect: Rect = .{
                .x = 0,
                .y = floating_y,
                .w = box.w,
                .h = box.h,
            };
            floating_y += box.h + 16;
            try obstacles.append(ctx.arena, rect);
            placed = rect;
        }
        notes[i] = .{
            .rect = placed.?,
            .lines = box.lines,
            .target = note.target,
            .side = note.side,
        };
    }
    return notes;
}

fn drawNote(
    ctx: *LayoutCtx,
    canvas: *Canvas,
    note: RegionNote,
    result: graph.Result,
    local_index: []const u32,
    no_index: u32,
) !void {
    if (note.target) |target| {
        const local = if (target < local_index.len) local_index[target] else no_index;
        if (local != no_index) {
            const p = result.nodes[local];
            const start: Point = if (note.side == .left)
                .{ .x = p.x, .y = p.y + p.h * 0.5 }
            else
                .{ .x = p.x + p.w, .y = p.y + p.h * 0.5 };
            const end: Point = if (note.side == .left)
                .{ .x = note.rect.x + note.rect.w, .y = note.rect.y + note.rect.h * 0.5 }
            else
                .{ .x = note.rect.x, .y = note.rect.y + note.rect.h * 0.5 };
            try canvas.addLine(start, end, .{
                .stroke = ctx.th.line_color,
                .stroke_width = ctx.th.stroke_width,
                .dash = &note_dash,
            });
        }
    }
    try canvas.addRect(note.rect, 0, .{
        .fill = ctx.th.note_bkg,
        .stroke = ctx.th.note_border,
        .stroke_width = ctx.th.stroke_width,
    });
    for (note.lines, 0..) |line, i| {
        const index: f32 = @floatFromInt(i);
        try canvas.addText(.{
            .pos = .{
                .x = note.rect.x + note_pad_x,
                .y = note.rect.y + note_pad_y + (index + 0.5) * note_row,
            },
            .text = line,
            .size = note_text_size,
            .anchor = .start,
            .baseline = .middle,
            .color = ctx.th.text_color,
        });
    }
}

fn drawRegionNotes(
    ctx: *LayoutCtx,
    canvas: *Canvas,
    region: Region,
    result: graph.Result,
    local_index: []const u32,
    no_index: u32,
    _: u32,
) !void {
    if (region.notes.len == 0) return;
    const notes = try layoutRegionNotes(ctx, region, result, local_index, no_index);
    for (notes) |note| try drawNote(ctx, canvas, note, result, local_index, no_index);
}

fn exceedsEdgeLimit(m: *const Model, limit: usize) bool {
    var total: usize = 0;
    for (m.scopes) |scope| {
        for (scope.regions) |region| {
            const count = region.transitions.len;
            if (count > limit or total > limit - count) return true;
            total += count;
        }
    }
    return false;
}

/// Lay out a parsed state model into a scene owned by `arena`.
pub fn layout(arena: Allocator, m: *const Model, opts: Options) !scene.Scene {
    if (exceedsEdgeLimit(m, opts.limits.max_edges)) return error.TooManyEdges;
    const th = opts.theme;
    const styles = try arena.alloc(Style, m.states.len);
    for (m.states, 0..) |state, i| styles[i] = try resolveStyle(arena, m, state);
    const cache = try arena.alloc(?CompositeLayout, m.states.len);
    for (cache) |*slot| slot.* = null;
    var ctx: LayoutCtx = .{
        .arena = arena,
        .m = m,
        .th = th,
        .measurer = opts.measurer,
        .styles = styles,
        .composite_cache = cache,
    };
    const content = try layoutScope(&ctx, 0, 0);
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
        .title = m.title,
        .desc = m.desc,
    };
}

/// Parse preprocessed state text and lay it out in one call.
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

fn expectLinesPresent(arena: Allocator, hay: []const u8, label: []const u8) !void {
    const lines = try splitLabelLines(arena, label);
    for (lines) |line| try expectLabelPresent(hay, line);
}

fn expectModelLabels(arena: Allocator, m: *const Model, hay: []const u8) !void {
    for (m.states) |state| {
        switch (state.kind) {
            .normal, .composite => try expectLinesPresent(arena, hay, state.label),
            else => {},
        }
    }
    for (m.scopes) |scope| {
        for (scope.regions) |region| {
            for (region.transitions) |tr| {
                if (tr.label) |label| try expectLinesPresent(arena, hay, label);
            }
            for (region.notes) |note| try expectLinesPresent(arena, hay, note.text);
        }
    }
}

test "state: transitions, start/end, descriptions" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\stateDiagram-v2
        \\  [*] --> Still
        \\  Still --> [*]
        \\  Still --> Moving : go
        \\  Moving --> Crash
        \\  state "This is a state description" as s2
        \\  s2 : Another description
    ;
    const m = try parse(arena, source);
    try testing.expectEqual(@as(usize, 6), m.states.len);
    var kinds_seen: [3]bool = .{ false, false, false };
    for (m.states) |s| {
        switch (s.kind) {
            .start => kinds_seen[0] = true,
            .end => kinds_seen[1] = true,
            .normal => kinds_seen[2] = true,
            else => {},
        }
    }
    try testing.expect(kinds_seen[0]);
    try testing.expect(kinds_seen[1]);
    try testing.expect(kinds_seen[2]);
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(&sc, &out.writer);
    const hay = try textHaystack(arena, out.written());
    try expectModelLabels(arena, &m, hay);
    try expectLabelPresent(hay, "Another description");
    try expectLabelPresent(hay, "go");
}

test "state: composite states, choice, fork/join, concurrent regions" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\stateDiagram-v2
        \\  [*] --> First
        \\  state First {
        \\    [*] --> second
        \\    second --> [*]
        \\  }
        \\  state if_state <<choice>>
        \\  First --> if_state
        \\  if_state --> False : if n < 0
        \\  if_state --> True : if n >= 0
        \\  state fork_state <<fork>>
        \\  state join_state <<join>>
        \\  fork_state --> True
        \\  True --> join_state
        \\  state Active {
        \\    [*] --> A
        \\    A --> B
        \\    --
        \\    [*] --> C
        \\    C --> D
        \\  }
    ;
    const m = try parse(arena, source);
    var composites: usize = 0;
    var choices: usize = 0;
    var forks: usize = 0;
    var joins: usize = 0;
    for (m.states) |s| {
        switch (s.kind) {
            .composite => composites += 1,
            .choice => choices += 1,
            .fork => forks += 1,
            .join => joins += 1,
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 2), composites);
    try testing.expectEqual(@as(usize, 1), choices);
    try testing.expectEqual(@as(usize, 1), forks);
    try testing.expectEqual(@as(usize, 1), joins);
    try testing.expectEqual(@as(usize, 2), m.scopes.len - 1);
    try testing.expectEqual(@as(usize, 2), m.scopes[2].regions.len);
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(&sc, &out.writer);
    const hay = try textHaystack(arena, out.written());
    try expectModelLabels(arena, &m, hay);
    try expectLabelPresent(hay, "if n >= 0");
}

test "state: notes single line and block, styles" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\stateDiagram-v2
        \\  State1: The state with a note
        \\  note right of State1
        \\    Important information! You can write
        \\    notes.
        \\  end note
        \\  State1 --> State2
        \\  note left of State2 : This is the note to the left.
        \\  classDef badBadEvent fill:#f00,color:white,stroke:yellow
        \\  class State2 badBadEvent
    ;
    const m = try parse(arena, source);
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(&sc, &out.writer);
    const hay = try textHaystack(arena, out.written());
    try expectModelLabels(arena, &m, hay);
    var red_boxes: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                const fill = r.paint.fill orelse continue;
                if (fill.r == 0xFF and fill.g == 0 and fill.b == 0) red_boxes += 1;
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 1), red_boxes);
}

test "state: direction and inline class suffix" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\stateDiagram
        \\  direction LR
        \\  [*] --> A
        \\  A --> B
        \\  B --> C
        \\  state B {
        \\    direction LR
        \\    a --> b
        \\  }
        \\  B --> D
        \\  classDef movement font-style:italic;
        \\  Moving --> Still:::movement
        \\  Still --> [*]
    ;
    const m = try parse(arena, source);
    try testing.expectEqual(Direction.LR, m.scopes[0].direction);
    try testing.expectEqual(Direction.LR, m.scopes[1].direction);
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(&sc, &out.writer);
    const hay = try textHaystack(arena, out.written());
    try expectModelLabels(arena, &m, hay);
}

test "state: all 22 docs examples render deterministic with labels" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/state-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    const docs = parsed.array.items;
    try testing.expectEqual(@as(usize, 22), docs.len);
    for (docs) |doc| {
        const source = try stripDoc(arena, doc.string);
        const first = try checkScene(arena, source);
        const second = try checkScene(arena, source);
        try testing.expectEqualStrings(first, second);
        const m = try parse(arena, source);
        const hay = try textHaystack(arena, first);
        try expectModelLabels(arena, &m, hay);
        if (m.title) |title| {
            try testing.expect(mem.find(u8, first, title) != null);
        }
        if (m.desc) |desc| {
            try testing.expect(mem.find(u8, first, desc) != null);
        }
    }
}

test "state: generated 50 states and transitions render finite" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "stateDiagram-v2\n  [*] --> S0\n");
    for (0..49) |i| {
        try source.appendSlice(arena, try arena.print(
            "  S{d} --> S{d} : event {d}\n",
            .{ i, i + 1, i },
        ));
        if (i % 5 == 0) {
            try source.appendSlice(arena, try arena.print(
                "  S{d} --> S{d} : back {d}\n",
                .{ i + 1, i, i },
            ));
        }
    }
    try source.appendSlice(arena, "  S49 --> [*]\n");
    const first = try checkScene(arena, source.items);
    const second = try checkScene(arena, source.items);
    try testing.expectEqualStrings(first, second);
    try testing.expect(mem.find(u8, first, "S49") != null);
    try testing.expect(mem.find(u8, first, "event 48") != null);
}

test "state: malformed input returns clean errors" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectError(error.SyntaxError, renderScene(arena, "not a diagram", .{}));
    try testing.expectError(
        error.SyntaxError,
        renderScene(arena, "stateDiagram-v2\nstate A {\nA --> B\n", .{}),
    );
    try testing.expectError(
        error.SyntaxError,
        renderScene(arena, "stateDiagram-v2\nstate \"bad\" oops\n", .{}),
    );
}

test "state: empty diagram renders positive viewBox" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const sc = try renderScene(arena, "stateDiagram-v2\n", .{});
    try expectFiniteScene(&sc);
}

fn segmentHitsRect(a: Point, b: Point, rect: Rect) bool {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const p = [4]f32{ -dx, dx, -dy, dy };
    const q = [4]f32{
        a.x - rect.x,
        rect.x + rect.w - a.x,
        a.y - rect.y,
        rect.y + rect.h - a.y,
    };
    var t0: f32 = 0;
    var t1: f32 = 1;
    for (0..4) |i| {
        if (p[i] == 0) {
            if (q[i] < 0) return false;
            continue;
        }
        const r = q[i] / p[i];
        if (p[i] < 0) {
            if (r > t1) return false;
            if (r > t0) t0 = r;
        } else {
            if (r < t0) return false;
            if (r < t1) t1 = r;
        }
    }
    return t0 <= t1;
}

fn pathHitsRect(ops: []const scene.PathOp, rect: Rect) bool {
    var cursor: Point = .{ .x = 0, .y = 0 };
    for (ops) |op| switch (op) {
        .move_to => |pt| cursor = pt,
        .line_to => |pt| {
            if (segmentHitsRect(cursor, pt, rect)) return true;
            cursor = pt;
        },
        .quad_to => |q| {
            if (segmentHitsRect(cursor, q.ctrl, rect)) return true;
            if (segmentHitsRect(q.ctrl, q.to, rect)) return true;
            cursor = q.to;
        },
        .cubic_to => |c| {
            if (segmentHitsRect(cursor, c.c1, rect)) return true;
            if (segmentHitsRect(c.c1, c.c2, rect)) return true;
            if (segmentHitsRect(c.c2, c.to, rect)) return true;
            cursor = c.to;
        },
        .arc_to => |a| cursor = a.to,
        .close => {},
    };
    return false;
}

fn colorMatches(a: Color, b: Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and @abs(a.a - b.a) < 0.01;
}

test "state: reciprocal transitions separate routes and labels" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\stateDiagram-v2
        \\  A --> B : go
        \\  B --> A : back
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var pills: [2]Rect = undefined;
    var pill_count: usize = 0;
    var line_starts: [2]Point = undefined;
    var line_count: usize = 0;
    var arrows: [2]Rect = undefined;
    var arrow_count: usize = 0;
    for (sc.items) |item| switch (item) {
        .rect => |r| {
            if (r.radius == 2) {
                if (pill_count < pills.len) pills[pill_count] = r.rect;
                pill_count += 1;
            }
        },
        .path => |p| {
            if (p.paint.fill == null and p.ops.len >= 2 and line_count < line_starts.len) {
                switch (p.ops[0]) {
                    .move_to => |pt| {
                        line_starts[line_count] = pt;
                        line_count += 1;
                    },
                    else => {},
                }
            } else if (p.paint.fill != null and arrow_count < arrows.len) {
                var bounds: Bounds = .{};
                for (p.ops) |op| switch (op) {
                    .move_to => |pt| bounds.includePoint(pt),
                    .line_to => |pt| bounds.includePoint(pt),
                    else => {},
                };
                arrows[arrow_count] = .{
                    .x = bounds.min_x,
                    .y = bounds.min_y,
                    .w = bounds.max_x - bounds.min_x,
                    .h = bounds.max_y - bounds.min_y,
                };
                arrow_count += 1;
            }
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), pill_count);
    try testing.expectEqual(@as(usize, 2), line_count);
    try testing.expectEqual(@as(usize, 2), arrow_count);
    try testing.expect(!rectsOverlap(pills[0], pills[1]));
    try testing.expect(@abs(line_starts[0].x - line_starts[1].x) >= 40.0);
    for (pills) |pill| {
        for (arrows) |arrow| try testing.expect(!rectsOverlap(pill, arrow));
    }
}

test "state: transition pills stay off the arrow line" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\stateDiagram-v2
        \\[*] --> Idle
        \\Idle --> Active : start
        \\state "Waiting" as Wait
        \\Wait --> Active
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var pill: ?Rect = null;
    for (sc.items) |item| switch (item) {
        .rect => |r| if (r.radius == 2) {
            pill = r.rect;
        },
        else => {},
    };
    const rect = pill orelse return error.TestUnexpectedResult;
    for (sc.items) |item| switch (item) {
        .path => |p| {
            if (p.paint.fill == null and p.paint.stroke != null) {
                try testing.expect(!pathHitsRect(p.ops, rect));
            }
        },
        else => {},
    };
}

test "state: notes fit text and keep clear of adjacent states" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const th = Theme.default;
    const source =
        \\stateDiagram-v2
        \\  State1: The state with a note
        \\  note right of State1
        \\    Important information! You can write
        \\    notes.
        \\  end note
        \\  State1 --> State2
        \\  note left of State2 : This is the note to the left.
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    var notes: [2]Rect = undefined;
    var note_count: usize = 0;
    var states: [4]Rect = undefined;
    var state_count: usize = 0;
    for (sc.items) |item| switch (item) {
        .rect => |r| {
            const fill = r.paint.fill orelse continue;
            if (colorMatches(fill, th.note_bkg)) {
                if (note_count < notes.len) notes[note_count] = r.rect;
                note_count += 1;
            } else if (r.radius == th.radius) {
                if (state_count < states.len) states[state_count] = r.rect;
                state_count += 1;
            }
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), note_count);
    try testing.expectEqual(@as(usize, 2), state_count);
    const opts: Options = .{};
    const measurer = opts.measurer;
    var text_in_notes: usize = 0;
    for (notes) |note| {
        const note_cy = note.y + note.h * 0.5;
        var closest_gap: f32 = math.inf(f32);
        for (states) |node| {
            if (@abs((node.y + node.h * 0.5) - note_cy) > 8) continue;
            const gap = if (note.x >= node.x + node.w)
                note.x - (node.x + node.w)
            else if (node.x >= note.x + note.w)
                node.x - (note.x + note.w)
            else
                0;
            closest_gap = @min(closest_gap, gap);
        }
        try testing.expect(closest_gap >= note_node_gap - 0.5);
        for (sc.items) |item| switch (item) {
            .text => |t| {
                if (t.pos.x < note.x or t.pos.x > note.x + note.w) continue;
                if (t.pos.y < note.y or t.pos.y > note.y + note.h) continue;
                text_in_notes += 1;
                const width = measurer.width(t.text, t.size, .{});
                try testing.expect(t.pos.x + width + 10 <= note.x + note.w);
            },
            else => {},
        };
    }
    try testing.expectEqual(@as(usize, 3), text_in_notes);
}
