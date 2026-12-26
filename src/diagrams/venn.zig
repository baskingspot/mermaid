//! Venn diagram: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0`'s `venn-beta` grammar
//! (`corpus/mermaid-12.1.0/grammar/venn/venn.jison`): an optional `title`,
//! `set <id>["Label"]: size` declarations, `union A,B["Label"]: size`
//! statements, indented or explicit `text <id>["Label"]` notes, and `style`
//! statements. Frontmatter, directives and comment lines are stripped by
//! `preprocess.zig` before `renderScene` is called; `parse` also tolerates
//! `%%` comments and CRLF for direct callers.
//!
//! Set ids are sorted inside each subset the way Mermaid's database does, so
//! `union C,A,B` and `union A,B,C` name the same region. Defaults follow
//! Mermaid: a `set` without a size gets 10, an overlap of `n` sets gets
//! `10 / n^2`, and a set label falls back to its id.
//!
//! Lifetime: strings in the model borrow `text` or live in the arena passed
//! to `parse`. Subset set-lists, style property lists, and every scene item
//! and line buffer live in that arena. Keep both alive while the model or
//! scene is used.
//!
//! Determinism: sets keep first-appearance order, subsets keep source order,
//! sorting is bytewise, and no hash-map iteration reaches the output.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");

/// Distinct series palette for set fills and strokes; Mermaid's default theme
/// leaves the venn circle colors to theme variables we do not read, so the
/// layout uses these eight hues cycled in set order and translucent fills.
const palette = [_]scene.Color{
    hex(0x4C78A8),
    hex(0xF58518),
    hex(0x54A24B),
    hex(0xE45756),
    hex(0x72B7B2),
    hex(0xEECA3B),
    hex(0xB279A2),
    hex(0x9D755D),
};

const default_set_size: f64 = 10.0;
const default_union_scale: f64 = 10.0;
const target_radius: f32 = 100;
const max_growth: f64 = 1.6;
const title_size_delta: f32 = 2;
const union_font_scale: f32 = 0.875;
const note_font_scale: f32 = 0.8125;
const line_height: f32 = 1.25;
const text_pad: f64 = 4;
const title_gap: f32 = 8;
const ring_limit: usize = 8;
const spot_grid: i32 = 10;
const spot_rounds: u32 = 40;
/// Unit vectors at 45-degree steps: uphill search directions without trig.
const spot_directions = [8][2]f64{
    .{ 1, 0 },
    .{ 0.7071067811865476, 0.7071067811865476 },
    .{ 0, 1 },
    .{ -0.7071067811865476, 0.7071067811865476 },
    .{ -1, 0 },
    .{ -0.7071067811865476, -0.7071067811865476 },
    .{ 0, -1 },
    .{ 0.7071067811865476, -0.7071067811865476 },
};
const alpha_circle: f32 = 0.28;

pub const Subset = struct {
    /// Canonical sorted, unique set ids. Borrows `text` or the parse arena.
    sets: []const []const u8,
    size: f64,
    label: ?[]const u8 = null,
};

pub const TextNode = struct {
    sets: []const []const u8,
    id: []const u8,
    label: ?[]const u8 = null,
};

pub const StyleProp = struct {
    key: []const u8,
    value: []const u8,
};

pub const Style = struct {
    targets: []const []const u8,
    props: []const StyleProp,
};

pub const Model = struct {
    title: ?[]const u8 = null,
    subsets: []const Subset = &.{},
    text_nodes: []const TextNode = &.{},
    styles: []const Style = &.{},
};

// ---------------------------------------------------------------------------
// Parsing

const Cursor = struct {
    src: []const u8,
    pos: usize = 0,

    fn skipWs(self: *Cursor) void {
        while (self.pos < self.src.len and
            (self.src[self.pos] == ' ' or self.src[self.pos] == '\t'))
        {
            self.pos += 1;
        }
    }

    fn atEnd(self: *const Cursor) bool {
        return self.pos >= self.src.len;
    }

    fn peek(self: *const Cursor) ?u8 {
        return if (self.pos < self.src.len) self.src[self.pos] else null;
    }
};

const TextToken = struct {
    text: []const u8,
    numeric: bool,
};

const ParseState = struct {
    arena: Allocator,
    known: std.ArrayList([]const u8) = .empty,
    subsets: std.ArrayList(Subset) = .empty,
    text_nodes: std.ArrayList(TextNode) = .empty,
    styles: std.ArrayList(Style) = .empty,
    current_sets: ?[]const []const u8 = null,
    indent_mode: bool = false,
    title: ?[]const u8 = null,
    header_seen: bool = false,
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var st: ParseState = .{ .arena = arena };
    var rest = text;
    while (nextLine(&rest)) |raw| {
        const line = mem.trimEnd(u8, stripLineComment(raw), " \t\r");
        const body = mem.trimStart(u8, line, " \t");
        if (body.len == 0) continue;
        try parseLine(&st, line, body);
    }
    if (!st.header_seen) return error.InvalidSyntax;
    if (st.subsets.items.len == 0) return error.NoSets;
    return .{
        .title = st.title,
        .subsets = try st.subsets.toOwnedSlice(arena),
        .text_nodes = try st.text_nodes.toOwnedSlice(arena),
        .styles = try st.styles.toOwnedSlice(arena),
    };
}

fn parseLine(st: *ParseState, line: []const u8, body: []const u8) !void {
    if (!st.header_seen) {
        if (!std.ascii.eqlIgnoreCase(body, "venn-beta")) return error.InvalidSyntax;
        st.header_seen = true;
        return;
    }
    const indent = @intFromPtr(body.ptr) - @intFromPtr(line.ptr);
    if (st.indent_mode and indent > 0 and keywordRest(body, "text") != null) {
        return parseIndentText(st, body["text".len..]);
    }
    st.indent_mode = false;
    if (titleRest(body)) |title| {
        st.title = try normalizeTitle(title);
    } else if (keywordRest(body, "set")) |r| {
        try parseSet(st, r);
    } else if (keywordRest(body, "union")) |r| {
        try parseUnion(st, r);
    } else if (keywordRest(body, "text")) |r| {
        try parseExplicitText(st, r);
    } else if (keywordRest(body, "style")) |r| {
        try parseStyle(st, r);
    } else {
        return error.InvalidSyntax;
    }
}

fn nextLine(rest: *[]const u8) ?[]const u8 {
    if (rest.*.len == 0) return null;
    const end = mem.findScalar(u8, rest.*, '\n') orelse rest.*.len;
    const line = rest.*[0..end];
    rest.* = if (end >= rest.*.len) "" else rest.*[end + 1 ..];
    return line;
}

fn stripLineComment(line: []const u8) []const u8 {
    var quote = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const byte = line[i];
        if (quote) {
            if (byte == '"') quote = false;
            continue;
        }
        if (byte == '"') {
            quote = true;
            continue;
        }
        if (byte == '%' and i + 1 < line.len and line[i + 1] == '%') return line[0..i];
    }
    return line;
}

fn isIdentStart(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_';
}

fn isIdentChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
}

fn keywordRest(body: []const u8, word: []const u8) ?[]const u8 {
    if (body.len < word.len) return null;
    if (!std.ascii.eqlIgnoreCase(body[0..word.len], word)) return null;
    if (body.len > word.len and isIdentChar(body[word.len])) return null;
    return body[word.len..];
}

fn titleRest(body: []const u8) ?[]const u8 {
    if (body.len <= 5 or !std.ascii.eqlIgnoreCase(body[0..5], "title")) return null;
    if (body[5] != ' ' and body[5] != '\t') return null;
    return body[5..];
}

fn normalizeTitle(rest: []const u8) ![]const u8 {
    var end = rest.len;
    for (rest, 0..) |byte, index| {
        if (byte == '#' or byte == ';') {
            end = index;
            break;
        }
    }
    const trimmed = mem.trim(u8, rest[0..end], " \t");
    if (trimmed.len == 0) return error.InvalidSyntax;
    if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') {
        return trimmed[1 .. trimmed.len - 1];
    }
    return trimmed;
}

fn parseIdentifier(cur: *Cursor) ![]const u8 {
    cur.skipWs();
    if (cur.pos >= cur.src.len) return error.InvalidSyntax;
    if (cur.src[cur.pos] == '"') {
        const start = cur.pos + 1;
        const end = mem.findScalarPos(u8, cur.src, start, '"') orelse return error.InvalidSyntax;
        cur.pos = end + 1;
        return cur.src[start..end];
    }
    const start = cur.pos;
    if (!isIdentStart(cur.src[cur.pos])) return error.InvalidSyntax;
    cur.pos += 1;
    while (cur.pos < cur.src.len and isIdentChar(cur.src[cur.pos])) cur.pos += 1;
    return cur.src[start..cur.pos];
}

fn parseTextId(cur: *Cursor) !TextToken {
    cur.skipWs();
    if (cur.pos >= cur.src.len) return error.InvalidSyntax;
    const byte = cur.src[cur.pos];
    if (byte == '"' or isIdentStart(byte)) {
        return .{ .text = try parseIdentifier(cur), .numeric = false };
    }
    if (std.ascii.isDigit(byte) or byte == '.' or byte == '+' or byte == '-') {
        const end = scanNumberEnd(cur.src, cur.pos) orelse return error.InvalidSyntax;
        const token = cur.src[cur.pos..end];
        cur.pos = end;
        return .{ .text = token, .numeric = true };
    }
    return error.InvalidSyntax;
}

/// Returns the exclusive end of a grammar NUMERIC token at `start`, or null.
fn scanNumberEnd(src: []const u8, start: usize) ?usize {
    var i = start;
    if (i < src.len and (src[i] == '+' or src[i] == '-')) i += 1;
    const digits_start = i;
    while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
    if (i > digits_start) {
        if (i + 1 < src.len and src[i] == '.' and std.ascii.isDigit(src[i + 1])) {
            i += 1;
            while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
        }
        return i;
    }
    if (i + 1 < src.len and src[i] == '.' and std.ascii.isDigit(src[i + 1])) {
        i += 1;
        while (i < src.len and std.ascii.isDigit(src[i])) i += 1;
        return i;
    }
    return null;
}

fn parseBracketLabel(cur: *Cursor) !?[]const u8 {
    cur.skipWs();
    if (cur.peek() != '[') return null;
    cur.pos += 1;
    if (cur.pos < cur.src.len and cur.src[cur.pos] == '"') {
        const start = cur.pos + 1;
        const end = mem.findScalarPos(u8, cur.src, start, '"') orelse return error.InvalidSyntax;
        if (end + 1 >= cur.src.len or cur.src[end + 1] != ']') return error.InvalidSyntax;
        cur.pos = end + 2;
        return cur.src[start..end];
    }
    const start = cur.pos;
    while (cur.pos < cur.src.len and cur.src[cur.pos] != ']' and cur.src[cur.pos] != '"') {
        cur.pos += 1;
    }
    if (cur.pos >= cur.src.len or cur.src[cur.pos] != ']') return error.InvalidSyntax;
    if (cur.pos == start) return error.InvalidSyntax;
    const raw = cur.src[start..cur.pos];
    cur.pos += 1;
    return mem.trim(u8, raw, " \t");
}

fn parseSizeSuffix(cur: *Cursor) !?f64 {
    cur.skipWs();
    if (cur.peek() != ':') return null;
    cur.pos += 1;
    cur.skipWs();
    const end = scanNumberEnd(cur.src, cur.pos) orelse return error.InvalidNumber;
    const raw = cur.src[cur.pos..end];
    cur.pos = end;
    const value = std.fmt.parseFloat(f64, raw) catch return error.InvalidNumber;
    if (!math.isFinite(value) or value < 0) return error.InvalidNumber;
    return value;
}

fn parseSet(st: *ParseState, rest: []const u8) !void {
    var cur: Cursor = .{ .src = rest };
    const id = try parseIdentifier(&cur);
    const label = try parseBracketLabel(&cur);
    const size = try parseSizeSuffix(&cur);
    cur.skipWs();
    if (!cur.atEnd()) return error.InvalidSyntax;
    if (findName(st.known.items, id) == null) try st.known.append(st.arena, id);
    const ids = try st.arena.alloc([]const u8, 1);
    ids[0] = id;
    try st.subsets.append(st.arena, .{
        .sets = ids,
        .size = size orelse default_set_size,
        .label = label,
    });
    st.current_sets = ids;
    st.indent_mode = true;
}

fn parseUnion(st: *ParseState, rest: []const u8) !void {
    var cur: Cursor = .{ .src = rest };
    var ids: std.ArrayList([]const u8) = .empty;
    while (true) {
        try ids.append(st.arena, try parseIdentifier(&cur));
        cur.skipWs();
        if (cur.peek() == ',') {
            cur.pos += 1;
            continue;
        }
        break;
    }
    if (ids.items.len < 2) return error.UnionTooFew;
    const label = try parseBracketLabel(&cur);
    const size = try parseSizeSuffix(&cur);
    cur.skipWs();
    if (!cur.atEnd()) return error.InvalidSyntax;
    for (ids.items) |id| {
        if (findName(st.known.items, id) == null) return error.UnknownSet;
    }
    const canonical = try uniqueSorted(st.arena, ids.items);
    if (canonical.len < 2) return error.UnionTooFew;
    const raw_count: f64 = @floatFromInt(ids.items.len);
    try st.subsets.append(st.arena, .{
        .sets = canonical,
        .size = size orelse (default_union_scale / (raw_count * raw_count)),
        .label = label,
    });
    st.current_sets = canonical;
    st.indent_mode = true;
}

fn parseIndentText(st: *ParseState, rest: []const u8) !void {
    const sets = st.current_sets orelse return error.InvalidSyntax;
    var cur: Cursor = .{ .src = rest };
    const token = try parseTextId(&cur);
    const label = if (token.numeric) null else try parseBracketLabel(&cur);
    cur.skipWs();
    if (!cur.atEnd()) return error.InvalidSyntax;
    try st.text_nodes.append(st.arena, .{ .sets = sets, .id = token.text, .label = label });
}

fn parseExplicitText(st: *ParseState, rest: []const u8) !void {
    var cur: Cursor = .{ .src = rest };
    var tokens: std.ArrayList(TextToken) = .empty;
    while (true) {
        try tokens.append(st.arena, try parseTextId(&cur));
        cur.skipWs();
        if (cur.peek() == ',') {
            cur.pos += 1;
            continue;
        }
        break;
    }
    cur.skipWs();
    var id_token: TextToken = undefined;
    var set_tokens: []const TextToken = &.{};
    if (cur.atEnd() or cur.peek() == '[') {
        id_token = tokens.items[tokens.items.len - 1];
        set_tokens = tokens.items[0 .. tokens.items.len - 1];
    } else {
        id_token = try parseTextId(&cur);
        set_tokens = tokens.items;
    }
    const sets = try resolveTextSets(st, set_tokens);
    const label = if (id_token.numeric) null else try parseBracketLabel(&cur);
    cur.skipWs();
    if (!cur.atEnd()) return error.InvalidSyntax;
    try st.text_nodes.append(st.arena, .{ .sets = sets, .id = id_token.text, .label = label });
}

fn resolveTextSets(st: *ParseState, tokens: []const TextToken) ![]const []const u8 {
    if (tokens.len == 0) return st.current_sets orelse return error.InvalidSyntax;
    const names = try st.arena.alloc([]const u8, tokens.len);
    for (tokens, 0..) |token, index| {
        if (token.numeric) return error.InvalidSyntax;
        if (findName(st.known.items, token.text) == null) return error.UnknownSet;
        names[index] = token.text;
    }
    return uniqueSorted(st.arena, names);
}

fn parseStyle(st: *ParseState, rest: []const u8) !void {
    var cur: Cursor = .{ .src = rest };
    var targets: std.ArrayList([]const u8) = .empty;
    while (true) {
        try targets.append(st.arena, try parseIdentifier(&cur));
        cur.skipWs();
        if (cur.peek() == ',') {
            cur.pos += 1;
            continue;
        }
        break;
    }
    var props: std.ArrayList(StyleProp) = .empty;
    while (true) {
        cur.skipWs();
        const key = try parseIdentifier(&cur);
        cur.skipWs();
        if (cur.peek() != ':') return error.InvalidSyntax;
        cur.pos += 1;
        const value = try parseStyleValue(st.arena, &cur);
        try props.append(st.arena, .{ .key = key, .value = value });
        cur.skipWs();
        if (cur.atEnd()) break;
        if (cur.peek() == ',') {
            cur.pos += 1;
            cur.skipWs();
            if (cur.atEnd()) return error.InvalidSyntax;
            continue;
        }
        return error.InvalidSyntax;
    }
    try st.styles.append(st.arena, .{
        .targets = try uniqueSorted(st.arena, targets.items),
        .props = try props.toOwnedSlice(st.arena),
    });
}

fn parseStyleValue(arena: Allocator, cur: *Cursor) ![]const u8 {
    cur.skipWs();
    if (cur.peek() == '"') {
        const start = cur.pos + 1;
        const end = mem.findScalarPos(u8, cur.src, start, '"') orelse return error.InvalidSyntax;
        cur.pos = end + 1;
        return cur.src[start..end];
    }
    var parts: std.ArrayList([]const u8) = .empty;
    while (true) {
        cur.skipWs();
        if (cur.atEnd() or cur.peek() == ',') break;
        const start = cur.pos;
        try scanStyleToken(cur);
        if (cur.pos == start) return error.InvalidSyntax;
        try parts.append(arena, cur.src[start..cur.pos]);
    }
    if (parts.items.len == 0) return error.InvalidSyntax;
    if (parts.items.len == 1) return parts.items[0];
    return mem.join(arena, " ", parts.items);
}

fn scanStyleToken(cur: *Cursor) !void {
    const src = cur.src;
    const byte = src[cur.pos];
    if (byte == '#') {
        cur.pos += 1;
        const start = cur.pos;
        while (cur.pos < src.len and std.ascii.isHex(src[cur.pos])) cur.pos += 1;
        const count = cur.pos - start;
        if (count < 3 or count > 8) return error.InvalidSyntax;
        return;
    }
    if (startsWithIgnoreCase(src[cur.pos..], "rgba(") or
        startsWithIgnoreCase(src[cur.pos..], "rgb("))
    {
        const close = mem.findScalarPos(u8, src, cur.pos, ')') orelse return error.InvalidSyntax;
        cur.pos = close + 1;
        return;
    }
    if (std.ascii.isDigit(byte) or byte == '.' or byte == '+' or byte == '-') {
        const end = scanNumberEnd(src, cur.pos) orelse return error.InvalidSyntax;
        cur.pos = end;
        return;
    }
    if (isIdentStart(byte)) {
        cur.pos += 1;
        while (cur.pos < src.len and isIdentChar(src[cur.pos])) cur.pos += 1;
        return;
    }
    return error.InvalidSyntax;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    return haystack.len >= prefix.len and std.ascii.eqlIgnoreCase(haystack[0..prefix.len], prefix);
}

fn uniqueSorted(arena: Allocator, ids: []const []const u8) ![]const []const u8 {
    const out = try arena.alloc([]const u8, ids.len);
    @memcpy(out, ids);
    mem.sort([]const u8, out, {}, lessThanStr);
    var write: usize = 0;
    for (out) |id| {
        if (write == 0 or !mem.eql(u8, out[write - 1], id)) {
            out[write] = id;
            write += 1;
        }
    }
    return out[0..write];
}

fn lessThanStr(_: void, lhs: []const u8, rhs: []const u8) bool {
    return mem.lessThan(u8, lhs, rhs);
}

fn findName(names: []const []const u8, id: []const u8) ?usize {
    for (names, 0..) |name, index| {
        if (mem.eql(u8, name, id)) return index;
    }
    return null;
}

fn eqlNameLists(lhs: []const []const u8, rhs: []const []const u8) bool {
    if (lhs.len != rhs.len) return false;
    for (lhs, rhs) |a, b| {
        if (!mem.eql(u8, a, b)) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Layout geometry

const Circle = struct {
    x: f64,
    y: f64,
    r: f64,
};

const Spot = struct {
    x: f64,
    y: f64,
    margin: f64,
};

const SetInfo = struct {
    names: []const []const u8,
    sizes: []f64,
};

const Line = struct {
    text: []const u8,
    size: f32,
    color: ?scene.Color = null,
    bold: bool = false,
};

const RegionStyle = struct {
    fill: ?scene.Color = null,
    color: ?scene.Color = null,
    stroke: ?scene.Color = null,
    stroke_width: ?f32 = null,
    fill_opacity: ?f32 = null,
    bold: bool = false,
};

const Region = struct {
    sets: []const []const u8,
    inside: []const u32,
    spot: Spot,
    lines: []const Line,
    style: RegionStyle,
};

const RegionBox = struct {
    w: f32,
    h: f32,
};

const Frame = struct {
    width: f32,
    height: f32,
    ox: f64,
    oy: f64,
    title_band: f32,
};

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    if (model.subsets.len == 0) return error.NoSets;
    for (model.subsets) |subset| {
        if (subset.sets.len == 0) return error.InvalidModel;
        if (!math.isFinite(subset.size) or subset.size < 0) return error.InvalidModel;
    }
    const info = try collectSets(arena, model);
    if (info.names.len == 0) return error.NoSets;
    const circles = try buildCircles(arena, model, info);
    const regions = try buildRegions(arena, model, info, circles, opts);
    return emitScene(arena, model, info, circles, regions, opts);
}

fn collectSets(arena: Allocator, model: Model) !SetInfo {
    var names: std.ArrayList([]const u8) = .empty;
    var sizes: std.ArrayList(f64) = .empty;
    for (model.subsets) |subset| {
        for (subset.sets) |id| {
            if (findName(names.items, id)) |index| {
                if (subset.sets.len == 1) sizes.items[index] = subset.size;
            } else {
                try names.append(arena, id);
                try sizes.append(arena, default_set_size);
                if (subset.sets.len == 1) sizes.items[sizes.items.len - 1] = subset.size;
            }
        }
    }
    return .{
        .names = try names.toOwnedSlice(arena),
        .sizes = try sizes.toOwnedSlice(arena),
    };
}

fn buildCircles(arena: Allocator, model: Model, info: SetInfo) ![]Circle {
    const count = info.names.len;
    const circles = try arena.alloc(Circle, count);
    var widest: f64 = 0;
    for (info.sizes, 0..) |size, index| {
        const radius = if (size > 0) @sqrt(size / math.pi) else 0;
        circles[index] = .{ .x = 0, .y = 0, .r = radius };
        widest = @max(widest, radius);
    }
    if (widest <= 0) widest = @sqrt(default_set_size / math.pi);
    for (circles) |*circle| circle.r = @max(circle.r, widest * 0.3);
    if (count < 2) return circles;
    const gap = widest * 0.15;
    if (count == 2) {
        circles[1].x = pairDistance(model, info, circles, 0, 1, gap);
        return circles;
    }
    if (count == 3) {
        placeThree(model, info, circles, widest, gap);
        return circles;
    }
    if (count <= ring_limit) {
        placeRing(circles, widest);
    } else {
        placeGrid(circles, widest);
    }
    return circles;
}

fn pairDistance(
    model: Model,
    info: SetInfo,
    circles: []const Circle,
    a: u32,
    b: u32,
    gap: f64,
) f64 {
    const r1 = circles[a].r;
    const r2 = circles[b].r;
    if (pairOverlap(model, info, a, b)) |area| {
        return distanceForOverlap(r1, r2, area);
    }
    return r1 + r2 + gap;
}

/// Area of the overlap stated for a pair, or inferred for pairs implied by a
/// stated overlap of three or more sets. Later statements win, as in Mermaid.
fn pairOverlap(model: Model, info: SetInfo, a: u32, b: u32) ?f64 {
    const name_a = info.names[a];
    const name_b = info.names[b];
    var explicit: ?f64 = null;
    for (model.subsets) |subset| {
        if (subset.sets.len == 2 and containsName(subset.sets, name_a) and
            containsName(subset.sets, name_b))
        {
            explicit = subset.size;
        }
    }
    if (explicit) |area| return area;
    for (model.subsets) |subset| {
        if (subset.sets.len >= 3 and containsName(subset.sets, name_a) and
            containsName(subset.sets, name_b))
        {
            return @min(info.sizes[a], info.sizes[b]) / 4;
        }
    }
    return null;
}

fn containsName(names: []const []const u8, id: []const u8) bool {
    return findName(names, id) != null;
}

fn hasTripleSubset(model: Model) bool {
    for (model.subsets) |subset| {
        if (subset.sets.len == 3) return true;
    }
    return false;
}

fn placeThree(model: Model, info: SetInfo, circles: []Circle, widest: f64, gap: f64) void {
    var ab = pairDistance(model, info, circles, 0, 1, gap);
    var ac = pairDistance(model, info, circles, 0, 2, gap);
    var bc = pairDistance(model, info, circles, 1, 2, gap);
    const triple = hasTripleSubset(model);
    const inside = [_]u32{ 0, 1, 2 };
    var attempt: u32 = 0;
    while (attempt < 40) : (attempt += 1) {
        const x = if (ab > 0) (ab * ab + ac * ac - bc * bc) / (2 * ab) else 0;
        circles[1].x = ab;
        circles[1].y = 0;
        const clamped = @max(-ac, @min(ac, x));
        circles[2].x = clamped;
        circles[2].y = @sqrt(@max(ac * ac - clamped * clamped, 0));
        if (!triple) break;
        const spot = findSpot(circles, &inside, &.{});
        if (spot.margin > widest * 0.12) break;
        ab *= 0.94;
        ac *= 0.94;
        bc *= 0.94;
    }
}

fn placeRing(circles: []Circle, widest: f64) void {
    const count: f64 = @floatFromInt(circles.len);
    const tau = math.pi * 2;
    const ring_radius = (widest / @sin(math.pi / count)) * 0.9;
    for (circles, 0..) |*circle, index| {
        const angle = @as(f64, @floatFromInt(index)) * tau / count - @as(f64, math.pi) / 2.0;
        circle.x = @cos(angle) * ring_radius;
        circle.y = @sin(angle) * ring_radius;
    }
}

fn placeGrid(circles: []Circle, widest: f64) void {
    const count: f64 = @floatFromInt(circles.len);
    const cols: usize = @intFromFloat(@ceil(@sqrt(count)));
    const rows = (circles.len + cols - 1) / cols;
    const cell = widest * 2.2;
    const half_cols: f64 = @as(f64, @floatFromInt(cols - 1)) / 2;
    const half_rows: f64 = @as(f64, @floatFromInt(rows - 1)) / 2;
    for (circles, 0..) |*circle, index| {
        const col: f64 = @floatFromInt(index % cols);
        const row: f64 = @floatFromInt(index / cols);
        circle.x = (col - half_cols) * cell;
        circle.y = (row - half_rows) * cell;
    }
}

fn lensArea(r1: f64, r2: f64, dist: f64) f64 {
    if (dist >= r1 + r2) return 0;
    const smaller = @min(r1, r2);
    if (dist <= @abs(r1 - r2)) return math.pi * smaller * smaller;
    const a1 = r1 * r1 * math.acos(clampUnit(
        (dist * dist + r1 * r1 - r2 * r2) / (2 * dist * r1),
    ));
    const a2 = r2 * r2 * math.acos(clampUnit(
        (dist * dist + r2 * r2 - r1 * r1) / (2 * dist * r2),
    ));
    const product = (-dist + r1 + r2) * (dist + r1 - r2) *
        (dist - r1 + r2) * (dist + r1 + r2);
    return a1 + a2 - 0.5 * @sqrt(@max(product, 0));
}

fn clampUnit(value: f64) f64 {
    return @max(-1, @min(1, value));
}

/// Distance between circle centers whose overlap has the given area. The
/// overlap area falls monotonically with distance, so bisection converges.
fn distanceForOverlap(r1: f64, r2: f64, area: f64) f64 {
    var low = @abs(r1 - r2);
    var high = r1 + r2;
    if (!(area > 0)) return high;
    if (area >= math.pi * @min(r1, r2) * @min(r1, r2)) return low;
    var iteration: u32 = 0;
    while (iteration < 48) : (iteration += 1) {
        const middle = (low + high) / 2;
        if (lensArea(r1, r2, middle) > area) {
            low = middle;
        } else {
            high = middle;
        }
    }
    return (low + high) / 2;
}

const PointF = struct {
    x: f64,
    y: f64,
};

const SpotState = struct {
    x: f64,
    y: f64,
    best: f64,
    offset: f64,
};

fn regionMargin(
    circles: []const Circle,
    inside: []const u32,
    outside: []const u32,
    x: f64,
    y: f64,
    floor: f64,
) f64 {
    var best = math.inf(f64);
    for (inside) |index| {
        const circle = circles[index];
        const room = circle.r - pointDistance(x - circle.x, y - circle.y);
        if (room < best) {
            if (room < floor) return room;
            best = room;
        }
    }
    for (outside) |index| {
        const circle = circles[index];
        const room = pointDistance(x - circle.x, y - circle.y) - circle.r;
        if (room < best) {
            if (room < floor) return room;
            best = room;
        }
    }
    return best;
}

fn pointDistance(dx: f64, dy: f64) f64 {
    return @sqrt(dx * dx + dy * dy);
}

fn considerSpot(
    circles: []const Circle,
    inside: []const u32,
    outside: []const u32,
    center: PointF,
    radius: f64,
    state: *SpotState,
    candidate: PointF,
) void {
    const eps = radius * 1e-9;
    const measured = regionMargin(
        circles,
        inside,
        outside,
        candidate.x,
        candidate.y,
        state.best - eps,
    );
    if (!(measured > state.best - eps)) return;
    const offset = pointDistance(candidate.x - center.x, candidate.y - center.y);
    if (measured > state.best + eps or offset < state.offset - eps) {
        state.best = measured;
        state.offset = offset;
        state.x = candidate.x;
        state.y = candidate.y;
    }
}

/// Finds the roomiest point of a region: the sample of the smallest member
/// circle's grid, then an uphill walk from it. Ties pick the point nearest
/// the members' centroid so symmetric diagrams get symmetric labels.
fn findSpot(circles: []const Circle, inside: []const u32, outside: []const u32) Spot {
    var sum_x: f64 = 0;
    var sum_y: f64 = 0;
    var smallest = circles[inside[0]];
    for (inside) |index| {
        const circle = circles[index];
        sum_x += circle.x;
        sum_y += circle.y;
        if (circle.r < smallest.r) smallest = circle;
    }
    const inv: f64 = 1.0 / @as(f64, @floatFromInt(inside.len));
    const center: PointF = .{ .x = sum_x * inv, .y = sum_y * inv };
    const radius = smallest.r;
    var state: SpotState = .{ .x = center.x, .y = center.y, .offset = 0, .best = -math.inf(f64) };
    state.best = regionMargin(circles, inside, outside, center.x, center.y, -math.inf(f64));
    state.offset = 0;
    const grid_f: f64 = @floatFromInt(spot_grid);
    var gy: i32 = -spot_grid;
    while (gy <= spot_grid) : (gy += 1) {
        var gx: i32 = -spot_grid;
        while (gx <= spot_grid) : (gx += 1) {
            if (gx * gx + gy * gy > spot_grid * spot_grid) continue;
            const candidate: PointF = .{
                .x = smallest.x + @as(f64, @floatFromInt(gx)) * radius / grid_f,
                .y = smallest.y + @as(f64, @floatFromInt(gy)) * radius / grid_f,
            };
            considerSpot(circles, inside, outside, center, radius, &state, candidate);
        }
    }
    var step = radius / grid_f;
    var round: u32 = 0;
    while (round < spot_rounds and step > radius * 1e-6) : (round += 1) {
        var moved = false;
        for (spot_directions) |direction| {
            const candidate: PointF = .{
                .x = state.x + direction[0] * step,
                .y = state.y + direction[1] * step,
            };
            const before = state.best;
            considerSpot(circles, inside, outside, center, radius, &state, candidate);
            if (state.best > before) moved = true;
        }
        if (!moved) step /= 2;
    }
    return .{ .x = state.x, .y = state.y, .margin = state.best };
}

fn buildRegions(
    arena: Allocator,
    model: Model,
    info: SetInfo,
    circles: []const Circle,
    opts: Options,
) ![]Region {
    var stated: std.ArrayList(Subset) = .empty;
    for (model.subsets) |subset| {
        if (indexOfSets(stated.items, subset.sets)) |index| {
            stated.items[index] = subset;
        } else {
            try stated.append(arena, subset);
        }
    }
    const regions = try arena.alloc(Region, stated.items.len);
    for (stated.items, 0..) |subset, index| {
        regions[index] = try buildRegion(arena, model, info, circles, subset, opts);
    }
    return regions;
}

fn indexOfSets(items: []const Subset, sets: []const []const u8) ?usize {
    for (items, 0..) |item, index| {
        if (eqlNameLists(item.sets, sets)) return index;
    }
    return null;
}

fn buildRegion(
    arena: Allocator,
    model: Model,
    info: SetInfo,
    circles: []const Circle,
    subset: Subset,
    opts: Options,
) !Region {
    const inside = try arena.alloc(u32, subset.sets.len);
    var smallest = circles[0];
    for (subset.sets, 0..) |id, index| {
        const found = findName(info.names, id) orelse return error.InvalidModel;
        const circle_index: u32 = @intCast(found);
        inside[index] = circle_index;
        if (index == 0 or circles[circle_index].r < smallest.r) {
            smallest = circles[circle_index];
        }
    }
    // Only circles touching the smallest member can cut into the region, so
    // the room search ignores the rest unless the region is all but covered.
    const outside = try arena.alloc(u32, circles.len - inside.len);
    var out_index: usize = 0;
    for (0..circles.len) |circle_index| {
        if (containsIndex(inside, @intCast(circle_index))) continue;
        const other = circles[circle_index];
        if (pointDistance(other.x - smallest.x, other.y - smallest.y) <
            smallest.r + other.r)
        {
            outside[out_index] = @intCast(circle_index);
            out_index += 1;
        }
    }
    const touching = outside[0..out_index];
    var spot = findSpot(circles, inside, touching);
    if (touching.len > 0 and spot.margin < smallest.r * 0.2) {
        spot = findSpot(circles, inside, &.{});
    }
    if (!(spot.margin > 0) or !math.isFinite(spot.margin)) {
        spot = centroidSpot(circles, inside);
    }
    const style = resolveStyle(model, subset.sets);
    const lines = try buildLines(arena, model, subset, style, opts);
    return .{
        .sets = subset.sets,
        .inside = inside,
        .spot = spot,
        .lines = lines,
        .style = style,
    };
}

fn containsIndex(indices: []const u32, value: u32) bool {
    for (indices) |index| {
        if (index == value) return true;
    }
    return false;
}

fn centroidSpot(circles: []const Circle, inside: []const u32) Spot {
    var sum_x: f64 = 0;
    var sum_y: f64 = 0;
    for (inside) |index| {
        sum_x += circles[index].x;
        sum_y += circles[index].y;
    }
    const inv: f64 = 1.0 / @as(f64, @floatFromInt(inside.len));
    return .{ .x = sum_x * inv, .y = sum_y * inv, .margin = 0 };
}

fn buildLines(
    arena: Allocator,
    model: Model,
    subset: Subset,
    style: RegionStyle,
    opts: Options,
) ![]const Line {
    const font_size = opts.theme.font_size;
    var lines: std.ArrayList(Line) = .empty;
    const label: ?[]const u8 = if (subset.label) |label|
        label
    else if (subset.sets.len == 1)
        subset.sets[0]
    else
        null;
    if (label) |text| {
        if (text.len > 0) {
            try lines.append(arena, .{
                .text = text,
                .size = if (subset.sets.len == 1) font_size else font_size * union_font_scale,
                .color = style.color,
                .bold = style.bold,
            });
        }
    }
    for (model.text_nodes) |node| {
        if (!eqlNameLists(node.sets, subset.sets)) continue;
        const text = node.label orelse node.id;
        if (text.len == 0) continue;
        const node_style = resolveStyle(model, &.{node.id});
        try lines.append(arena, .{
            .text = text,
            .size = font_size * note_font_scale,
            .color = node_style.color,
            .bold = node_style.bold,
        });
    }
    return lines.toOwnedSlice(arena);
}

fn resolveStyle(model: Model, targets: []const []const u8) RegionStyle {
    var style: RegionStyle = .{};
    for (model.styles) |declared| {
        if (!eqlNameLists(declared.targets, targets)) continue;
        for (declared.props) |prop| applyStyleProp(&style, prop);
    }
    return style;
}

fn applyStyleProp(style: *RegionStyle, prop: StyleProp) void {
    if (std.ascii.eqlIgnoreCase(prop.key, "fill")) {
        if (parseColor(prop.value)) |color| style.fill = color;
    } else if (std.ascii.eqlIgnoreCase(prop.key, "color")) {
        if (parseColor(prop.value)) |color| style.color = color;
    } else if (std.ascii.eqlIgnoreCase(prop.key, "stroke")) {
        if (parseColor(prop.value)) |color| style.stroke = color;
    } else if (std.ascii.eqlIgnoreCase(prop.key, "stroke-width")) {
        if (parseLength(prop.value)) |width| style.stroke_width = width;
    } else if (std.ascii.eqlIgnoreCase(prop.key, "fill-opacity")) {
        if (parseAlpha(prop.value)) |alpha| style.fill_opacity = alpha;
    } else if (std.ascii.eqlIgnoreCase(prop.key, "font-weight")) {
        style.bold = isBoldWeight(prop.value);
    }
}

fn parseLength(raw: []const u8) ?f32 {
    var text = mem.trim(u8, raw, " \t");
    if (text.len >= 2 and std.ascii.eqlIgnoreCase(text[text.len - 2 ..], "px")) {
        text = mem.trimEnd(u8, text[0 .. text.len - 2], " \t");
    }
    const value = std.fmt.parseFloat(f32, text) catch return null;
    if (!math.isFinite(value) or value < 0) return null;
    return value;
}

fn parseAlpha(raw: []const u8) ?f32 {
    const value = std.fmt.parseFloat(f32, mem.trim(u8, raw, " \t")) catch return null;
    if (!math.isFinite(value)) return null;
    return @max(0, @min(1, value));
}

fn isBoldWeight(raw: []const u8) bool {
    const text = mem.trim(u8, raw, " \t");
    if (std.ascii.eqlIgnoreCase(text, "bold")) return true;
    const numeric = std.fmt.parseFloat(f32, text) catch return false;
    return numeric >= 600;
}

// ---------------------------------------------------------------------------
// Scene emission

fn measureRegions(arena: Allocator, regions: []const Region, opts: Options) ![]RegionBox {
    const boxes = try arena.alloc(RegionBox, regions.len);
    for (regions, 0..) |region, index| {
        var max_w: f32 = 0;
        var total_h: f32 = 0;
        for (region.lines) |line| {
            const width = opts.measurer.width(line.text, line.size, .{ .bold = line.bold });
            max_w = @max(max_w, width);
            total_h += line.size * line_height;
        }
        boxes[index] = .{ .w = max_w, .h = total_h };
    }
    return boxes;
}

fn computeScale(circles: []const Circle, regions: []const Region, boxes: []const RegionBox) f32 {
    var largest: f64 = 0;
    for (circles) |circle| largest = @max(largest, circle.r);
    const base: f64 = if (largest > 0) target_radius / largest else 1;
    var growth: f64 = 1;
    for (regions, boxes) |region, box| {
        if (!(region.spot.margin > 0) or region.lines.len == 0) continue;
        const w: f64 = box.w;
        const h: f64 = box.h;
        const need = @sqrt(w * w + h * h) / 2 + 4;
        const candidate = need / (region.spot.margin * base);
        if (candidate > growth) growth = @min(candidate, max_growth);
    }
    return @floatCast(base * growth);
}

fn computeFrame(
    model: Model,
    circles: []const Circle,
    regions: []const Region,
    boxes: []const RegionBox,
    scale: f32,
    opts: Options,
) !Frame {
    var min_x = math.inf(f64);
    var min_y = math.inf(f64);
    var max_x = -math.inf(f64);
    var max_y = -math.inf(f64);
    const scale64: f64 = scale;
    for (circles) |circle| {
        const cx = circle.x * scale64;
        const cy = circle.y * scale64;
        const radius = circle.r * scale64;
        min_x = @min(min_x, cx - radius);
        max_x = @max(max_x, cx + radius);
        min_y = @min(min_y, cy - radius);
        max_y = @max(max_y, cy + radius);
    }
    for (regions, boxes) |region, box| {
        if (region.lines.len == 0) continue;
        const cx = region.spot.x * scale64;
        const cy = region.spot.y * scale64;
        const half_w: f64 = @as(f64, box.w) / 2 + text_pad;
        const half_h: f64 = @as(f64, box.h) / 2 + text_pad;
        min_x = @min(min_x, cx - half_w);
        max_x = @max(max_x, cx + half_w);
        min_y = @min(min_y, cy - half_h);
        max_y = @max(max_y, cy + half_h);
    }
    if (!(min_x <= max_x) or !(min_y <= max_y)) return error.InvalidGeometry;
    const th = opts.theme;
    const title_size = th.font_size + title_size_delta;
    const title_width: f64 = if (model.title) |title|
        opts.measurer.width(title, title_size, .{ .bold = true })
    else
        0;
    const content_w = max_x - min_x;
    const inner_w = @max(content_w, title_width);
    const content_h = max_y - min_y;
    const pad: f64 = th.diagram_padding;
    const title_band: f32 = if (model.title != null)
        title_size * th.label_line_height + title_gap
    else
        0;
    const width_f = @ceil(inner_w + 2 * pad);
    const height_f = @ceil(@as(f64, title_band) + content_h + 2 * pad);
    if (!math.isFinite(width_f) or !math.isFinite(height_f)) return error.InvalidGeometry;
    if (width_f <= 0 or height_f <= 0) return error.InvalidGeometry;
    return .{
        .width = @floatCast(width_f),
        .height = @floatCast(height_f),
        .ox = pad + (inner_w - content_w) / 2 - min_x,
        .oy = pad + @as(f64, title_band) - min_y,
        .title_band = title_band,
    };
}

fn emitScene(
    arena: Allocator,
    model: Model,
    info: SetInfo,
    circles: []const Circle,
    regions: []const Region,
    opts: Options,
) !scene.Scene {
    const th = opts.theme;
    const boxes = try measureRegions(arena, regions, opts);
    const scale = computeScale(circles, regions, boxes);
    const frame = try computeFrame(model, circles, regions, boxes, scale, opts);
    const total = countItems(model, circles, regions);
    const items = try arena.alloc(scene.Item, total);
    var index: usize = 0;
    if (model.title) |title| {
        const title_size = th.font_size + title_size_delta;
        items[index] = .{ .text = .{
            .pos = .{
                .x = frame.width / 2,
                .y = th.diagram_padding + (frame.title_band - title_gap) / 2,
            },
            .text = title,
            .size = title_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        index += 1;
    }
    emitCircles(items, &index, circles, regions, info.names, scale, frame);
    emitBackdrops(items, &index, regions, boxes, scale, frame);
    emitTexts(items, &index, regions, boxes, scale, frame, opts);
    std.debug.assert(index == total);
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = frame.width, .h = frame.height },
        .items = items,
        .background = th.background,
        .font_family = th.font_family,
        .title = model.title,
    };
}

fn countItems(model: Model, circles: []const Circle, regions: []const Region) usize {
    var total: usize = if (model.title != null) 1 else 0;
    total += circles.len;
    for (regions) |region| {
        total += region.lines.len;
        if (hasBackdrop(region)) total += 1;
    }
    return total;
}

fn hasBackdrop(region: Region) bool {
    return region.lines.len > 0 and region.sets.len > 1 and region.style.fill != null;
}

fn inlineStyle(regions: []const Region, name: []const u8) RegionStyle {
    for (regions) |region| {
        if (region.sets.len == 1 and mem.eql(u8, region.sets[0], name)) return region.style;
    }
    return .{};
}

const CirclePaint = struct {
    fill: scene.Color,
    stroke: scene.Color,
    stroke_width: f32,
};

fn emitCircles(
    items: []scene.Item,
    index: *usize,
    circles: []const Circle,
    regions: []const Region,
    names: []const []const u8,
    scale: f32,
    frame: Frame,
) void {
    const scale64: f64 = scale;
    for (circles, 0..) |circle, set_index| {
        const base = palette[set_index % palette.len];
        const paint = circleStyle(regions, names[set_index], base);
        const cx = circle.x * scale64 + frame.ox;
        const cy = circle.y * scale64 + frame.oy;
        const radius = circle.r * scale64;
        items[index.*] = .{ .ellipse = .{
            .rect = .{
                .x = @floatCast(cx - radius),
                .y = @floatCast(cy - radius),
                .w = @floatCast(radius * 2),
                .h = @floatCast(radius * 2),
            },
            .paint = .{
                .fill = paint.fill,
                .stroke = paint.stroke,
                .stroke_width = paint.stroke_width,
            },
        } };
        index.* += 1;
    }
}

fn circleStyle(regions: []const Region, name: []const u8, palette_color: scene.Color) CirclePaint {
    const style = inlineStyle(regions, name);
    return .{
        .fill = if (style.fill) |fill|
            withAlpha(fill, style.fill_opacity orelse fill.a)
        else
            withAlpha(palette_color, alpha_circle),
        .stroke = style.stroke orelse palette_color,
        .stroke_width = style.stroke_width orelse 1.5,
    };
}

fn emitBackdrops(
    items: []scene.Item,
    index: *usize,
    regions: []const Region,
    boxes: []const RegionBox,
    scale: f32,
    frame: Frame,
) void {
    const scale64: f64 = scale;
    for (regions, boxes) |region, box| {
        if (!hasBackdrop(region)) continue;
        const fill = region.style.fill.?;
        const color = withAlpha(fill, region.style.fill_opacity orelse fill.a);
        const cx = region.spot.x * scale64 + frame.ox;
        const cy = region.spot.y * scale64 + frame.oy;
        const half_w = @as(f64, box.w) / 2 + 4;
        const half_h = @as(f64, box.h) / 2 + 2;
        items[index.*] = .{ .rect = .{
            .rect = .{
                .x = @floatCast(cx - half_w),
                .y = @floatCast(cy - half_h),
                .w = @floatCast(half_w * 2),
                .h = @floatCast(half_h * 2),
            },
            .radius = 4,
            .paint = .{ .fill = color },
        } };
        index.* += 1;
    }
}

fn emitTexts(
    items: []scene.Item,
    index: *usize,
    regions: []const Region,
    boxes: []const RegionBox,
    scale: f32,
    frame: Frame,
    opts: Options,
) void {
    const th = opts.theme;
    const scale64: f64 = scale;
    for (regions, boxes) |region, box| {
        if (region.lines.len == 0) continue;
        const cx: f32 = @floatCast(region.spot.x * scale64 + frame.ox);
        const cy: f32 = @floatCast(region.spot.y * scale64 + frame.oy);
        const default_color = defaultTextColor(region, th.text_color);
        var cursor = cy - box.h / 2;
        for (region.lines) |line| {
            const height = line.size * line_height;
            items[index.*] = .{ .text = .{
                .pos = .{ .x = cx, .y = cursor + height / 2 },
                .text = line.text,
                .size = line.size,
                .anchor = .middle,
                .baseline = .middle,
                .weight = if (line.bold) .bold else .normal,
                .color = line.color orelse default_color,
            } };
            index.* += 1;
            cursor += height;
        }
    }
}

fn defaultTextColor(region: Region, fallback: scene.Color) scene.Color {
    if (region.style.fill) |fill| {
        return inkOn(withAlpha(fill, region.style.fill_opacity orelse fill.a), fallback);
    }
    return fallback;
}

fn inkOn(background: scene.Color, fallback: scene.Color) scene.Color {
    const alpha = background.a;
    const r = (@as(f32, @floatFromInt(background.r)) * alpha + 255.0 * (1 - alpha)) / 255.0;
    const g = (@as(f32, @floatFromInt(background.g)) * alpha + 255.0 * (1 - alpha)) / 255.0;
    const b = (@as(f32, @floatFromInt(background.b)) * alpha + 255.0 * (1 - alpha)) / 255.0;
    const luminance = 0.299 * r + 0.587 * g + 0.114 * b;
    if (luminance < 0.45) return .{ .r = 0xFF, .g = 0xFF, .b = 0xFF };
    return fallback;
}

// ---------------------------------------------------------------------------
// Style color parsing

fn hex(rgb: u24) scene.Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
    };
}

fn withAlpha(color: scene.Color, alpha: f32) scene.Color {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = alpha };
}

fn parseColor(raw: []const u8) ?scene.Color {
    const text = mem.trim(u8, raw, " \t");
    if (text.len == 0) return null;
    if (text[0] == '#') return parseHexColor(text);
    if (startsWithIgnoreCase(text, "rgb(") or startsWithIgnoreCase(text, "rgba(")) {
        return parseFunctionColor(text);
    }
    return namedColor(text);
}

fn parseHexColor(text: []const u8) ?scene.Color {
    const digits = text[1..];
    if (digits.len != 3 and digits.len != 4 and digits.len != 6 and digits.len != 8) return null;
    var values: [4]u8 = .{ 0, 0, 0, 0xFF };
    if (digits.len <= 4) {
        var index: usize = 0;
        while (index < digits.len) : (index += 1) {
            const nibble = hexDigit(digits[index]) orelse return null;
            values[index] = nibble * 17;
        }
    } else {
        var index: usize = 0;
        const pairs = digits.len / 2;
        while (index < pairs) : (index += 1) {
            const high = hexDigit(digits[index * 2]) orelse return null;
            const low = hexDigit(digits[index * 2 + 1]) orelse return null;
            values[index] = high * 16 + low;
        }
    }
    return .{
        .r = values[0],
        .g = values[1],
        .b = values[2],
        .a = @as(f32, @floatFromInt(values[3])) / 255.0,
    };
}

fn hexDigit(byte: u8) ?u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => null,
    };
}

fn parseFunctionColor(text: []const u8) ?scene.Color {
    const open = mem.findScalar(u8, text, '(') orelse return null;
    const close = mem.findScalarPos(u8, text, open, ')') orelse return null;
    const body = text[open + 1 .. close];
    var parts: [4]f64 = .{ 0, 0, 0, 1 };
    var count: usize = 0;
    var start: usize = 0;
    var index: usize = 0;
    while (index <= body.len) : (index += 1) {
        if (index != body.len and body[index] != ',') continue;
        if (count >= parts.len) return null;
        const piece = mem.trim(u8, body[start..index], " \t");
        parts[count] = std.fmt.parseFloat(f64, piece) catch return null;
        if (!math.isFinite(parts[count])) return null;
        count += 1;
        start = index + 1;
    }
    if (count != 3 and count != 4) return null;
    return .{
        .r = @intFromFloat(@max(0, @min(255, @round(parts[0])))),
        .g = @intFromFloat(@max(0, @min(255, @round(parts[1])))),
        .b = @intFromFloat(@max(0, @min(255, @round(parts[2])))),
        .a = @floatCast(@max(0, @min(1, parts[3]))),
    };
}

const NamedColor = struct {
    name: []const u8,
    value: u24,
};

const named_colors = [_]NamedColor{
    .{ .name = "black", .value = 0x000000 },
    .{ .name = "white", .value = 0xFFFFFF },
    .{ .name = "red", .value = 0xFF0000 },
    .{ .name = "green", .value = 0x008000 },
    .{ .name = "blue", .value = 0x0000FF },
    .{ .name = "yellow", .value = 0xFFFF00 },
    .{ .name = "orange", .value = 0xFFA500 },
    .{ .name = "purple", .value = 0x800080 },
    .{ .name = "gray", .value = 0x808080 },
    .{ .name = "grey", .value = 0x808080 },
    .{ .name = "gold", .value = 0xFFD700 },
    .{ .name = "pink", .value = 0xFFC0CB },
    .{ .name = "cyan", .value = 0x00FFFF },
    .{ .name = "lime", .value = 0x00FF00 },
    .{ .name = "navy", .value = 0x000080 },
    .{ .name = "teal", .value = 0x008080 },
    .{ .name = "silver", .value = 0xC0C0C0 },
    .{ .name = "maroon", .value = 0x800000 },
    .{ .name = "olive", .value = 0x808000 },
    .{ .name = "brown", .value = 0xA52A2A },
};

fn namedColor(text: []const u8) ?scene.Color {
    for (named_colors) |entry| {
        if (std.ascii.eqlIgnoreCase(text, entry.name)) return hex(entry.value);
    }
    return null;
}

// ---------------------------------------------------------------------------
// Entry point

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

// ---------------------------------------------------------------------------
// Tests

const docs_venn_0 = "venn-beta\n  title What makes a good feature\n  set Desirable\n" ++
    "  set Feasible\n  set Viable\n  union Desirable,Feasible[\"Buildable\"]\n" ++
    "  union Feasible,Viable[\"Sustainable\"]\n  union Desirable,Viable[\"Marketable\"]\n" ++
    "  union Desirable,Feasible,Viable[\"Ship it\"]\n";

const docs_venn_1 = "---\nconfig:\n  theme: default\n  look: classic\n---\n" ++
    "venn-beta\n  title What makes a good feature\n  set Desirable\n  set Feasible\n" ++
    "  set Viable\n  union Desirable,Feasible[\"Buildable\"]\n" ++
    "  union Feasible,Viable[\"Sustainable\"]\n  union Desirable,Viable[\"Marketable\"]\n" ++
    "  union Desirable,Feasible,Viable[\"Ship it\"]\n";

const docs_venn_2 = "venn-beta\n  title \"Team overlap\"\n  set Frontend\n  set Backend\n" ++
    "  union Frontend,Backend[\"APIs\"]\n";

const docs_venn_3 = "venn-beta\n  set A[\"Alpha\"]\n  set B[\"Beta\"]\n  union A,B[\"AB\"]\n";

const docs_venn_4 = "venn-beta\n  set Desirable\n  set Feasible\n  set Viable\n" ++
    "  union Desirable,Feasible,Viable[\"Innovation\"]\n";

const docs_venn_5 = "venn-beta\n  set A[\"Alpha\"]:20\n  set B[\"Beta\"]:12\n" ++
    "  union A,B[\"AB\"]:3\n";

const docs_venn_6 = "venn-beta\n  set A[\"Frontend\"]\n    text A1[\"React\"]\n" ++
    "    text A2[\"Design Systems\"]\n  set B[\"Backend\"]\n" ++
    "    text B1[\"API\"]\n" ++
    "  union A,B[\"Shared\"]\n" ++
    "    text AB1[\"OpenAPI\"]\n";

const docs_venn_7 = "venn-beta\n  set A[\"Alpha\"]:20\n    text A1[\"React\"]\n" ++
    "    text A2[\"Design Systems\"]\n  set B[\"Beta\"]:12\n  union A,B[\"AB\"]:3\n" ++
    "  style A fill:#ff6b6b\n  style A,B color:#333\n  style A1 color:red\n";

const docs_all = [_][]const u8{
    docs_venn_0,
    docs_venn_1,
    docs_venn_2,
    docs_venn_3,
    docs_venn_4,
    docs_venn_5,
    docs_venn_6,
    docs_venn_7,
};

fn stripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---\n")) return source;
    const rest = source[4..];
    const close = mem.find(u8, rest, "\n---\n") orelse return source;
    return rest[close + "\n---\n".len ..];
}

fn testArena() std.heap.ArenaAllocator {
    return .init(std.testing.allocator);
}

fn renderSvg(arena: Allocator, source: []const u8, opts: Options, buffer: []u8) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var writer: std.Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    return writer.buffered();
}

test "parse respects venn grammar defaults" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const model = try parse(arena, "venn-beta\n  title foo bar\n  set A\n  set B\n  union A,B\n");
    try std.testing.expectEqualStrings("foo bar", model.title.?);
    try std.testing.expectEqual(@as(usize, 3), model.subsets.len);
    try std.testing.expectEqual(@as(f64, 10), model.subsets[0].size);
    try std.testing.expectEqual(@as(f64, 10), model.subsets[1].size);
    try std.testing.expectEqual(@as(f64, 2.5), model.subsets[2].size);
    try std.testing.expect(model.subsets[2].label == null);
    try std.testing.expectEqualStrings("A", model.subsets[2].sets[0]);
    try std.testing.expectEqualStrings("B", model.subsets[2].sets[1]);
}

test "parse labels, sizes, quoted identifiers, and styles" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "venn-beta\n" ++
        "  title foo bar\n" ++
        "  set A[\"Alpha\"]:20\n" ++
        "  set \"B B\":12\n" ++
        "  set C[Gamma]:30\n" ++
        "  union A,\"B B\"[\"AB\"]:5.3\n" ++
        "  union C,A,\"B B\":1\n" ++
        "  union A,C[  spaced  ]\n" ++
        "  text A1[\"foo bar\"]\n" ++
        "  style A fill:#ff6b6b, color:#333\n" ++
        "  style A,C fill:rgb(255, 0, 128)\n" ++
        "  style A fill:rgba(255, 0, 128, 0.5)\n" ++
        "  style A1 color:red\n";
    const model = try parse(arena, source);
    try std.testing.expectEqual(@as(usize, 6), model.subsets.len);
    try std.testing.expectEqualStrings("Alpha", model.subsets[0].label.?);
    try std.testing.expectEqual(@as(f64, 20), model.subsets[0].size);
    try std.testing.expectEqualStrings("B B", model.subsets[1].sets[0]);
    try std.testing.expectEqualStrings("Gamma", model.subsets[2].label.?);
    try std.testing.expectEqualStrings("AB", model.subsets[3].label.?);
    try std.testing.expectEqual(@as(f64, 5.3), model.subsets[3].size);
    try std.testing.expectEqualStrings("A", model.subsets[4].sets[0]);
    try std.testing.expectEqualStrings("B B", model.subsets[4].sets[1]);
    try std.testing.expectEqualStrings("C", model.subsets[4].sets[2]);
    try std.testing.expectEqualStrings("spaced", model.subsets[5].label.?);
    try std.testing.expectEqual(@as(usize, 1), model.text_nodes.len);
    try std.testing.expectEqualStrings("A1", model.text_nodes[0].id);
    try std.testing.expectEqualStrings("foo bar", model.text_nodes[0].label.?);
    try std.testing.expectEqual(@as(usize, 4), model.styles.len);
    try std.testing.expectEqual(@as(usize, 2), model.styles[0].props.len);
    try std.testing.expectEqualStrings("fill", model.styles[0].props[0].key);
    try std.testing.expectEqualStrings("#ff6b6b", model.styles[0].props[0].value);
    try std.testing.expectEqualStrings("rgb(255, 0, 128)", model.styles[1].props[0].value);
    try std.testing.expectEqualStrings("rgba(255, 0, 128, 0.5)", model.styles[2].props[0].value);
}

test "parse indented text nodes and errors" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "venn-beta\n  set A[\"Frontend\"]\n    text A1\n    text A2\n" ++
        "  set B\n    text B1\n  union A,B\n    text AB1[\"shared note\"]\n";
    const model = try parse(arena, source);
    try std.testing.expectEqual(@as(usize, 4), model.text_nodes.len);
    try std.testing.expectEqualStrings("A", model.text_nodes[0].sets[0]);
    try std.testing.expect(model.text_nodes[0].label == null);
    try std.testing.expectEqualStrings("shared note", model.text_nodes[3].label.?);
    try std.testing.expectEqualStrings("A", model.text_nodes[3].sets[0]);
    try std.testing.expectEqualStrings("B", model.text_nodes[3].sets[1]);

    try std.testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try std.testing.expectError(error.NoSets, parse(arena, "venn-beta\n"));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "venn-beta\n  set A,B\n"));
    try std.testing.expectError(error.UnionTooFew, parse(arena, "venn-beta\n  union A\n"));
    try std.testing.expectError(
        error.UnknownSet,
        parse(arena, "venn-beta\n  set Foo\n  union Foo,Buz\n"),
    );
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "venn-beta\n  text X\n"));
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "venn-beta\n  set A\n  style A fill\n"),
    );
    try std.testing.expectError(
        error.InvalidNumber,
        parse(arena, "venn-beta\n  set A:abc\n"),
    );
}

test "parse renders docs examples with expected labels" {
    const expected = [_][]const []const u8{
        &.{ "Buildable", "Sustainable", "Marketable", "Ship it", "Desirable" },
        &.{ "Buildable", "Ship it" },
        &.{ "Team overlap", "Frontend", "Backend", "APIs" },
        &.{ "Alpha", "Beta", "AB" },
        &.{"Innovation"},
        &.{ "Alpha", "Beta", "AB" },
        &.{ "React", "Design Systems", "API", "Shared", "OpenAPI" },
        &.{ "React", "Design Systems", "AB", "#ff6b6b", "#ff0000" },
    };
    for (docs_all, expected) |source, needles| {
        var state = testArena();
        defer state.deinit();
        const arena = state.allocator();
        var buffer: [32 * 1024]u8 = undefined;
        const svg = try renderSvg(arena, stripFrontmatter(source), .{}, &buffer);
        try std.testing.expectStringStartsWith(svg, "<svg ");
        try std.testing.expectStringEndsWith(svg, "</g></svg>");
        try std.testing.expect(mem.find(u8, svg, "NaN") == null);
        try std.testing.expect(mem.find(u8, svg, "inf") == null);
        for (needles) |needle| {
            if (mem.find(u8, svg, needle) == null) {
                std.debug.print("missing '{s}' in:\n{s}\n", .{ needle, svg });
                return error.TestUnexpectedResult;
            }
        }
        var again: [32 * 1024]u8 = undefined;
        const second = try renderSvg(arena, stripFrontmatter(source), .{}, &again);
        try std.testing.expectEqualStrings(svg, second);
    }
}

test "docs corpus has eight examples that all parse" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const data = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "corpus/mermaid-12.1.0/docs/venn-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{});
    const items = parsed.array.items;
    try std.testing.expectEqual(@as(usize, 8), items.len);
    for (items) |item| {
        const model = try parse(arena, stripFrontmatter(item.string));
        try std.testing.expect(model.subsets.len >= 1);
    }
}

test "styles drive circle fill and label colors" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "venn-beta\n  set A[\"Alpha\"]:20\n  set B[\"Beta\"]:12\n" ++
        "  union A,B[\"AB\"]:3\n  style A fill:#102030\n  style A,B fill:gold, color:#00ff00\n" ++
        "  style A1 color:red\n";
    var buffer: [32 * 1024]u8 = undefined;
    const svg = try renderSvg(arena, source, .{}, &buffer);
    try std.testing.expect(mem.find(u8, svg, "fill=\"#102030\"") != null);
    try std.testing.expect(mem.find(u8, svg, "fill=\"#ffd700\"") != null);
    try std.testing.expect(mem.find(u8, svg, "fill=\"#00ff00\"") != null);
    const sc = try renderScene(arena, source, .{});
    var found_dark_text = false;
    for (sc.items) |item| {
        if (item == .text) {
            if (mem.eql(u8, item.text.text, "Alpha")) {
                try std.testing.expectEqual(@as(u8, 0xFF), item.text.color.r);
                found_dark_text = true;
            }
        }
    }
    try std.testing.expect(found_dark_text);
}

test "color parser handles hex, functions, and names" {
    try std.testing.expectEqual(@as(u8, 0x11), parseColor("#123").?.r);
    try std.testing.expectEqual(@as(u8, 0x22), parseColor("#123").?.g);
    try std.testing.expectEqual(@as(u8, 0x33), parseColor("#123").?.b);
    try std.testing.expectEqual(@as(u8, 0xAB), parseColor("#aBcDeF").?.r);
    try std.testing.expectEqual(@as(f32, 1.0), parseColor("gold").?.a);
    try std.testing.expectEqual(@as(u8, 0xFF), parseColor("red").?.r);
    const rgba = parseColor("rgba(255, 0, 128, 0.5)").?;
    try std.testing.expectEqual(@as(u8, 255), rgba.r);
    try std.testing.expectEqual(@as(u8, 0), rgba.g);
    try std.testing.expectEqual(@as(u8, 128), rgba.b);
    try std.testing.expectEqual(@as(f32, 0.5), rgba.a);
    try std.testing.expect(parseColor("not-a-color") == null);
    try std.testing.expect(parseColor("#12") == null);
    try std.testing.expect(parseColor("rgb(1, 2)") == null);
}

fn checkFiniteItems(sc: scene.Scene) !void {
    const box = sc.view_box;
    try std.testing.expect(box.isFinite());
    try std.testing.expect(box.w > 0);
    try std.testing.expect(box.h > 0);
    for (sc.items) |item| {
        switch (item) {
            .rect => |rect| {
                try std.testing.expect(rect.rect.isFinite());
                try std.testing.expect(rect.rect.x >= box.x);
                try std.testing.expect(rect.rect.y >= box.y);
                try std.testing.expect(rect.rect.x + rect.rect.w <= box.x + box.w + 0.01);
                try std.testing.expect(rect.rect.y + rect.rect.h <= box.y + box.h + 0.01);
            },
            .ellipse => |ellipse| {
                try std.testing.expect(ellipse.rect.isFinite());
                try std.testing.expect(ellipse.rect.x >= box.x);
                try std.testing.expect(ellipse.rect.y >= box.y);
                try std.testing.expect(ellipse.rect.x + ellipse.rect.w <= box.x + box.w + 0.01);
                try std.testing.expect(ellipse.rect.y + ellipse.rect.h <= box.y + box.h + 0.01);
            },
            .text => |text| {
                try std.testing.expect(text.pos.isFinite());
                try std.testing.expect(text.pos.x >= box.x);
                try std.testing.expect(text.pos.x <= box.x + box.w);
                try std.testing.expect(text.pos.y >= box.y);
                try std.testing.expect(text.pos.y <= box.y + box.h);
            },
            .path => return error.TestUnexpectedResult,
        }
    }
}

test "geometry stays inside the view box for docs and larger inputs" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    for (docs_all) |source| {
        const sc = try renderScene(arena, stripFrontmatter(source), .{});
        try checkFiniteItems(sc);
    }
    const four = "venn-beta\n  set A\n  set B\n  set C\n  set D\n  union A,B[\"AB\"]\n" ++
        "  union A,B,C[\"ABC\"]\n";
    try checkFiniteItems(try renderScene(arena, four, .{}));
    const one = "venn-beta\n  set Only\n";
    try checkFiniteItems(try renderScene(arena, one, .{}));
}

test "fifty sets with overlapping unions stay finite" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "venn-beta\n  title Large\n");
    for (0..50) |index| {
        try source.print(arena, "  set S{d}\n", .{index});
    }
    for (0..49) |index| {
        try source.print(
            arena,
            "  union S{d},S{d}[\"U{d}\"]\n",
            .{ index, index + 1, index },
        );
    }
    const sc = try renderScene(arena, source.items, .{});
    try checkFiniteItems(sc);
    var text_count: usize = 0;
    var ellipse_count: usize = 0;
    for (sc.items) |item| {
        if (item == .text) text_count += 1;
        if (item == .ellipse) ellipse_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 50), ellipse_count);
    // 1 title + 50 set labels + 49 union labels.
    try std.testing.expectEqual(@as(usize, 100), text_count);
}

test "single set and empty text edge cases" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var buffer: [8192]u8 = undefined;
    const svg = try renderSvg(arena, "venn-beta\n  set Only[\"Only Set\"]\n", .{}, &buffer);
    try std.testing.expect(mem.find(u8, svg, ">Only Set</text>") != null);
    try std.testing.expect(mem.find(u8, svg, "<ellipse ") != null);
    try std.testing.expectError(error.NoSets, renderScene(arena, "venn-beta\n", .{}));
}
