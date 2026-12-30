//! Wardley map: parser, model, and layout.
//!
//! Syntax follows the `wardley-beta` diagram from `mermaid@12.1.0`: an optional
//! `title`, `accTitle:`/`accDescr:`, `size [w, h]`, custom `evolution` stages
//! (`A -> B -> C -> D`, `A@0.25 -> B@0.5 -> ...`, dual labels `A / B`), `anchor`,
//! `component` (with `label [dx, dy]`, sourcing decorators `(build)`, `(buy)`,
//! `(outsource)`, `(market)`, and `(inertia)` or bare `inertia`), `evolve`,
//! `pipeline Parent { component ... }`, `note "text" [v, e]`, `annotations`
//! with numbered `annotation` rows, `accelerator`/`deaccelerator` forces, and
//! links (`->`, `-->`, `-.->`, `>`, `+>`, `+<`, `+<>`, `+'label'>` and
//! `; label`). Coordinates are `[visibility, evolution]`, written as 0..1
//! fractions or 0..100 percentages. Inline `%%` comments are stripped here.
//!
//! The model is arena-owned: `parse` allocates node, link, pipeline, note,
//! annotation, and force slices plus combined stage names and pipeline
//! component ids in `arena`; other strings borrow `text`. Keep `text` and the
//! arena alive while the model or a scene built from it is used. `layout`
//! allocates scene items, wrapped text lines, and path ops in `arena`.
//! `scene` and `svg` own no memory.
//!
//! Layout draws the 2D map with evolution across (four stage bands, genesis on
//! the left) and visibility up, light alternating stage bands, gridlines,
//! labelled axes, stage labels, boxed nodes, dependency/accelerator/
//! deaccelerator/influence links, evolution arrows, pipeline bars, note and
//! annotation boxes, force banners, and a title. Node boxes are nudged apart
//! when their mapped positions collide. The canvas defaults to 900x600, is
//! driven by `size [w, h]`, and grows when labels extend past it.

const std = @import("std");
const ascii = std.ascii;
const print = std.debug.print;
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");
const text_metrics = @import("../text.zig");
const Theme = @import("../theme.zig").Theme;

const default_stages = [_][]const u8{ "Genesis", "Custom Built", "Product", "Commodity" };
const max_stages: usize = 32;
const default_width: f32 = 900;
const default_height: f32 = 600;
const min_width: f32 = 420;
const min_height: f32 = 320;
const max_dimension: f32 = 10_000;
const plot_left: f32 = 72;
const plot_right: f32 = 48;
const plot_bottom: f32 = 74;
const top_padding: f32 = 14;
const output_padding: f32 = 8;
const grid_fractions = [_]f32{ 0.25, 0.5, 0.75 };
const tick_values = [_]f32{ 0, 0.25, 0.5, 0.75, 1.0 };
const tick_labels = [_][]const u8{ "0%", "25%", "50%", "75%", "100%" };

const dash_grid = [_]f32{ 2, 5 };
const dash_stage = [_]f32{ 5, 5 };
const dash_link = [_]f32{ 5, 4 };
const dash_trend = [_]f32{ 4, 4 };
const dash_market = [_]f32{ 4, 2 };
const dash_pipeline = [_]f32{ 4, 3 };

pub const Size = struct {
    width: f32,
    height: f32,
};

pub const Stage = struct {
    name: []const u8,
    /// Right edge of the band in 0..1 when the source gives a custom width.
    boundary: ?f32 = null,
};

pub const NodeKind = enum { anchor, component, pipeline_component };

pub const SourceStrategy = enum { build, buy, outsource, market };

pub const LabelOffset = struct {
    dx: f32,
    dy: f32,
};

pub const Node = struct {
    id: []const u8,
    label: []const u8,
    /// Mapped visibility coordinate in 0..1; layout maps 0 to the bottom.
    visibility: f32,
    /// Mapped evolution coordinate in 0..1; layout maps 0 to the left.
    evolution: f32,
    kind: NodeKind,
    label_offset: ?LabelOffset,
    inertia: bool,
    strategy: ?SourceStrategy,
    pipeline_parent: bool,

    pub fn init(id: []const u8, label: []const u8, visibility: f32, evolution: f32) Node {
        return .{
            .id = id,
            .label = label,
            .visibility = visibility,
            .evolution = evolution,
            .kind = .component,
            .label_offset = null,
            .inertia = false,
            .strategy = null,
            .pipeline_parent = false,
        };
    }
};

pub const LinkFlow = enum { dependency, forward, backward, bidirectional };

pub const Link = struct {
    source: []const u8,
    target: []const u8,
    flow: LinkFlow,
    dashed: bool,
    label: ?[]const u8,

    pub fn init(source: []const u8, target: []const u8) Link {
        return .{
            .source = source,
            .target = target,
            .flow = .dependency,
            .dashed = false,
            .label = null,
        };
    }
};

pub const Evolve = struct {
    node_id: []const u8,
    target: f32,
};

pub const Pipeline = struct {
    parent_id: []const u8,
    component_ids: []const []const u8,
};

pub const Note = struct {
    text: []const u8,
    visibility: f32,
    evolution: f32,
};

pub const MapPoint = struct {
    visibility: f32,
    evolution: f32,
};

pub const Annotation = struct {
    number: u32,
    point: MapPoint,
    text: []const u8,
};

pub const Force = struct {
    name: []const u8,
    visibility: f32,
    evolution: f32,
};

pub const Model = struct {
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    size: ?Size,
    stages: []const Stage,
    nodes: []const Node,
    links: []const Link,
    evolves: []const Evolve,
    pipelines: []const Pipeline,
    notes: []const Note,
    annotations_box: ?MapPoint,
    annotations: []const Annotation,
    accelerators: []const Force,
    deaccelerators: []const Force,

    pub const empty: Model = .{
        .title = null,
        .acc_title = null,
        .acc_descr = null,
        .size = null,
        .stages = &.{},
        .nodes = &.{},
        .links = &.{},
        .evolves = &.{},
        .pipelines = &.{},
        .notes = &.{},
        .annotations_box = null,
        .annotations = &.{},
        .accelerators = &.{},
        .deaccelerators = &.{},
    };
};

const ComponentDecl = struct {
    name: []const u8,
    visibility: f32,
    evolution: f32,
    label_offset: ?LabelOffset = null,
    strategy: ?SourceStrategy = null,
    inertia: bool = false,
};

const PipelineComponentDecl = struct {
    name: []const u8,
    evolution: f32,
    label_offset: ?LabelOffset = null,
};

const PipelineDecl = struct {
    parent: []const u8,
    components: []const PipelineComponentDecl,
};

const RawEvolve = struct {
    component: []const u8,
    target: f32,
};

const LineIterator = struct {
    rest: []const u8,

    fn next(self: *LineIterator) ?[]const u8 {
        if (self.rest.len == 0) return null;
        const end = mem.findScalar(u8, self.rest, '\n') orelse self.rest.len;
        var line = self.rest[0..end];
        self.rest = if (end < self.rest.len) self.rest[end + 1 ..] else "";
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        return line;
    }
};

fn trimSpace(raw: []const u8) []const u8 {
    return mem.trim(u8, raw, " \t");
}

fn isSpaceByte(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n';
}

fn stripComment(line: []const u8) []const u8 {
    var quote: u8 = 0;
    var index: usize = 0;
    while (index + 1 < line.len) : (index += 1) {
        const byte = line[index];
        if (quote != 0) {
            if (byte == '\\') {
                index += 1;
                continue;
            }
            if (byte == quote) quote = 0;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            quote = byte;
            continue;
        }
        if (byte == '%' and line[index + 1] == '%') return line[0..index];
    }
    return line;
}

fn keywordRest(line: []const u8, keyword: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, keyword)) return null;
    if (line.len == keyword.len) return "";
    const next = line[keyword.len];
    if (next != ' ' and next != '\t') return null;
    return trimSpace(line[keyword.len..]);
}

fn accColonRest(line: []const u8, keyword: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, keyword)) return null;
    var index = keyword.len;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) index += 1;
    if (index >= line.len or line[index] != ':') return null;
    return trimSpace(line[index + 1 ..]);
}

fn accBlockStart(line: []const u8, keyword: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, keyword)) return null;
    var index = keyword.len;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) index += 1;
    if (index >= line.len or line[index] != '{') return null;
    return trimSpace(line[index + 1 ..]);
}

fn findCharOutsideQuotes(raw: []const u8, needle: u8) ?usize {
    var quote: u8 = 0;
    var index: usize = 0;
    while (index < raw.len) : (index += 1) {
        const byte = raw[index];
        if (quote != 0) {
            if (byte == '\\') {
                index += 1;
                continue;
            }
            if (byte == quote) quote = 0;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            quote = byte;
            continue;
        }
        if (byte == needle) return index;
    }
    return null;
}

fn findArrowOutsideQuotes(raw: []const u8) ?usize {
    var quote: u8 = 0;
    var index: usize = 0;
    while (index + 1 < raw.len) : (index += 1) {
        const byte = raw[index];
        if (quote != 0) {
            if (byte == '\\') {
                index += 1;
                continue;
            }
            if (byte == quote) quote = 0;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            quote = byte;
            continue;
        }
        if (byte == '-' and raw[index + 1] == '>') return index;
    }
    return null;
}

fn parseNumber(raw: []const u8) !f32 {
    const text = trimSpace(raw);
    if (text.len == 0) return error.InvalidNumber;
    const value = std.fmt.parseFloat(f32, text) catch return error.InvalidNumber;
    if (!math.isFinite(value)) return error.InvalidNumber;
    return value;
}

fn normalizeValue(value: f32) !f32 {
    if (!math.isFinite(value)) return error.InvalidCoordinate;
    const percent = if (value <= 1.0) value * 100.0 else value;
    if (percent <= 0.0) return 0.0;
    if (percent > 100.0) return error.InvalidCoordinate;
    return percent / 100.0;
}

const RawPair = struct {
    first: f32,
    second: f32,
    rest: []const u8,
};

fn parsePairRaw(raw: []const u8) !RawPair {
    const text = trimSpace(raw);
    if (text.len == 0 or text[0] != '[') return error.InvalidSyntax;
    const close = mem.findScalarPos(u8, text, 1, ']') orelse return error.InvalidSyntax;
    const inside = text[1..close];
    const comma = mem.findScalar(u8, inside, ',') orelse return error.InvalidSyntax;
    const first = try parseNumber(inside[0..comma]);
    const second = try parseNumber(inside[comma + 1 ..]);
    return .{ .first = first, .second = second, .rest = trimSpace(text[close + 1 ..]) };
}

const Coordinates = struct {
    visibility: f32,
    evolution: f32,
    rest: []const u8,
};

fn parseCoordinatePair(raw: []const u8) !Coordinates {
    const pair = try parsePairRaw(raw);
    return .{
        .visibility = try normalizeValue(pair.first),
        .evolution = try normalizeValue(pair.second),
        .rest = pair.rest,
    };
}

const SingleBracket = struct {
    value: f32,
    rest: []const u8,
};

fn parseBracketNumber(raw: []const u8) !SingleBracket {
    const text = trimSpace(raw);
    if (text.len == 0 or text[0] != '[') return error.InvalidSyntax;
    const close = mem.findScalarPos(u8, text, 1, ']') orelse return error.InvalidSyntax;
    const raw_value = try parseNumber(text[1..close]);
    return .{
        .value = try normalizeValue(raw_value),
        .rest = trimSpace(text[close + 1 ..]),
    };
}

const Quoted = struct {
    value: []const u8,
    rest: []const u8,
};

fn decodeString(arena: Allocator, inner: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < inner.len) : (index += 1) {
        const byte = inner[index];
        if (byte != '\\') {
            try out.append(arena, byte);
            continue;
        }
        index += 1;
        if (index >= inner.len) break;
        const decoded: u8 = switch (inner[index]) {
            'n' => '\n',
            't' => '\t',
            else => inner[index],
        };
        try out.append(arena, decoded);
    }
    return out.toOwnedSlice(arena);
}

fn parseQuoted(arena: Allocator, raw: []const u8) !Quoted {
    const text = trimSpace(raw);
    if (text.len == 0) return error.InvalidSyntax;
    const quote = text[0];
    if (quote != '"' and quote != '\'') return error.InvalidSyntax;
    var index: usize = 1;
    while (index < text.len) : (index += 1) {
        const byte = text[index];
        if (byte == '\\') {
            index += 1;
            if (index >= text.len) return error.InvalidSyntax;
            continue;
        }
        if (byte != quote) continue;
        const inner = text[1..index];
        const rest = trimSpace(text[index + 1 ..]);
        if (mem.findScalar(u8, inner, '\\') == null) return .{ .value = inner, .rest = rest };
        return .{ .value = try decodeString(arena, inner), .rest = rest };
    }
    return error.InvalidSyntax;
}

fn parseStrategy(word: []const u8) ?SourceStrategy {
    if (mem.eql(u8, word, "build")) return .build;
    if (mem.eql(u8, word, "buy")) return .buy;
    if (mem.eql(u8, word, "outsource")) return .outsource;
    if (mem.eql(u8, word, "market")) return .market;
    return null;
}

fn validateUnquotedName(name: []const u8) !void {
    if (name.len == 0) return error.InvalidSyntax;
    for (name) |byte| {
        switch (byte) {
            '[', ']', '{', '}', ',', ';', '@', '"', '\'' => return error.InvalidSyntax,
            else => {},
        }
    }
}

fn unquoteName(arena: Allocator, raw: []const u8) ![]const u8 {
    const text = trimSpace(raw);
    if (text.len == 0) return error.InvalidSyntax;
    if (text[0] == '"' or text[0] == '\'') {
        const quoted = try parseQuoted(arena, text);
        if (quoted.rest.len != 0) return error.InvalidSyntax;
        if (quoted.value.len == 0) return error.InvalidSyntax;
        return quoted.value;
    }
    try validateUnquotedName(text);
    return text;
}

const NameRest = struct {
    name: []const u8,
    rest: []const u8,
};

fn parseNameBeforeRest(arena: Allocator, raw: []const u8) !NameRest {
    const text = trimSpace(raw);
    if (text.len == 0) return error.InvalidSyntax;
    if (text[0] == '"' or text[0] == '\'') {
        const quoted = try parseQuoted(arena, text);
        if (quoted.value.len == 0) return error.InvalidSyntax;
        return .{ .name = quoted.value, .rest = quoted.rest };
    }
    const bracket = mem.findScalar(u8, text, '[') orelse return error.InvalidSyntax;
    const name = trimSpace(text[0..bracket]);
    try validateUnquotedName(name);
    if (parseStrategy(name) != null) return error.InvalidSyntax;
    return .{ .name = name, .rest = text[bracket..] };
}

const LabelOffsetRest = struct {
    offset: LabelOffset,
    rest: []const u8,
};

fn parseOffsetPair(raw: []const u8) !LabelOffsetRest {
    const pair = try parsePairRaw(raw);
    return .{
        .offset = .{ .dx = pair.first, .dy = pair.second },
        .rest = pair.rest,
    };
}

const LinkToken = struct {
    start: usize,
    end: usize,
    flow: ?LinkFlow = null,
    dashed: bool = false,
    label: ?[]const u8 = null,
    port: bool = false,
};

fn operatorAt(raw: []const u8, pos: usize) ?LinkToken {
    if (pos >= raw.len) return null;
    const byte = raw[pos];
    if (byte == '-') {
        const tail = raw[pos..];
        if (mem.startsWith(u8, tail, "-.->")) return .{
            .start = pos,
            .end = pos + 4,
            .dashed = true,
        };
        if (mem.startsWith(u8, tail, "-->")) return .{ .start = pos, .end = pos + 3 };
        if (mem.startsWith(u8, tail, "->")) return .{ .start = pos, .end = pos + 2 };
        return null;
    }
    if (byte == '>') return .{ .start = pos, .end = pos + 1 };
    if (byte != '+') return null;
    const tail = raw[pos..];
    if (mem.startsWith(u8, tail, "+<>")) {
        return .{ .start = pos, .end = pos + 3, .flow = .bidirectional, .port = true };
    }
    if (mem.startsWith(u8, tail, "+>")) {
        return .{ .start = pos, .end = pos + 2, .flow = .forward, .port = true };
    }
    if (mem.startsWith(u8, tail, "+<")) {
        return .{ .start = pos, .end = pos + 2, .flow = .backward, .port = true };
    }
    if (!mem.startsWith(u8, tail, "+'")) return null;
    const close = mem.findScalarPos(u8, tail, 2, '\'') orelse return null;
    const label = tail[2..close];
    const after = close + 1;
    if (after >= tail.len) return null;
    if (tail[after] == '<') {
        if (after + 1 < tail.len and tail[after + 1] == '>') {
            return .{
                .start = pos,
                .end = pos + after + 2,
                .flow = .bidirectional,
                .label = label,
            };
        }
        return .{
            .start = pos,
            .end = pos + after + 1,
            .flow = .backward,
            .label = label,
        };
    }
    if (tail[after] == '>') {
        return .{
            .start = pos,
            .end = pos + after + 1,
            .flow = .forward,
            .label = label,
        };
    }
    return null;
}

fn findOperator(raw: []const u8, from: usize) ?LinkToken {
    var quote: u8 = 0;
    var index: usize = from;
    while (index < raw.len) : (index += 1) {
        const byte = raw[index];
        if (quote != 0) {
            if (byte == '\\') {
                index += 1;
                continue;
            }
            if (byte == quote) quote = 0;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            quote = byte;
            continue;
        }
        if (operatorAt(raw, index)) |token| return token;
    }
    return null;
}

const PortSplit = struct {
    name: []const u8,
    flow: ?LinkFlow = null,
};

fn splitTrailingPort(raw: []const u8) !PortSplit {
    const text = trimSpace(raw);
    var quote: u8 = 0;
    var index: usize = 0;
    while (index < text.len) : (index += 1) {
        const byte = text[index];
        if (quote != 0) {
            if (byte == '\\') {
                index += 1;
                continue;
            }
            if (byte == quote) quote = 0;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            quote = byte;
            continue;
        }
        if (byte != '+') continue;
        const tail = text[index..];
        var flow: ?LinkFlow = null;
        var end: usize = index;
        if (mem.startsWith(u8, tail, "+<>")) {
            flow = .bidirectional;
            end = index + 3;
        } else if (mem.startsWith(u8, tail, "+>")) {
            flow = .forward;
            end = index + 2;
        } else if (mem.startsWith(u8, tail, "+<")) {
            flow = .backward;
            end = index + 2;
        }
        if (flow != null) {
            if (trimSpace(text[end..]).len != 0) return error.InvalidSyntax;
            return .{ .name = trimSpace(text[0..index]), .flow = flow };
        }
    }
    return .{ .name = text };
}

const Parser = struct {
    arena: Allocator,
    title: ?[]const u8 = null,
    acc_title: ?[]const u8 = null,
    acc_descr: ?[]const u8 = null,
    size: ?Size = null,
    stages: []const Stage = &.{},
    anchors: std.ArrayList(Node) = .empty,
    components: std.ArrayList(ComponentDecl) = .empty,
    pipelines: std.ArrayList(PipelineDecl) = .empty,
    links: std.ArrayList(Link) = .empty,
    evolves: std.ArrayList(RawEvolve) = .empty,
    notes: std.ArrayList(Note) = .empty,
    annotations_box: ?MapPoint = null,
    annotations: std.ArrayList(Annotation) = .empty,
    accelerators: std.ArrayList(Force) = .empty,
    deaccelerators: std.ArrayList(Force) = .empty,

    fn statement(self: *Parser, lines: *LineIterator, line: []const u8) !void {
        if (keywordRest(line, "title")) |rest| {
            self.title = if (rest.len > 0) rest else null;
            return;
        }
        if (accColonRest(line, "accTitle")) |rest| {
            self.acc_title = if (rest.len > 0) rest else null;
            return;
        }
        if (accColonRest(line, "accDescr")) |rest| {
            self.acc_descr = if (rest.len > 0) rest else null;
            return;
        }
        if (accBlockStart(line, "accDescr")) |rest| {
            const body = try readAccDescrBlock(self.arena, rest, lines);
            self.acc_descr = if (body.len > 0) body else null;
            return;
        }
        if (keywordRest(line, "size")) |rest| {
            try self.parseSize(rest);
            return;
        }
        if (keywordRest(line, "evolution")) |rest| {
            try self.parseEvolution(rest);
            return;
        }
        if (keywordRest(line, "anchor")) |rest| {
            try self.parseAnchor(rest);
            return;
        }
        if (keywordRest(line, "component")) |rest| {
            try self.parseComponent(rest);
            return;
        }
        if (keywordRest(line, "evolve")) |rest| {
            try self.parseEvolve(rest);
            return;
        }
        if (keywordRest(line, "pipeline")) |rest| {
            try self.parsePipeline(lines, rest);
            return;
        }
        if (keywordRest(line, "note")) |rest| {
            try self.parseNote(rest);
            return;
        }
        if (keywordRest(line, "annotations")) |rest| {
            try self.parseAnnotationsBox(rest);
            return;
        }
        if (keywordRest(line, "annotation")) |rest| {
            try self.parseAnnotation(rest);
            return;
        }
        if (keywordRest(line, "accelerator")) |rest| {
            try self.parseForce(rest, false);
            return;
        }
        if (keywordRest(line, "deaccelerator")) |rest| {
            try self.parseForce(rest, true);
            return;
        }
        try self.parseLink(line);
    }

    fn parseSize(self: *Parser, rest: []const u8) !void {
        const pair = try parsePairRaw(rest);
        if (pair.rest.len != 0) return error.InvalidSyntax;
        if (!(pair.first > 0.0 and pair.second > 0.0)) return error.InvalidSize;
        self.size = .{ .width = pair.first, .height = pair.second };
    }

    fn parseEvolution(self: *Parser, rest: []const u8) !void {
        const text = trimSpace(rest);
        if (text.len == 0) return error.InvalidSyntax;
        var stages: std.ArrayList(Stage) = .empty;
        var cursor: []const u8 = text;
        while (true) {
            if (findArrowOutsideQuotes(cursor)) |arrow| {
                try stages.append(self.arena, try parseStage(self.arena, cursor[0..arrow]));
                cursor = trimSpace(cursor[arrow + 2 ..]);
                if (cursor.len == 0) return error.InvalidSyntax;
            } else {
                try stages.append(self.arena, try parseStage(self.arena, cursor));
                break;
            }
        }
        if (stages.items.len > max_stages) return error.TooManyStages;
        self.stages = try stages.toOwnedSlice(self.arena);
    }

    fn parseAnchor(self: *Parser, rest: []const u8) !void {
        const named = try parseNameBeforeRest(self.arena, rest);
        const coords = try parseCoordinatePair(named.rest);
        if (coords.rest.len != 0) return error.InvalidSyntax;
        try self.anchors.append(self.arena, .{
            .id = named.name,
            .label = named.name,
            .visibility = coords.visibility,
            .evolution = coords.evolution,
            .kind = .anchor,
        });
    }

    fn parseComponent(self: *Parser, rest: []const u8) !void {
        const named = try parseNameBeforeRest(self.arena, rest);
        const coords = try parseCoordinatePair(named.rest);
        var tail = coords.rest;
        var label_offset: ?LabelOffset = null;
        var strategy: ?SourceStrategy = null;
        var inertia = false;
        while (tail.len > 0) {
            if (keywordRest(tail, "label")) |label_rest| {
                const parsed = try parseOffsetPair(label_rest);
                label_offset = parsed.offset;
                tail = parsed.rest;
                continue;
            }
            if (tail[0] == '(') {
                const close = mem.findScalarPos(u8, tail, 1, ')') orelse return error.InvalidSyntax;
                const inner = trimSpace(tail[1..close]);
                if (parseStrategy(inner)) |chosen| {
                    strategy = chosen;
                } else if (mem.eql(u8, inner, "inertia")) {
                    inertia = true;
                } else {
                    return error.InvalidSyntax;
                }
                tail = trimSpace(tail[close + 1 ..]);
                continue;
            }
            if (keywordRest(tail, "inertia")) |after| {
                inertia = true;
                tail = after;
                continue;
            }
            return error.InvalidSyntax;
        }
        try self.components.append(self.arena, .{
            .name = named.name,
            .visibility = coords.visibility,
            .evolution = coords.evolution,
            .label_offset = label_offset,
            .strategy = strategy,
            .inertia = inertia,
        });
    }

    fn parseEvolve(self: *Parser, rest: []const u8) !void {
        const text = trimSpace(rest);
        const split = mem.findLastAny(u8, text, " \t") orelse return error.InvalidSyntax;
        const name_part = trimSpace(text[0..split]);
        const target_part = trimSpace(text[split + 1 ..]);
        if (name_part.len == 0 or target_part.len == 0) return error.InvalidSyntax;
        const name = try unquoteName(self.arena, name_part);
        const target = try normalizeValue(try parseNumber(target_part));
        try self.evolves.append(self.arena, .{ .component = name, .target = target });
    }

    fn parsePipeline(self: *Parser, lines: *LineIterator, rest: []const u8) !void {
        const text = trimSpace(rest);
        const brace = mem.findScalar(u8, text, '{') orelse return error.InvalidSyntax;
        const parent_raw = trimSpace(text[0..brace]);
        if (trimSpace(text[brace + 1 ..]).len != 0) return error.InvalidSyntax;
        const parent = try unquoteName(self.arena, parent_raw);
        var components: std.ArrayList(PipelineComponentDecl) = .empty;
        var closed = false;
        while (lines.next()) |raw_line| {
            const line = trimSpace(stripComment(raw_line));
            if (line.len == 0) continue;
            if (mem.eql(u8, line, "}")) {
                closed = true;
                break;
            }
            const component_rest = keywordRest(line, "component") orelse return error.InvalidSyntax;
            try components.append(
                self.arena,
                try parsePipelineComponent(self.arena, component_rest),
            );
        }
        if (!closed or components.items.len == 0) return error.InvalidSyntax;
        try self.pipelines.append(self.arena, .{
            .parent = parent,
            .components = try components.toOwnedSlice(self.arena),
        });
    }

    fn parseNote(self: *Parser, rest: []const u8) !void {
        const quoted = try parseQuoted(self.arena, rest);
        const coords = try parseCoordinatePair(quoted.rest);
        if (coords.rest.len != 0) return error.InvalidSyntax;
        try self.notes.append(self.arena, .{
            .text = quoted.value,
            .visibility = coords.visibility,
            .evolution = coords.evolution,
        });
    }

    fn parseAnnotationsBox(self: *Parser, rest: []const u8) !void {
        const coords = try parseCoordinatePair(rest);
        if (coords.rest.len != 0) return error.InvalidSyntax;
        if (self.annotations_box == null) {
            self.annotations_box = .{
                .visibility = coords.visibility,
                .evolution = coords.evolution,
            };
        }
    }

    fn parseAnnotation(self: *Parser, rest: []const u8) !void {
        const text = trimSpace(rest);
        var index: usize = 0;
        while (index < text.len and ascii.isDigit(text[index])) index += 1;
        if (index == 0) return error.InvalidSyntax;
        const number = std.fmt.parseInt(u32, text[0..index], 10) catch return error.InvalidNumber;
        var cursor = trimSpace(text[index..]);
        if (cursor.len == 0 or cursor[0] != ',') return error.InvalidSyntax;
        cursor = trimSpace(cursor[1..]);
        const coords = try parseCoordinatePair(cursor);
        const quoted = try parseQuoted(self.arena, coords.rest);
        if (quoted.rest.len != 0) return error.InvalidSyntax;
        try self.annotations.append(self.arena, .{
            .number = number,
            .text = quoted.value,
            .point = .{ .visibility = coords.visibility, .evolution = coords.evolution },
        });
    }

    fn parseForce(self: *Parser, rest: []const u8, slow: bool) !void {
        const named = try parseNameBeforeRest(self.arena, rest);
        const coords = try parseCoordinatePair(named.rest);
        if (coords.rest.len != 0) return error.InvalidSyntax;
        const force: Force = .{
            .name = named.name,
            .visibility = coords.visibility,
            .evolution = coords.evolution,
        };
        if (slow) {
            try self.deaccelerators.append(self.arena, force);
        } else {
            try self.accelerators.append(self.arena, force);
        }
    }

    fn parseLink(self: *Parser, line: []const u8) !void {
        const text = trimSpace(line);
        var body: []const u8 = text;
        var semicolon_label: ?[]const u8 = null;
        if (findCharOutsideQuotes(text, ';')) |semicolon| {
            body = trimSpace(text[0..semicolon]);
            const label_part = trimSpace(text[semicolon + 1 ..]);
            if (label_part.len > 0) semicolon_label = label_part;
        }
        const first = findOperator(body, 0) orelse return error.InvalidSyntax;
        const from_name = try unquoteName(self.arena, body[0..first.start]);
        var flow: ?LinkFlow = first.flow;
        var dashed = first.dashed;
        var label: ?[]const u8 = first.label;
        var cursor = first.end;
        if (first.port) {
            var next = cursor;
            while (next < body.len and isSpaceByte(body[next])) next += 1;
            if (operatorAt(body, next)) |second| {
                if (!second.port) {
                    dashed = dashed or second.dashed;
                    if (label == null) label = second.label;
                    if (flow == null) flow = second.flow;
                    cursor = second.end;
                }
            }
        }
        const remainder = trimSpace(body[cursor..]);
        if (remainder.len == 0) return error.InvalidSyntax;
        const split = try splitTrailingPort(remainder);
        if (split.flow) |port_flow| {
            if (flow == null) flow = port_flow;
        }
        const to_name = try unquoteName(self.arena, split.name);
        const final_label = label orelse semicolon_label;
        var clean_label: ?[]const u8 = null;
        if (final_label) |value| {
            if (value.len > 0) clean_label = value;
        }
        try self.links.append(self.arena, .{
            .source = from_name,
            .target = to_name,
            .flow = flow orelse .dependency,
            .dashed = dashed,
            .label = clean_label,
        });
    }

    fn finish(self: *Parser) !Model {
        var nodes: std.ArrayList(Node) = .empty;
        for (self.anchors.items) |anchor| try addNode(self.arena, &nodes, anchor);
        for (self.components.items) |decl| {
            try addNode(self.arena, &nodes, .{
                .id = decl.name,
                .label = decl.name,
                .visibility = decl.visibility,
                .evolution = decl.evolution,
                .kind = .component,
                .label_offset = decl.label_offset,
                .inertia = decl.inertia,
                .strategy = decl.strategy,
            });
        }
        var pipelines: std.ArrayList(Pipeline) = .empty;
        for (self.pipelines.items) |decl| {
            const parent_id = resolveNodeId(nodes.items, decl.parent);
            const parent_index = findNodeIndexIn(nodes.items, parent_id) orelse
                return error.UnknownPipelineParent;
            nodes.items[parent_index].pipeline_parent = true;
            const parent_visibility = nodes.items[parent_index].visibility;
            const parent_key = nodes.items[parent_index].id;
            const component_ids = try self.arena.alloc([]const u8, decl.components.len);
            for (decl.components, 0..) |component, index| {
                const id = try self.arena.print("{s}_{s}", .{ parent_key, component.name });
                component_ids[index] = id;
                try addNode(self.arena, &nodes, .{
                    .id = id,
                    .label = component.name,
                    .visibility = parent_visibility,
                    .evolution = component.evolution,
                    .kind = .pipeline_component,
                    .label_offset = component.label_offset,
                });
            }
            try pipelines.append(self.arena, .{
                .parent_id = parent_key,
                .component_ids = component_ids,
            });
        }
        var links: std.ArrayList(Link) = .empty;
        for (self.links.items) |raw_link| {
            try links.append(self.arena, .{
                .source = resolveNodeId(nodes.items, raw_link.source),
                .target = resolveNodeId(nodes.items, raw_link.target),
                .flow = raw_link.flow,
                .dashed = raw_link.dashed,
                .label = raw_link.label,
            });
        }
        var evolves: std.ArrayList(Evolve) = .empty;
        for (self.evolves.items) |raw_evolve| {
            const resolved = resolveNodeId(nodes.items, raw_evolve.component);
            if (findNodeIndexIn(nodes.items, resolved) == null) continue;
            try evolves.append(self.arena, .{ .node_id = resolved, .target = raw_evolve.target });
        }
        return .{
            .title = self.title,
            .acc_title = self.acc_title,
            .acc_descr = self.acc_descr,
            .size = self.size,
            .stages = self.stages,
            .nodes = try nodes.toOwnedSlice(self.arena),
            .links = try links.toOwnedSlice(self.arena),
            .evolves = try evolves.toOwnedSlice(self.arena),
            .pipelines = try pipelines.toOwnedSlice(self.arena),
            .notes = try self.notes.toOwnedSlice(self.arena),
            .annotations_box = self.annotations_box,
            .annotations = try self.annotations.toOwnedSlice(self.arena),
            .accelerators = try self.accelerators.toOwnedSlice(self.arena),
            .deaccelerators = try self.deaccelerators.toOwnedSlice(self.arena),
        };
    }
};

fn readAccDescrBlock(arena: Allocator, first_after: []const u8, lines: *LineIterator) ![]const u8 {
    if (mem.findScalar(u8, first_after, '}')) |close| {
        return trimSpace(first_after[0..close]);
    }
    var buffer: std.ArrayList(u8) = .empty;
    if (first_after.len > 0) try buffer.appendSlice(arena, first_after);
    var closed = false;
    while (lines.next()) |raw_line| {
        const line = trimSpace(stripComment(raw_line));
        if (mem.findScalar(u8, line, '}')) |close| {
            const before = trimSpace(line[0..close]);
            if (before.len > 0) {
                if (buffer.items.len > 0) try buffer.append(arena, '\n');
                try buffer.appendSlice(arena, before);
            }
            closed = true;
            break;
        }
        if (buffer.items.len > 0) try buffer.append(arena, '\n');
        try buffer.appendSlice(arena, line);
    }
    if (!closed) return error.InvalidSyntax;
    return buffer.toOwnedSlice(arena);
}

fn parseStage(arena: Allocator, raw: []const u8) !Stage {
    const text = trimSpace(raw);
    if (text.len == 0) return error.InvalidSyntax;
    var name_part: []const u8 = text;
    var boundary: ?f32 = null;
    var second_part: ?[]const u8 = null;
    if (findCharOutsideQuotes(text, '@')) |at| {
        name_part = trimSpace(text[0..at]);
        boundary = try parseStageBoundary(trimSpace(text[at + 1 ..]), &second_part);
    }
    if (findCharOutsideQuotes(name_part, '/')) |slash| {
        const first = trimSpace(name_part[0..slash]);
        const second = trimSpace(name_part[slash + 1 ..]);
        if (first.len == 0 or second.len == 0) return error.InvalidSyntax;
        const first_name = try unquoteName(arena, first);
        const second_name = try unquoteName(arena, second);
        const combined = try arena.print("{s} / {s}", .{ first_name, second_name });
        return .{ .name = combined, .boundary = boundary };
    }
    const name = try unquoteName(arena, name_part);
    if (second_part) |second| {
        const second_name = try unquoteName(arena, second);
        const combined = try arena.print("{s} / {s}", .{ name, second_name });
        return .{ .name = combined, .boundary = boundary };
    }
    return .{ .name = name, .boundary = boundary };
}

fn parseStageBoundary(raw: []const u8, second: *?[]const u8) !f32 {
    var index: usize = 0;
    while (index < raw.len and (ascii.isDigit(raw[index]) or raw[index] == '.')) index += 1;
    if (index == 0) return error.InvalidSyntax;
    const value = try parseNumber(raw[0..index]);
    if (value < 0.0 or value > 1.0) return error.InvalidCoordinate;
    const rest = trimSpace(raw[index..]);
    if (rest.len > 0) {
        if (rest[0] != '/') return error.InvalidSyntax;
        const second_name = trimSpace(rest[1..]);
        if (second_name.len == 0) return error.InvalidSyntax;
        second.* = second_name;
    }
    return if (value <= 0.0) 0.0 else value;
}

fn resolveNodeId(nodes: []const Node, name: []const u8) []const u8 {
    for (nodes) |node| {
        if (mem.eql(u8, node.id, name)) return node.id;
    }
    for (nodes) |node| {
        if (mem.eql(u8, node.label, name)) return node.id;
    }
    return name;
}

fn findNodeIndexIn(nodes: []const Node, id: []const u8) ?usize {
    for (nodes, 0..) |node, index| {
        if (mem.eql(u8, node.id, id)) return index;
    }
    return null;
}

fn addNode(arena: Allocator, nodes: *std.ArrayList(Node), incoming: Node) !void {
    for (nodes.items) |*existing| {
        if (!mem.eql(u8, existing.id, incoming.id)) continue;
        existing.label = incoming.label;
        existing.visibility = incoming.visibility;
        existing.evolution = incoming.evolution;
        existing.kind = incoming.kind;
        if (incoming.label_offset) |offset| existing.label_offset = offset;
        existing.inertia = existing.inertia or incoming.inertia;
        if (incoming.strategy) |strategy| existing.strategy = strategy;
        existing.pipeline_parent = existing.pipeline_parent or incoming.pipeline_parent;
        return;
    }
    try nodes.append(arena, incoming);
}

/// Parses wardley-beta source. Strings in the returned model borrow `text`
/// or point into `arena`; keep both alive while the model is used.
pub fn parse(arena: Allocator, text: []const u8) !Model {
    var parser: Parser = .{ .arena = arena };
    var lines: LineIterator = .{ .rest = text };
    var header_seen = false;
    while (lines.next()) |raw_line| {
        const line = trimSpace(stripComment(raw_line));
        if (line.len == 0) continue;
        if (!header_seen) {
            const rest = headerRest(line) orelse return error.InvalidSyntax;
            header_seen = true;
            if (rest.len > 0) try parser.statement(&lines, rest);
            continue;
        }
        try parser.statement(&lines, line);
    }
    if (!header_seen) return error.InvalidSyntax;
    return parser.finish();
}

fn headerRest(line: []const u8) ?[]const u8 {
    const keyword = "wardley-beta";
    if (!mem.startsWith(u8, line, keyword)) return null;
    if (line.len == keyword.len) return "";
    const next = line[keyword.len];
    if (next != ' ' and next != '\t') return null;
    return trimSpace(line[keyword.len..]);
}

fn parsePipelineComponent(arena: Allocator, rest: []const u8) !PipelineComponentDecl {
    const named = try parseNameBeforeRest(arena, rest);
    const single = try parseBracketNumber(named.rest);
    var tail = single.rest;
    var label_offset: ?LabelOffset = null;
    if (keywordRest(tail, "label")) |label_rest| {
        const parsed = try parseOffsetPair(label_rest);
        label_offset = parsed.offset;
        tail = parsed.rest;
    }
    if (tail.len != 0) return error.InvalidSyntax;
    return .{
        .name = named.name,
        .evolution = single.value,
        .label_offset = label_offset,
    };
}

// --- Layout ---------------------------------------------------------------

fn clampF32(value: f32, lo: f32, hi: f32) f32 {
    if (value < lo) return lo;
    if (value > hi) return hi;
    return value;
}

fn clampCenter(value: f32, lo: f32, hi: f32) f32 {
    if (lo > hi) return (lo + hi) / 2.0;
    return clampF32(value, lo, hi);
}

fn mixChannel(first: u8, second: u8, amount: f32) u8 {
    const a: f32 = @floatFromInt(first);
    const b: f32 = @floatFromInt(second);
    const value = @round(a * (1.0 - amount) + b * amount);
    return @intFromFloat(clampF32(value, 0.0, 255.0));
}

fn mixColor(first: scene.Color, second: scene.Color, amount: f32) scene.Color {
    const t = clampF32(amount, 0.0, 1.0);
    return .{
        .r = mixChannel(first.r, second.r, t),
        .g = mixChannel(first.g, second.g, t),
        .b = mixChannel(first.b, second.b, t),
        .a = first.a * (1.0 - t) + second.a * t,
    };
}

const Metrics = struct {
    font_size: f32,
    title_size: f32,
    label_size: f32,
    tiny_size: f32,
    tick_size: f32,
    note_size: f32,
    line_height: f32,
    force_height: f32,

    fn init(th: Theme) Metrics {
        const base = if (th.font_size > 0.0) th.font_size else 16.0;
        const label = base * 0.75;
        return .{
            .font_size = base,
            .title_size = base * 1.25,
            .label_size = label,
            .tiny_size = base * 0.6875,
            .tick_size = base * 0.625,
            .note_size = label,
            .line_height = label * 1.3,
            .force_height = 18.0,
        };
    }
};

const TextBlock = struct {
    lines: []const []const u8,
    width: f32,
    height: f32,
    line_height: f32,
};

fn wrapText(
    arena: Allocator,
    measurer: text_metrics.TextMeasurer,
    raw: []const u8,
    size: f32,
    style: text_metrics.Style,
    max_width: f32,
) !TextBlock {
    const line_height = size * 1.3;
    var lines: std.ArrayList([]const u8) = .empty;
    var pos: usize = 0;
    var width_max: f32 = 0;
    while (pos < raw.len) {
        while (pos < raw.len and isSpaceByte(raw[pos])) pos += 1;
        if (pos >= raw.len) break;
        const start = pos;
        var end = pos;
        while (pos < raw.len) {
            const word_start = pos;
            while (pos < raw.len and !isSpaceByte(raw[pos])) pos += 1;
            const word_end = pos;
            const candidate = raw[start..word_end];
            if (end == start or measurer.width(candidate, size, style) <= max_width) {
                end = word_end;
            } else {
                pos = word_start;
                break;
            }
            while (pos < raw.len and isSpaceByte(raw[pos])) pos += 1;
            if (pos >= raw.len) break;
        }
        const line = raw[start..end];
        try lines.append(arena, line);
        width_max = @max(width_max, measurer.width(line, size, style));
        if (pos == start) break;
    }
    if (lines.items.len == 0) try lines.append(arena, "");
    const count: f32 = @floatFromInt(lines.items.len);
    return .{
        .lines = try lines.toOwnedSlice(arena),
        .width = width_max,
        .height = count * line_height,
        .line_height = line_height,
    };
}

const Frame = struct {
    left: f32,
    top: f32,
    right: f32,
    bottom: f32,
    width: f32,
    height: f32,
    title_center_y: f32,
    title_present: bool,
};

fn nominalSize(model: Model) Size {
    const raw = model.size orelse Size{ .width = default_width, .height = default_height };
    return .{
        .width = clampF32(raw.width, min_width, max_dimension),
        .height = clampF32(raw.height, min_height, max_dimension),
    };
}

fn computeFrame(model: Model, nominal: Size, metrics: Metrics) Frame {
    const title_present = if (model.title) |title| title.len > 0 else false;
    const title_center_y = top_padding + metrics.title_size / 2.0;
    const after_title = if (title_present) top_padding + metrics.title_size + 10.0 else top_padding;
    const top = after_title + 24.0;
    const bottom = nominal.height - plot_bottom;
    const left = plot_left;
    const right = nominal.width - plot_right;
    return .{
        .left = left,
        .top = top,
        .right = right,
        .bottom = bottom,
        .width = right - left,
        .height = bottom - top,
        .title_center_y = title_center_y,
        .title_present = title_present,
    };
}

fn mapX(frame: Frame, evolution: f32) f32 {
    return frame.left + evolution * frame.width;
}

fn mapY(frame: Frame, visibility: f32) f32 {
    return frame.bottom - visibility * frame.height;
}

const Band = struct {
    start: f32,
    end: f32,
    name: []const u8,
};

fn customBoundariesValid(stages: []const Stage) bool {
    var previous: f32 = 0;
    for (stages) |stage| {
        const boundary = stage.boundary orelse return false;
        if (!(boundary > previous and boundary <= 1.0)) return false;
        previous = boundary;
    }
    return true;
}

fn computeBands(arena: Allocator, model: Model) ![]const Band {
    if (model.stages.len == 0) {
        const bands = try arena.alloc(Band, default_stages.len);
        const count: f32 = @floatFromInt(default_stages.len);
        for (default_stages, 0..) |name, index| {
            const k: f32 = @floatFromInt(index);
            bands[index] = .{ .start = k / count, .end = (k + 1.0) / count, .name = name };
        }
        return bands;
    }
    const count = model.stages.len;
    const bands = try arena.alloc(Band, count);
    const custom = customBoundariesValid(model.stages);
    const count_f: f32 = @floatFromInt(count);
    var previous: f32 = 0;
    for (model.stages, 0..) |stage, index| {
        const k: f32 = @floatFromInt(index);
        const start = if (custom) previous else k / count_f;
        const end = if (custom) stage.boundary.? else (k + 1.0) / count_f;
        previous = end;
        bands[index] = .{ .start = start, .end = end, .name = stage.name };
    }
    return bands;
}

const Canvas = struct {
    arena: Allocator,
    opts: Options,
    items: std.ArrayList(scene.Item) = .empty,
    min_x: f32 = math.inf(f32),
    max_x: f32 = -math.inf(f32),
    min_y: f32 = math.inf(f32),
    max_y: f32 = -math.inf(f32),

    fn init(arena: Allocator, opts: Options) Canvas {
        return .{ .arena = arena, .opts = opts };
    }

    fn include(self: *Canvas, rect: scene.Rect) void {
        self.min_x = @min(self.min_x, rect.x);
        self.min_y = @min(self.min_y, rect.y);
        self.max_x = @max(self.max_x, rect.x + rect.w);
        self.max_y = @max(self.max_y, rect.y + rect.h);
    }

    fn addRect(self: *Canvas, rect: scene.Rect, radius: f32, paint: scene.Paint) !void {
        try self.items.append(
            self.arena,
            .{ .rect = .{ .rect = rect, .radius = radius, .paint = paint } },
        );
        self.include(rect);
    }

    fn addEllipse(self: *Canvas, rect: scene.Rect, paint: scene.Paint) !void {
        try self.items.append(self.arena, .{ .ellipse = .{ .rect = rect, .paint = paint } });
        self.include(rect);
    }

    fn addPath(
        self: *Canvas,
        ops: []const scene.PathOp,
        paint: scene.Paint,
        bounds: scene.Rect,
    ) !void {
        try self.items.append(self.arena, .{ .path = .{ .ops = ops, .paint = paint } });
        self.include(bounds);
    }

    fn addText(
        self: *Canvas,
        pos: scene.Point,
        text: []const u8,
        size: f32,
        anchor: scene.TextAnchor,
        weight: scene.FontWeight,
        color: scene.Color,
    ) !void {
        const width = self.opts.measurer.width(text, size, .{ .bold = weight == .bold });
        const x0 = switch (anchor) {
            .start => pos.x,
            .middle => pos.x - width / 2.0,
            .end => pos.x - width,
        };
        const bounds: scene.Rect = .{ .x = x0, .y = pos.y - size / 2.0, .w = width, .h = size };
        try self.items.append(self.arena, .{ .text = .{
            .pos = pos,
            .text = text,
            .size = size,
            .anchor = anchor,
            .baseline = .middle,
            .weight = weight,
            .color = color,
        } });
        self.include(bounds);
    }

    fn addLine(self: *Canvas, from: scene.Point, to: scene.Point, paint: scene.Paint) !void {
        const ops = try self.arena.alloc(scene.PathOp, 2);
        ops[0] = .{ .move_to = from };
        ops[1] = .{ .line_to = to };
        const bounds: scene.Rect = .{
            .x = @min(from.x, to.x),
            .y = @min(from.y, to.y),
            .w = @abs(to.x - from.x),
            .h = @abs(to.y - from.y),
        };
        try self.addPath(ops, paint, bounds);
    }

    fn addPolygon(self: *Canvas, points: []const scene.Point, paint: scene.Paint) !void {
        if (points.len < 2) return;
        const ops = try self.arena.alloc(scene.PathOp, points.len + 1);
        ops[0] = .{ .move_to = points[0] };
        var min_x = points[0].x;
        var max_x = points[0].x;
        var min_y = points[0].y;
        var max_y = points[0].y;
        for (points[1..], 1..) |point, index| {
            ops[index] = .{ .line_to = point };
            min_x = @min(min_x, point.x);
            max_x = @max(max_x, point.x);
            min_y = @min(min_y, point.y);
            max_y = @max(max_y, point.y);
        }
        ops[points.len] = .close;
        const bounds: scene.Rect = .{
            .x = min_x,
            .y = min_y,
            .w = max_x - min_x,
            .h = max_y - min_y,
        };
        try self.addPath(ops, paint, bounds);
    }

    fn addArrow(
        self: *Canvas,
        tip: scene.Point,
        dir: scene.Point,
        size: f32,
        color: scene.Color,
    ) !void {
        const base: scene.Point = .{ .x = tip.x - dir.x * size, .y = tip.y - dir.y * size };
        const perp: scene.Point = .{ .x = -dir.y, .y = dir.x };
        const half = size * 0.45;
        const left: scene.Point = .{ .x = base.x + perp.x * half, .y = base.y + perp.y * half };
        const right: scene.Point = .{ .x = base.x - perp.x * half, .y = base.y - perp.y * half };
        const points = [_]scene.Point{ tip, left, right };
        try self.addPolygon(&points, .{ .fill = color });
    }

    fn finish(
        self: *Canvas,
        nominal: Size,
        model: Model,
        th: Theme,
    ) !scene.Scene {
        var x0: f32 = 0;
        var y0: f32 = 0;
        var x1: f32 = nominal.width;
        var y1: f32 = nominal.height;
        if (self.min_x < math.inf(f32)) {
            x0 = @min(x0, self.min_x - output_padding);
            y0 = @min(y0, self.min_y - output_padding);
            x1 = @max(x1, self.max_x + output_padding);
            y1 = @max(y1, self.max_y + output_padding);
        }
        return .{
            .view_box = .{
                .x = x0,
                .y = y0,
                .w = @max(x1 - x0, 1.0),
                .h = @max(y1 - y0, 1.0),
            },
            .items = try self.items.toOwnedSlice(self.arena),
            .background = th.background,
            .font_family = th.font_family,
            .title = model.acc_title orelse model.title,
            .desc = model.acc_descr,
        };
    }
};

const PlacedNode = struct {
    cx: f32,
    cy: f32,
    w: f32,
    h: f32,
    lines: []const []const u8,
    line_height: f32,
    text_size: f32,
    bold: bool,
};

const NodeFont = struct {
    size: f32,
    bold: bool,
    max_width: f32,
    pad_x: f32,
    pad_y: f32,
};

fn nodeFont(node: Node, metrics: Metrics) NodeFont {
    return switch (node.kind) {
        .anchor => .{
            .size = metrics.label_size,
            .bold = true,
            .max_width = 180,
            .pad_x = 9,
            .pad_y = 4,
        },
        .pipeline_component => .{
            .size = metrics.tiny_size,
            .bold = false,
            .max_width = 150,
            .pad_x = 6,
            .pad_y = 3,
        },
        .component => .{
            .size = metrics.label_size,
            .bold = false,
            .max_width = 180,
            .pad_x = 8,
            .pad_y = 4,
        },
    };
}

fn placeNodes(
    arena: Allocator,
    model: Model,
    frame: Frame,
    opts: Options,
    metrics: Metrics,
) ![]PlacedNode {
    const placed = try arena.alloc(PlacedNode, model.nodes.len);
    for (model.nodes, 0..) |node, index| {
        const font = nodeFont(node, metrics);
        const style: text_metrics.Style = .{ .bold = font.bold };
        const block = try wrapText(
            arena,
            opts.measurer,
            node.label,
            font.size,
            style,
            font.max_width,
        );
        const w = block.width + 2.0 * font.pad_x;
        const h = block.height + 2.0 * font.pad_y;
        var cx = mapX(frame, node.evolution);
        var cy = mapY(frame, node.visibility);
        if (node.label_offset) |offset| {
            cx += clampF32(offset.dx, -4000.0, 4000.0);
            cy += clampF32(offset.dy, -4000.0, 4000.0);
        }
        cx = clampCenter(cx, frame.left + w / 2.0, frame.right - w / 2.0);
        cy = clampCenter(cy, frame.top + h / 2.0, frame.bottom - h / 2.0);
        placed[index] = .{
            .cx = cx,
            .cy = cy,
            .w = w,
            .h = h,
            .lines = block.lines,
            .line_height = block.line_height,
            .text_size = font.size,
            .bold = font.bold,
        };
    }
    resolveNodeOverlaps(placed, frame);
    return placed;
}

fn pushNodeX(at: *PlacedNode, dx: f32, push_x: f32, frame: Frame) void {
    const dir: f32 = if (dx >= 0.0) 1.0 else -1.0;
    at.cx = clampCenter(
        at.cx + dir * (push_x + 0.5),
        frame.left + at.w / 2.0,
        frame.right - at.w / 2.0,
    );
}

fn resolveNodeOverlaps(placed: []PlacedNode, frame: Frame) void {
    const gap: f32 = 6.0;
    var i: usize = 1;
    while (i < placed.len) : (i += 1) {
        var attempt: usize = 0;
        while (attempt < 24) : (attempt += 1) {
            var collided = false;
            var j: usize = 0;
            while (j < i) : (j += 1) {
                const dx = placed[i].cx - placed[j].cx;
                const dy = placed[i].cy - placed[j].cy;
                const need_x = (placed[i].w + placed[j].w) / 2.0 + gap;
                const need_y = (placed[i].h + placed[j].h) / 2.0 + gap;
                if (@abs(dx) >= need_x or @abs(dy) >= need_y) continue;
                const push_y = need_y - @abs(dy);
                const push_x = need_x - @abs(dx);
                if (push_y <= push_x) {
                    const dir: f32 = if (dy >= 0.0) 1.0 else -1.0;
                    const next = clampCenter(
                        placed[i].cy + dir * (push_y + 0.5),
                        frame.top + placed[i].h / 2.0,
                        frame.bottom - placed[i].h / 2.0,
                    );
                    if (@abs(next - placed[i].cy) > 0.01) {
                        placed[i].cy = next;
                    } else {
                        pushNodeX(&placed[i], dx, push_x, frame);
                    }
                } else {
                    pushNodeX(&placed[i], dx, push_x, frame);
                }
                collided = true;
                break;
            }
            if (!collided) break;
        }
    }
}

fn findNodeIndex(model: Model, id: []const u8) ?usize {
    return findNodeIndexIn(model.nodes, id);
}

const PipelineBar = struct {
    rect: scene.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    active: bool = false,
};

fn placePipelines(
    arena: Allocator,
    model: Model,
    placed: []const PlacedNode,
    frame: Frame,
) ![]PipelineBar {
    const bars = try arena.alloc(PipelineBar, model.pipelines.len);
    for (model.pipelines, 0..) |pipeline, pipeline_index| {
        bars[pipeline_index] = .{};
        if (pipeline.component_ids.len == 0) continue;
        var have_any = false;
        var min_x: f32 = 0;
        var max_x: f32 = 0;
        var min_y: f32 = 0;
        var max_y: f32 = 0;
        for (pipeline.component_ids) |id| {
            const node_index = findNodeIndex(model, id) orelse continue;
            const at = placed[node_index];
            const left = at.cx - at.w / 2.0;
            const right = at.cx + at.w / 2.0;
            const top = at.cy - at.h / 2.0;
            const bottom = at.cy + at.h / 2.0;
            if (!have_any) {
                min_x = left;
                max_x = right;
                min_y = top;
                max_y = bottom;
                have_any = true;
            } else {
                min_x = @min(min_x, left);
                max_x = @max(max_x, right);
                min_y = @min(min_y, top);
                max_y = @max(max_y, bottom);
            }
        }
        if (!have_any) continue;
        const x0 = @max(min_x - 12.0, frame.left);
        const y0 = @max(min_y - 8.0, frame.top);
        const x1 = @min(max_x + 12.0, frame.right);
        const y1 = @min(max_y + 8.0, frame.bottom);
        const width = @max(x1 - x0, 12.0);
        const height = @max(y1 - y0, 20.0);
        bars[pipeline_index] = .{
            .rect = .{ .x = x0, .y = y0, .w = width, .h = height },
            .active = true,
        };
    }
    return bars;
}

fn positionPipelineParents(
    model: Model,
    placed: []PlacedNode,
    bars: []const PipelineBar,
    frame: Frame,
) void {
    for (model.pipelines, bars) |pipeline, bar| {
        if (!bar.active) continue;
        const parent_index = findNodeIndex(model, pipeline.parent_id) orelse continue;
        const parent = &placed[parent_index];
        const cx = clampCenter(
            bar.rect.x + bar.rect.w / 2.0,
            frame.left + parent.w / 2.0,
            frame.right - parent.w / 2.0,
        );
        const cy = clampCenter(
            bar.rect.y - parent.h / 2.0 - 3.0,
            frame.top + parent.h / 2.0,
            frame.bottom - parent.h / 2.0,
        );
        parent.cx = cx;
        parent.cy = cy;
    }
}

fn emitBackground(
    arena: Allocator,
    canvas: *Canvas,
    frame: Frame,
    bands: []const Band,
    opts: Options,
    metrics: Metrics,
) !void {
    const th = canvas.opts.theme;
    const even = mixColor(th.background, th.primary_color, 0.10);
    const odd = mixColor(th.background, th.primary_color, 0.22);
    const grid = mixColor(th.line_color, th.background, 0.82);
    const boundary = mixColor(th.line_color, th.background, 0.45);
    const muted = mixColor(th.text_color, th.background, 0.35);
    for (bands, 0..) |band, index| {
        const x = mapX(frame, band.start);
        const width = mapX(frame, band.end) - x;
        if (width <= 0.0) continue;
        const fill = if (index % 2 == 0) even else odd;
        try canvas.addRect(
            .{ .x = x, .y = frame.top, .w = width, .h = frame.height },
            0,
            .{ .fill = fill },
        );
    }
    for (grid_fractions) |fraction| {
        const gx = mapX(frame, fraction);
        try canvas.addLine(
            .{ .x = gx, .y = frame.top },
            .{ .x = gx, .y = frame.bottom },
            .{ .stroke = grid, .stroke_width = 0.8, .dash = &dash_grid },
        );
        const gy = mapY(frame, fraction);
        try canvas.addLine(
            .{ .x = frame.left, .y = gy },
            .{ .x = frame.right, .y = gy },
            .{ .stroke = grid, .stroke_width = 0.8, .dash = &dash_grid },
        );
    }
    for (bands[1..]) |band| {
        const x = mapX(frame, band.start);
        try canvas.addLine(
            .{ .x = x, .y = frame.top },
            .{ .x = x, .y = frame.bottom },
            .{ .stroke = boundary, .stroke_width = 1.0, .dash = &dash_stage },
        );
    }
    try canvas.addRect(
        .{ .x = frame.left, .y = frame.top, .w = frame.width, .h = frame.height },
        0,
        .{ .stroke = th.line_color, .stroke_width = 1.2 },
    );
    for (tick_values, tick_labels) |value, label| {
        const y = mapY(frame, value);
        try canvas.addLine(
            .{ .x = frame.left - 4.0, .y = y },
            .{ .x = frame.left, .y = y },
            .{ .stroke = th.line_color, .stroke_width = 1.0 },
        );
        try canvas.addText(
            .{ .x = frame.left - 8.0, .y = y },
            label,
            metrics.tick_size,
            .end,
            .normal,
            muted,
        );
    }
    try canvas.addText(
        .{ .x = frame.left, .y = frame.top - 14.0 },
        "Visibility",
        metrics.label_size,
        .start,
        .bold,
        th.text_color,
    );
    var stage_bottom = frame.bottom + 8.0;
    for (bands) |band| {
        const band_width = mapX(frame, band.end) - mapX(frame, band.start);
        const max_width = @max(band_width - 8.0, 24.0);
        const block = try wrapText(
            arena,
            opts.measurer,
            band.name,
            metrics.label_size,
            .{},
            max_width,
        );
        const center = mapX(frame, (band.start + band.end) / 2.0);
        var y = frame.bottom + 8.0 + metrics.line_height / 2.0;
        for (block.lines) |line| {
            try canvas.addText(
                .{ .x = center, .y = y },
                line,
                metrics.label_size,
                .middle,
                .normal,
                th.text_color,
            );
            y += metrics.line_height;
        }
        stage_bottom = @max(stage_bottom, y);
    }
    const evolution_y = stage_bottom + 8.0 + metrics.label_size / 2.0;
    try canvas.addText(
        .{ .x = frame.left + frame.width / 2.0, .y = evolution_y },
        "Evolution",
        metrics.label_size,
        .middle,
        .bold,
        th.text_color,
    );
}

fn emitPipelines(canvas: *Canvas, bars: []const PipelineBar) !void {
    const th = canvas.opts.theme;
    const stroke = mixColor(th.line_color, th.background, 0.45);
    for (bars) |bar| {
        if (!bar.active) continue;
        try canvas.addRect(
            bar.rect,
            6,
            .{
                .fill = th.label_background,
                .stroke = stroke,
                .stroke_width = 1.0,
                .dash = &dash_pipeline,
            },
        );
    }
}

fn edgeColor(flow: LinkFlow, th: Theme) scene.Color {
    return switch (flow) {
        .dependency => th.line_color,
        .forward, .bidirectional => th.primary_border,
        .backward => th.@"error",
    };
}

fn rectExit(half_w: f32, half_h: f32, ux: f32, uy: f32) f32 {
    const tx = if (@abs(ux) > 1e-6) half_w / @abs(ux) else math.inf(f32);
    const ty = if (@abs(uy) > 1e-6) half_h / @abs(uy) else math.inf(f32);
    return @min(tx, ty);
}

fn isPipelineMember(model: Model, source: []const u8, target: []const u8) bool {
    for (model.pipelines) |pipeline| {
        if (!mem.eql(u8, pipeline.parent_id, target)) continue;
        for (pipeline.component_ids) |id| {
            if (mem.eql(u8, id, source)) return true;
        }
    }
    return false;
}

fn emitLinkLabel(
    arena: Allocator,
    canvas: *Canvas,
    p1: scene.Point,
    p2: scene.Point,
    raw_label: []const u8,
    opts: Options,
    metrics: Metrics,
) !void {
    const th = canvas.opts.theme;
    const block = try wrapText(arena, opts.measurer, raw_label, metrics.tiny_size, .{}, 140);
    const box_w = block.width + 8.0;
    const box_h = block.height + 6.0;
    const dx = p2.x - p1.x;
    const dy = p2.y - p1.y;
    const dist = @sqrt(dx * dx + dy * dy);
    const ux = if (dist > 0.001) dx / dist else 1.0;
    const uy = if (dist > 0.001) dy / dist else 0.0;
    const side: f32 = if (ux >= 0.0) 1.0 else -1.0;
    const nx = uy * side;
    const ny = -ux * side;
    const mid_x = (p1.x + p2.x) / 2.0;
    const mid_y = (p1.y + p2.y) / 2.0;
    const away = 5.0 + (@abs(nx) * box_w / 2.0 + @abs(ny) * box_h / 2.0);
    const cx = mid_x + nx * away;
    const cy = mid_y + ny * away;
    try canvas.addRect(
        .{ .x = cx - box_w / 2.0, .y = cy - box_h / 2.0, .w = box_w, .h = box_h },
        2,
        .{ .fill = th.background },
    );
    const line_count: f32 = @floatFromInt(block.lines.len);
    const first_y = cy - (line_count - 1.0) * block.line_height / 2.0;
    for (block.lines, 0..) |line, index| {
        const offset: f32 = @floatFromInt(index);
        const y = first_y + offset * block.line_height;
        try canvas.addText(
            .{ .x = cx, .y = y },
            line,
            metrics.tiny_size,
            .middle,
            .normal,
            th.text_color,
        );
    }
}

fn emitEdges(
    arena: Allocator,
    canvas: *Canvas,
    model: Model,
    placed: []const PlacedNode,
    opts: Options,
    metrics: Metrics,
) !void {
    const th = canvas.opts.theme;
    for (model.links) |link| {
        const source_index = findNodeIndex(model, link.source) orelse continue;
        const target_index = findNodeIndex(model, link.target) orelse continue;
        if (source_index == target_index) continue;
        if (isPipelineMember(model, link.source, link.target)) continue;
        const from = placed[source_index];
        const to = placed[target_index];
        const dx = to.cx - from.cx;
        const dy = to.cy - from.cy;
        const dist = @sqrt(dx * dx + dy * dy);
        if (dist < 1.0) continue;
        const ux = dx / dist;
        const uy = dy / dist;
        const start_t = rectExit(from.w / 2.0, from.h / 2.0, ux, uy) + 2.0;
        const end_t = rectExit(to.w / 2.0, to.h / 2.0, -ux, -uy) + 2.0;
        if (start_t + end_t >= dist - 4.0) continue;
        const p1: scene.Point = .{ .x = from.cx + ux * start_t, .y = from.cy + uy * start_t };
        const p2: scene.Point = .{ .x = to.cx - ux * end_t, .y = to.cy - uy * end_t };
        const color = edgeColor(link.flow, th);
        const width: f32 = if (link.flow == .dependency) 1.2 else 1.6;
        const dash: []const f32 = if (link.dashed) &dash_link else &.{};
        try canvas.addLine(p1, p2, .{
            .stroke = color,
            .stroke_width = width,
            .dash = dash,
            .line_cap = .round,
        });
        const head: f32 = 8.0;
        if (link.flow != .backward) {
            try canvas.addArrow(p2, .{ .x = ux, .y = uy }, head, color);
        }
        if (link.flow == .backward or link.flow == .bidirectional) {
            try canvas.addArrow(p1, .{ .x = -ux, .y = -uy }, head, color);
        }
        if (link.label) |raw_label| {
            if (raw_label.len > 0) {
                try emitLinkLabel(arena, canvas, p1, p2, raw_label, opts, metrics);
            }
        }
    }
}

fn emitTrends(canvas: *Canvas, model: Model, placed: []const PlacedNode, frame: Frame) !void {
    const th = canvas.opts.theme;
    const color = th.primary_border;
    const radius: f32 = 6.0;
    for (model.evolves) |trend| {
        const index = findNodeIndex(model, trend.node_id) orelse continue;
        const node = model.nodes[index];
        const at = placed[index];
        const tx = mapX(frame, trend.target);
        const ty = mapY(frame, node.visibility);
        const dx = tx - at.cx;
        const dy = ty - at.cy;
        const dist = @sqrt(dx * dx + dy * dy);
        if (dist > 0.5) {
            const ux = dx / dist;
            const uy = dy / dist;
            const start_t = rectExit(at.w / 2.0, at.h / 2.0, ux, uy) + 2.0;
            const circle_t = dist - radius - 2.0;
            if (circle_t > start_t + 10.0) {
                const start: scene.Point = .{
                    .x = at.cx + ux * start_t,
                    .y = at.cy + uy * start_t,
                };
                const tip: scene.Point = .{
                    .x = tx - ux * (radius + 1.0),
                    .y = ty - uy * (radius + 1.0),
                };
                const line_end: scene.Point = .{ .x = tip.x - ux * 4.0, .y = tip.y - uy * 4.0 };
                try canvas.addLine(start, line_end, .{
                    .stroke = color,
                    .stroke_width = 1.3,
                    .dash = &dash_trend,
                    .line_cap = .round,
                });
                try canvas.addArrow(tip, .{ .x = ux, .y = uy }, 7.0, color);
            }
        }
        try canvas.addEllipse(
            .{ .x = tx - radius, .y = ty - radius, .w = 2.0 * radius, .h = 2.0 * radius },
            .{ .fill = th.background, .stroke = color, .stroke_width = 1.4 },
        );
    }
}

fn applyComponentStyle(paint: *scene.Paint, strategy: ?SourceStrategy, th: Theme) void {
    const chosen = strategy orelse .build;
    switch (chosen) {
        .build => {
            paint.fill = th.primary_color;
            paint.stroke = th.primary_border;
        },
        .buy => {
            paint.fill = th.secondary_color;
            paint.stroke = th.secondary_border;
        },
        .outsource => {
            paint.fill = th.activation_bkg;
            paint.stroke = th.activation_border;
        },
        .market => {
            paint.fill = th.background;
            paint.stroke = th.line_color;
            paint.dash = &dash_market;
        },
    }
}

fn emitNodes(canvas: *Canvas, model: Model, placed: []const PlacedNode) !void {
    const th = canvas.opts.theme;
    for (placed, 0..) |at, index| {
        const node = model.nodes[index];
        var paint: scene.Paint = .{ .stroke_width = 1.2 };
        var radius: f32 = 4.0;
        switch (node.kind) {
            .anchor => {
                paint.fill = th.secondary_color;
                paint.stroke = th.secondary_border;
                radius = 8.0;
            },
            .pipeline_component => {
                paint.fill = th.tertiary;
                paint.stroke = th.actor_border;
                radius = 3.0;
            },
            .component => {
                if (node.pipeline_parent) radius = 2.0;
                applyComponentStyle(&paint, node.strategy, th);
            },
        }
        const rect: scene.Rect = .{
            .x = at.cx - at.w / 2.0,
            .y = at.cy - at.h / 2.0,
            .w = at.w,
            .h = at.h,
        };
        try canvas.addRect(rect, radius, paint);
        const line_count: f32 = @floatFromInt(at.lines.len);
        const first_y = at.cy - (line_count - 1.0) * at.line_height / 2.0;
        const weight: scene.FontWeight = if (at.bold) .bold else .normal;
        for (at.lines, 0..) |line, line_index| {
            const offset: f32 = @floatFromInt(line_index);
            const y = first_y + offset * at.line_height;
            try canvas.addText(
                .{ .x = at.cx, .y = y },
                line,
                at.text_size,
                .middle,
                weight,
                th.text_color,
            );
        }
        if (node.inertia) {
            try canvas.addRect(
                .{ .x = at.cx + at.w / 2.0 + 4.0, .y = at.cy - at.h / 2.0, .w = 3.0, .h = at.h },
                1,
                .{ .fill = th.line_color },
            );
        }
    }
}

fn rectsOverlap(x: f32, y: f32, w: f32, h: f32, other: scene.Rect) bool {
    const margin: f32 = 4.0;
    if (x + w + margin <= other.x) return false;
    if (x >= other.x + other.w + margin) return false;
    if (y + h + margin <= other.y) return false;
    if (y >= other.y + other.h + margin) return false;
    return true;
}

fn avoidNoteOverlap(start_x: f32, y: f32, w: f32, h: f32, obstacles: []const scene.Rect) f32 {
    var x = start_x;
    var attempts: usize = 0;
    const max_attempts = obstacles.len + 8;
    while (attempts < max_attempts) : (attempts += 1) {
        var hit: ?scene.Rect = null;
        for (obstacles) |other| {
            if (rectsOverlap(x, y, w, h, other)) {
                hit = other;
                break;
            }
        }
        const other = hit orelse break;
        x = other.x + other.w + 6.0;
    }
    return x;
}

fn emitNotes(
    arena: Allocator,
    canvas: *Canvas,
    model: Model,
    placed: []const PlacedNode,
    bars: []const PipelineBar,
    frame: Frame,
    opts: Options,
    metrics: Metrics,
) !void {
    if (model.notes.len == 0) return;
    const th = canvas.opts.theme;
    var obstacles: std.ArrayList(scene.Rect) = .empty;
    for (placed) |at| {
        try obstacles.append(
            arena,
            .{ .x = at.cx - at.w / 2.0, .y = at.cy - at.h / 2.0, .w = at.w, .h = at.h },
        );
    }
    for (bars) |bar| {
        if (bar.active) try obstacles.append(arena, bar.rect);
    }
    for (model.notes) |note| {
        const block = try wrapText(arena, opts.measurer, note.text, metrics.note_size, .{}, 200);
        const box_w = block.width + 16.0;
        const box_h = block.height + 12.0;
        const y = mapY(frame, note.visibility) - box_h / 2.0;
        const x = avoidNoteOverlap(mapX(frame, note.evolution), y, box_w, box_h, obstacles.items);
        const rect: scene.Rect = .{ .x = x, .y = y, .w = box_w, .h = box_h };
        try obstacles.append(arena, rect);
        try canvas.addRect(rect, 4, .{
            .fill = th.note_bkg,
            .stroke = th.note_border,
            .stroke_width = 1.0,
        });
        var line_y = y + 6.0 + block.line_height / 2.0;
        for (block.lines) |line| {
            try canvas.addText(
                .{ .x = x + 8.0, .y = line_y },
                line,
                metrics.note_size,
                .start,
                .normal,
                th.text_color,
            );
            line_y += block.line_height;
        }
    }
}

fn sortAnnotationIndices(indices: []usize, annotations: []const Annotation) void {
    var i: usize = 1;
    while (i < indices.len) : (i += 1) {
        const current = indices[i];
        const current_number = annotations[current].number;
        var j = i;
        while (j > 0 and annotations[indices[j - 1]].number > current_number) : (j -= 1) {
            indices[j] = indices[j - 1];
        }
        indices[j] = current;
    }
}

fn emitAnnotations(
    arena: Allocator,
    canvas: *Canvas,
    model: Model,
    frame: Frame,
    opts: Options,
    metrics: Metrics,
) !void {
    const th = canvas.opts.theme;
    for (model.annotations) |annotation| {
        const number_text = try arena.print("{d}", .{annotation.number});
        const number_width = opts.measurer.width(number_text, metrics.tick_size, .{ .bold = true });
        const radius = @max(9.0, number_width / 2.0 + 4.0);
        const cx = mapX(frame, annotation.point.evolution);
        const cy = mapY(frame, annotation.point.visibility);
        try canvas.addEllipse(
            .{ .x = cx - radius, .y = cy - radius, .w = 2.0 * radius, .h = 2.0 * radius },
            .{ .fill = th.background, .stroke = th.line_color, .stroke_width = 1.2 },
        );
        try canvas.addText(
            .{ .x = cx, .y = cy },
            number_text,
            metrics.tick_size,
            .middle,
            .bold,
            th.text_color,
        );
    }
    var indices: std.ArrayList(usize) = .empty;
    for (model.annotations, 0..) |annotation, index| {
        if (annotation.text.len > 0) try indices.append(arena, index);
    }
    if (indices.items.len == 0) return;
    sortAnnotationIndices(indices.items, model.annotations);
    const legend_size = metrics.tiny_size + 1.0;
    const line_height = legend_size * 1.3;
    var lines: std.ArrayList([]const u8) = .empty;
    var width_max: f32 = 0;
    for (indices.items) |index| {
        const annotation = model.annotations[index];
        const raw = try arena.print("{d}. {s}", .{ annotation.number, annotation.text });
        const block = try wrapText(arena, opts.measurer, raw, legend_size, .{}, 260);
        for (block.lines) |line| {
            try lines.append(arena, line);
            width_max = @max(width_max, opts.measurer.width(line, legend_size, .{}));
        }
    }
    const box_w = width_max + 20.0;
    const line_count: f32 = @floatFromInt(lines.items.len);
    const box_h = line_count * line_height + 12.0;
    var box_x: f32 = frame.left;
    var box_y: f32 = frame.bottom + 80.0;
    if (model.annotations_box) |point| {
        const desired_x = mapX(frame, point.evolution);
        const desired_y = mapY(frame, point.visibility);
        box_x = clampF32(desired_x, frame.left, @max(frame.left, frame.right - box_w));
        box_y = clampF32(desired_y, frame.top, @max(frame.top, frame.bottom - box_h));
    }
    try canvas.addRect(
        .{ .x = box_x, .y = box_y, .w = box_w, .h = box_h },
        4,
        .{ .fill = th.background, .stroke = th.primary_border, .stroke_width = 1.0 },
    );
    var line_y = box_y + 6.0 + line_height / 2.0;
    for (lines.items) |line| {
        try canvas.addText(
            .{ .x = box_x + 10.0, .y = line_y },
            line,
            legend_size,
            .start,
            .normal,
            th.text_color,
        );
        line_y += line_height;
    }
}

fn emitForce(
    canvas: *Canvas,
    force: Force,
    frame: Frame,
    opts: Options,
    metrics: Metrics,
    th: Theme,
    forward: bool,
) !void {
    const text_width = opts.measurer.width(force.name, metrics.tiny_size, .{ .bold = true });
    const body_w = text_width + 16.0;
    const head: f32 = 10.0;
    const total_w = body_w + head;
    const half_h = metrics.force_height / 2.0;
    const px = mapX(frame, force.evolution);
    const py = mapY(frame, force.visibility);
    var points: [5]scene.Point = undefined;
    var text_cx: f32 = undefined;
    if (forward) {
        points = .{
            .{ .x = px, .y = py - half_h },
            .{ .x = px + body_w, .y = py - half_h },
            .{ .x = px + total_w, .y = py },
            .{ .x = px + body_w, .y = py + half_h },
            .{ .x = px, .y = py + half_h },
        };
        text_cx = px + body_w / 2.0;
    } else {
        points = .{
            .{ .x = px, .y = py },
            .{ .x = px + head, .y = py - half_h },
            .{ .x = px + total_w, .y = py - half_h },
            .{ .x = px + total_w, .y = py + half_h },
            .{ .x = px + head, .y = py + half_h },
        };
        text_cx = px + head + body_w / 2.0;
    }
    const accent = if (forward) th.primary_border else th.@"error";
    const fill = mixColor(th.background, accent, if (forward) 0.18 else 0.14);
    try canvas.addPolygon(&points, .{ .fill = fill, .stroke = accent, .stroke_width = 1.2 });
    try canvas.addText(
        .{ .x = text_cx, .y = py },
        force.name,
        metrics.tiny_size,
        .middle,
        .bold,
        th.text_color,
    );
}

fn emitForces(
    canvas: *Canvas,
    model: Model,
    frame: Frame,
    opts: Options,
    metrics: Metrics,
) !void {
    const th = canvas.opts.theme;
    for (model.accelerators) |force| try emitForce(canvas, force, frame, opts, metrics, th, true);
    for (model.deaccelerators) |force| try emitForce(
        canvas,
        force,
        frame,
        opts,
        metrics,
        th,
        false,
    );
}

fn emitTitle(canvas: *Canvas, model: Model, frame: Frame, metrics: Metrics) !void {
    if (!frame.title_present) return;
    const title = model.title orelse return;
    if (title.len == 0) return;
    const th = canvas.opts.theme;
    try canvas.addText(
        .{ .x = frame.left + frame.width / 2.0, .y = frame.title_center_y },
        title,
        metrics.title_size,
        .middle,
        .bold,
        th.text_color,
    );
}

/// Lays out a parsed model into a `scene.Scene`. All scene storage lives in
/// `arena`; the scene borrows model strings, which must outlive it.
pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    if (model.links.len > opts.limits.max_edges) return error.TooManyEdges;
    const th = opts.theme;
    const metrics: Metrics = .init(th);
    const nominal = nominalSize(model);
    const frame = computeFrame(model, nominal, metrics);
    const bands = try computeBands(arena, model);
    const placed = try placeNodes(arena, model, frame, opts, metrics);
    const bars = try placePipelines(arena, model, placed, frame);
    positionPipelineParents(model, placed, bars, frame);
    var canvas: Canvas = .init(arena, opts);
    try emitBackground(arena, &canvas, frame, bands, opts, metrics);
    try emitPipelines(&canvas, bars);
    try emitEdges(arena, &canvas, model, placed, opts, metrics);
    try emitTrends(&canvas, model, placed, frame);
    try emitNodes(&canvas, model, placed);
    try emitNotes(arena, &canvas, model, placed, bars, frame, opts, metrics);
    try emitAnnotations(arena, &canvas, model, frame, opts, metrics);
    try emitForces(&canvas, model, frame, opts, metrics);
    try emitTitle(&canvas, model, frame, metrics);
    return canvas.finish(nominal, model, th);
}

/// Parses and lays out a wardley-beta diagram. `text` is expected to be
/// preprocessed (frontmatter/directives/comments stripped, CRLF normalized);
/// inline `%%` comments are also stripped here.
pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

// --- Tests ----------------------------------------------------------------

fn testArena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

fn renderSvg(arena: Allocator, source: []const u8, opts: Options, buffer: []u8) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var writer: Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    return writer.buffered();
}

fn checkSceneGeometry(sc: scene.Scene, opts: Options) !void {
    const box = sc.view_box;
    try testing.expect(box.isFinite());
    try testing.expect(box.w > 0);
    try testing.expect(box.h > 0);
    const eps: f32 = 0.05;
    for (sc.items) |item| {
        switch (item) {
            .rect => |rect| {
                try testing.expect(rect.rect.isFinite());
                try expectInside(rect.rect, box, eps);
            },
            .ellipse => |ellipse| {
                try testing.expect(ellipse.rect.isFinite());
                try expectInside(ellipse.rect, box, eps);
            },
            .path => |path| {
                var min_x = math.inf(f32);
                var max_x = -math.inf(f32);
                var min_y = math.inf(f32);
                var max_y = -math.inf(f32);
                for (path.ops) |op| {
                    switch (op) {
                        .move_to, .line_to => |point| {
                            try testing.expect(point.isFinite());
                            min_x = @min(min_x, point.x);
                            max_x = @max(max_x, point.x);
                            min_y = @min(min_y, point.y);
                            max_y = @max(max_y, point.y);
                        },
                        .quad_to => |quad| {
                            min_x = @min(min_x, @min(quad.ctrl.x, quad.to.x));
                            max_x = @max(max_x, @max(quad.ctrl.x, quad.to.x));
                            min_y = @min(min_y, @min(quad.ctrl.y, quad.to.y));
                            max_y = @max(max_y, @max(quad.ctrl.y, quad.to.y));
                        },
                        .cubic_to => |cubic| {
                            min_x = @min(min_x, @min(cubic.c1.x, @min(cubic.c2.x, cubic.to.x)));
                            max_x = @max(max_x, @max(cubic.c1.x, @max(cubic.c2.x, cubic.to.x)));
                            min_y = @min(min_y, @min(cubic.c1.y, @min(cubic.c2.y, cubic.to.y)));
                            max_y = @max(max_y, @max(cubic.c1.y, @max(cubic.c2.y, cubic.to.y)));
                        },
                        .arc_to => |arc| {
                            min_x = @min(min_x, arc.to.x);
                            max_x = @max(max_x, arc.to.x);
                            min_y = @min(min_y, arc.to.y);
                            max_y = @max(max_y, arc.to.y);
                        },
                        .close => {},
                    }
                }
                if (min_x < math.inf(f32)) {
                    try expectInside(.{
                        .x = min_x,
                        .y = min_y,
                        .w = max_x - min_x,
                        .h = max_y - min_y,
                    }, box, eps);
                }
            },
            .text => |label| {
                try testing.expect(label.pos.isFinite());
                const width = opts.measurer.width(
                    label.text,
                    label.size,
                    .{ .bold = label.weight == .bold },
                );
                const x0 = switch (label.anchor) {
                    .start => label.pos.x,
                    .middle => label.pos.x - width / 2.0,
                    .end => label.pos.x - width,
                };
                try expectInside(.{
                    .x = x0,
                    .y = label.pos.y - label.size / 2.0,
                    .w = width,
                    .h = label.size,
                }, box, eps);
            },
        }
    }
}

fn expectInside(rect: scene.Rect, box: scene.Rect, eps: f32) !void {
    try testing.expect(rect.x >= box.x - eps);
    try testing.expect(rect.y >= box.y - eps);
    try testing.expect(rect.x + rect.w <= box.x + box.w + eps);
    try testing.expect(rect.y + rect.h <= box.y + box.h + eps);
}

fn sceneText(arena: Allocator, sc: scene.Scene) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (sc.items) |item| {
        if (item != .text) continue;
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, item.text.text);
    }
    return out.toOwnedSlice(arena);
}

test "wardley parse basic components, anchors, links, and title" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\ntitle Example\ncomponent Alpha [0.2, 0.1]\n" ++
        "component Beta [0.4, 0.3]\nAlpha -> Beta\n";
    const model = try parse(arena, source);
    try testing.expectEqualStrings("Example", model.title.?);
    try testing.expectEqual(@as(usize, 2), model.nodes.len);
    try testing.expectEqualStrings("Alpha", model.nodes[0].label);
    try testing.expectEqual(@as(f32, 0.2), model.nodes[0].visibility);
    try testing.expectEqual(@as(f32, 0.1), model.nodes[0].evolution);
    try testing.expectEqual(@as(usize, 1), model.links.len);
    try testing.expectEqualStrings("Alpha", model.links[0].source);
    try testing.expectEqualStrings("Beta", model.links[0].target);
    try testing.expectEqual(LinkFlow.dependency, model.links[0].flow);
}

test "wardley parse anchors, evolve, and decorators" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\nanchor on-call engineer [0.9, 0.95]\n" ++
        "component API [0.6, 0.7] (build)\ncomponent Database [0.4, 0.5] (buy) (inertia)\n" ++
        "component Cache [0.5, 0.6] (outsource)\ncomponent Cloud [0.3, 0.8] (market)\n" ++
        "component Legacy [0.2, 0.2] inertia\ncomponent real-time processing [0.5, 0.5]\n" ++
        "evolve Cache 0.62\n";
    const model = try parse(arena, source);
    try testing.expectEqual(@as(usize, 7), model.nodes.len);
    try testing.expectEqual(NodeKind.anchor, model.nodes[0].kind);
    try testing.expectEqualStrings("on-call engineer", model.nodes[0].label);
    try testing.expectEqual(@as(f32, 0.95), model.nodes[0].evolution);
    try testing.expectEqual(@as(f32, 0.9), model.nodes[0].visibility);
    try testing.expectEqual(SourceStrategy.build, model.nodes[1].strategy.?);
    try testing.expectEqual(SourceStrategy.buy, model.nodes[2].strategy.?);
    try testing.expect(model.nodes[2].inertia);
    try testing.expectEqual(SourceStrategy.outsource, model.nodes[3].strategy.?);
    try testing.expectEqual(SourceStrategy.market, model.nodes[4].strategy.?);
    try testing.expect(model.nodes[5].inertia);
    try testing.expectEqualStrings("real-time processing", model.nodes[6].label);
    try testing.expectEqual(@as(usize, 1), model.evolves.len);
    try testing.expectEqualStrings("Cache", model.evolves[0].node_id);
    try testing.expectEqual(@as(f32, 0.62), model.evolves[0].target);
}

test "wardley parse evolution stages, dual labels, and boundaries" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const plain = try parse(
        arena,
        "wardley-beta\nevolution Genesis -> Custom -> Product -> Commodity\n",
    );
    try testing.expectEqual(@as(usize, 4), plain.stages.len);
    try testing.expectEqualStrings("Genesis", plain.stages[0].name);
    try testing.expectEqualStrings("Commodity", plain.stages[3].name);
    try testing.expect(plain.stages[0].boundary == null);

    const dual = try parse(
        arena,
        "wardley-beta\nevolution Genesis / Concept -> Custom / Emerging -> " ++
            "Product / Converging -> Commodity / Accepted\ncomponent A [0.5, 0.5]\n",
    );
    try testing.expectEqualStrings("Genesis / Concept", dual.stages[0].name);
    try testing.expectEqualStrings("Commodity / Accepted", dual.stages[3].name);

    const widths = try parse(
        arena,
        "wardley-beta\nevolution Genesis@0.3 / Concept -> Custom@0.6 -> " ++
            "Product@0.85 -> Commodity@1.0\n",
    );
    try testing.expectEqualStrings("Genesis / Concept", widths.stages[0].name);
    try testing.expectEqual(@as(f32, 0.3), widths.stages[0].boundary.?);
    try testing.expectEqual(@as(f32, 0.6), widths.stages[1].boundary.?);
    try testing.expectEqual(@as(f32, 0.85), widths.stages[2].boundary.?);
    try testing.expectEqual(@as(f32, 1.0), widths.stages[3].boundary.?);
}

test "wardley parse pipeline components inherit parent visibility" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\ntitle Test Pipeline\ncomponent Kettle [0.45, 0.57]\n" ++
        "pipeline Kettle {\n  component Campfire Kettle [0.35] label [-60, 35]\n" ++
        "  component Electric Kettle [0.53]\n}\nWater -> Electric Kettle\n";
    const model = try parse(arena, source);
    try testing.expectEqual(@as(usize, 3), model.nodes.len);
    const kettle = model.nodes[0];
    const campfire = model.nodes[1];
    const electric = model.nodes[2];
    try testing.expect(kettle.pipeline_parent);
    try testing.expectEqualStrings("Kettle_Campfire Kettle", campfire.id);
    try testing.expectEqualStrings("Campfire Kettle", campfire.label);
    try testing.expectEqual(NodeKind.pipeline_component, campfire.kind);
    try testing.expectEqual(kettle.visibility, campfire.visibility);
    try testing.expectEqual(kettle.visibility, electric.visibility);
    try testing.expectEqual(@as(f32, 0.35), campfire.evolution);
    try testing.expectEqual(@as(f32, 0.53), electric.evolution);
    const offset = campfire.label_offset.?;
    try testing.expectEqual(@as(f32, -60), offset.dx);
    try testing.expectEqual(@as(f32, 35), offset.dy);
    try testing.expectEqual(@as(usize, 1), model.pipelines.len);
    try testing.expectEqualStrings("Kettle", model.pipelines[0].parent_id);
    try testing.expectEqual(@as(usize, 2), model.pipelines[0].component_ids.len);
    // Links by label resolve to the synthetic pipeline component id.
    try testing.expectEqualStrings("Kettle_Electric Kettle", model.links[0].target);
}

test "wardley parse link types and labels" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\ncomponent User [0.90, 0.95]\ncomponent App [0.75, 0.75]\n" ++
        "component API [0.60, 0.60]\ncomponent Cache [0.65, 0.45]\n" ++
        "component Database [0.15, 0.80]\n" ++
        "User -> App\nApp +> API\nAPI -> Database\nAPI +<> Cache\n" ++
        "Cache +'backup'> Database\nA->B\nfoo-bar->baz\nX -.-> Y; note here\n" ++
        "\"Mobile App\" +<> API; constraint\n";
    const model = try parse(arena, source);
    try testing.expectEqual(@as(usize, 9), model.links.len);
    try testing.expectEqual(LinkFlow.dependency, model.links[0].flow);
    try testing.expectEqual(LinkFlow.forward, model.links[1].flow);
    try testing.expectEqual(LinkFlow.dependency, model.links[2].flow);
    try testing.expectEqual(LinkFlow.bidirectional, model.links[3].flow);
    try testing.expectEqual(LinkFlow.forward, model.links[4].flow);
    try testing.expectEqualStrings("backup", model.links[4].label.?);
    try testing.expectEqualStrings("A", model.links[5].source);
    try testing.expectEqualStrings("B", model.links[5].target);
    try testing.expectEqualStrings("foo-bar", model.links[6].source);
    try testing.expectEqualStrings("baz", model.links[6].target);
    try testing.expect(model.links[7].dashed);
    try testing.expectEqualStrings("note here", model.links[7].label.?);
    try testing.expectEqualStrings("Mobile App", model.links[8].source);
    try testing.expectEqual(LinkFlow.bidirectional, model.links[8].flow);
    try testing.expectEqualStrings("constraint", model.links[8].label.?);
}

test "wardley parse notes, annotations, forces, and size" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\ntitle Test Annotations\nsize [1200, 900]\n" ++
        "component API [0.6, 0.7]\nnote \"Critical decision point\" [0.65, 0.55]\n" ++
        "annotations [0.10, 0.90]\nannotation 1,[0.60, 0.65] \"Critical component\"\n" ++
        "annotation 2,[0.5, 0.5] \"Performance layer\"\n" ++
        "accelerator \"Cloud Native\" [0.20, 0.85]\ndeaccelerator \"Legacy Data\" [0.40, 0.35]\n";
    const model = try parse(arena, source);
    try testing.expectEqual(@as(f32, 1200), model.size.?.width);
    try testing.expectEqual(@as(f32, 900), model.size.?.height);
    try testing.expectEqual(@as(usize, 1), model.notes.len);
    try testing.expectEqualStrings("Critical decision point", model.notes[0].text);
    try testing.expectEqual(@as(f32, 0.65), model.notes[0].visibility);
    try testing.expectEqual(@as(f32, 0.55), model.notes[0].evolution);
    const box = model.annotations_box.?;
    try testing.expectEqual(@as(f32, 0.10), box.visibility);
    try testing.expectEqual(@as(f32, 0.90), box.evolution);
    try testing.expectEqual(@as(usize, 2), model.annotations.len);
    try testing.expectEqual(@as(u32, 1), model.annotations[0].number);
    try testing.expectEqualStrings("Critical component", model.annotations[0].text);
    try testing.expectEqual(@as(f32, 0.60), model.annotations[0].point.visibility);
    try testing.expectEqual(@as(f32, 0.65), model.annotations[0].point.evolution);
    try testing.expectEqual(@as(usize, 1), model.accelerators.len);
    try testing.expectEqualStrings("Cloud Native", model.accelerators[0].name);
    try testing.expectEqual(@as(f32, 0.20), model.accelerators[0].visibility);
    try testing.expectEqual(@as(f32, 0.85), model.accelerators[0].evolution);
    try testing.expectEqual(@as(usize, 1), model.deaccelerators.len);
    try testing.expectEqualStrings("Legacy Data", model.deaccelerators[0].name);
}

test "wardley parse accessible fields and empty map" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const model = try parse(arena, "wardley-beta\naccTitle: Accessible\naccDescr: Described\n");
    try testing.expectEqualStrings("Accessible", model.acc_title.?);
    try testing.expectEqualStrings("Described", model.acc_descr.?);
    try testing.expectEqual(@as(usize, 0), model.nodes.len);
    const sc = try layout(arena, model, .{});
    try testing.expectEqualStrings("Accessible", sc.title.?);
    try testing.expectEqualStrings("Described", sc.desc.?);
    try checkSceneGeometry(sc, .{});
    const block = try parse(arena, "wardley-beta\naccDescr {\n  line one\n  line two\n}\n");
    try testing.expectEqualStrings("line one\nline two", block.acc_descr.?);
}

test "wardley parse rejects malformed input" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "wardley-beta\ncomponent\n"));
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "wardley-beta\ncomponent A [0.5]\n"),
    );
    try testing.expectError(
        error.InvalidCoordinate,
        parse(arena, "wardley-beta\ncomponent A [150.5, 0.5]\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "wardley-beta\nnote text [0.1, 0.2]\n"),
    );
    try testing.expectError(error.InvalidSyntax, parse(arena, "wardley-beta\nA B\n"));
    try testing.expectError(error.InvalidSize, parse(arena, "wardley-beta\nsize [0, 600]\n"));
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "wardley-beta\npipeline P {\n component A [0.5]\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "wardley-beta\ncomponent A [0.5, 0.5] (bogus)\n"),
    );
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(arena, "wardley-beta\nevolution S0");
    for (1..33) |index| {
        try many.print(arena, " -> S{d}", .{index});
    }
    try testing.expectError(error.TooManyStages, parse(arena, many.items));
}

test "wardley parse unknown pipeline parent" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    try testing.expectError(
        error.UnknownPipelineParent,
        parse(arena, "wardley-beta\npipeline Missing {\n  component A [0.5]\n}\n"),
    );
}

test "wardley render produces deterministic valid SVG with labels" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\ntitle Tea Shop Value Chain\n\nanchor Business [0.95, 0.63]\n" ++
        "component Cup of Tea [0.79, 0.61]\ncomponent Tea [0.63, 0.81]\n" ++
        "component Hot Water [0.52, 0.80]\ncomponent Kettle [0.43, 0.35]\n" ++
        "component Power [0.10, 0.70]\n\nBusiness -> Cup of Tea\nCup of Tea -> Tea\n" ++
        "Cup of Tea -> Hot Water\nHot Water -> Kettle\nKettle -> Power\n\n" ++
        "evolve Kettle 0.62\nevolve Power 0.89\n\n" ++
        "note \"Standardising power allows Kettles to evolve faster\" [0.30, 0.49]\n";
    var buffer: [64 * 1024]u8 = undefined;
    const first = try renderSvg(arena, source, .{}, &buffer);
    try testing.expectStringStartsWith(first, "<svg ");
    try testing.expectStringEndsWith(first, "</g></svg>");
    try testing.expect(mem.find(u8, first, "NaN") == null);
    try testing.expect(mem.find(u8, first, "inf") == null);
    for ([_][]const u8{
        "Tea Shop Value Chain",
        "Business",
        "Cup of Tea",
        "Kettle",
        "Genesis",
        "Custom Built",
        "Product",
        "Commodity",
        "Evolution",
        "Visibility",
    }) |needle| {
        try testing.expect(mem.find(u8, first, needle) != null);
    }
    var again_buffer: [64 * 1024]u8 = undefined;
    const second = try renderSvg(arena, source, .{}, &again_buffer);
    try testing.expectEqualStrings(first, second);
    const sc = try renderScene(arena, source, .{});
    try checkSceneGeometry(sc, .{});
}

test "wardley layout maps evolution right and visibility up" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\ncomponent Low [0.1, 0.2]\ncomponent High [0.9, 0.8]\n";
    const sc = try renderScene(arena, source, .{});
    var low_pos: ?scene.Point = null;
    var high_pos: ?scene.Point = null;
    for (sc.items) |item| {
        if (item != .text) continue;
        if (mem.eql(u8, item.text.text, "Low")) low_pos = item.text.pos;
        if (mem.eql(u8, item.text.text, "High")) high_pos = item.text.pos;
    }
    const low = low_pos.?;
    const high = high_pos.?;
    try testing.expect(high.x > low.x);
    try testing.expect(high.y < low.y);
    try checkSceneGeometry(sc, .{});
}

test "wardley layout link flow arrowheads and styles" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\ncomponent A [0.2, 0.2]\ncomponent B [0.8, 0.2]\n" ++
        "component C [0.8, 0.8]\ncomponent D [0.2, 0.8]\n" ++
        "A -> B\nB +> C\nC +< D\nD +<> A\nA -.-> C; dashed label\n";
    const sc = try renderScene(arena, source, .{});
    var arrowheads: usize = 0;
    var dashed_paths: usize = 0;
    for (sc.items) |item| {
        if (item != .path) continue;
        const paint = item.path.paint;
        if (paint.fill != null and paint.stroke == null) arrowheads += 1;
        if (paint.stroke != null and paint.dash.len > 0) dashed_paths += 1;
    }
    // dependency 1, forward 1, backward 1, bidirectional 2, dashed dependency 1.
    try testing.expectEqual(@as(usize, 6), arrowheads);
    try testing.expect(dashed_paths >= 1);
    const text = try sceneText(arena, sc);
    try testing.expect(mem.find(u8, text, "dashed label") != null);
    try checkSceneGeometry(sc, .{});
}

test "wardley layout custom size, title, theme, and annotations" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\ntitle Software Platform Strategy\nsize [1100, 800]\n" ++
        "evolution Genesis@0.25 -> Custom@0.5 -> Product@0.75 -> Commodity@1.0\n" ++
        "anchor Customer [0.90, 0.95]\ncomponent \"Mobile App\" [0.80, 0.85] (build)\n" ++
        "component \"Web App\" [0.75, 0.80] label [-60, 10] (build)\n" ++
        "component \"Database\" [0.50, 0.45] (buy) (inertia)\n" ++
        "Customer -> \"Mobile App\"\n\"Mobile App\" -> \"Database\"\n" ++
        "evolve \"Database\" 0.75\naccelerator \"Cloud Native\" [0.20, 0.85]\n" ++
        "deaccelerator \"Legacy Data\" [0.45, 0.35]\nannotations [0.10, 0.20]\n" ++
        "annotation 1,[0.78, 0.82] \"User touchpoints\"\n" ++
        "annotation 2,[0.70, 0.60] \"Integration layer\"\n" ++
        "note \"Migrate to cloud-native database\" [0.60, 0.50]\n";
    const opts: Options = .{
        .theme = .{ .primary_color = .{ .r = 0xDD, .g = 0xEE, .b = 0xFF, .a = 1.0 } },
    };
    const sc = try renderScene(arena, source, opts);
    try testing.expect(sc.view_box.w >= 1100);
    try testing.expect(sc.view_box.h >= 800);
    try checkSceneGeometry(sc, opts);
    const text = try sceneText(arena, sc);
    for ([_][]const u8{
        "Software Platform Strategy",
        "Customer",
        "Mobile App",
        "Web App",
        "Database",
        "Cloud Native",
        "Legacy Data",
        "1. User touchpoints",
        "2. Integration layer",
        "Migrate to cloud-native database",
        "Evolution",
    }) |needle| {
        if (mem.find(u8, text, needle) == null) {
            print("missing {s} in:\n{s}\n", .{ needle, text });
            return error.TestUnexpectedResult;
        }
    }
    var found_custom_fill = false;
    for (sc.items) |item| {
        if (item != .rect) continue;
        if (item.rect.paint.fill) |fill| {
            if (fill.r == 0xDD and fill.g == 0xEE and fill.b == 0xFF) found_custom_fill = true;
        }
    }
    try testing.expect(found_custom_fill);
}

test "wardley layout pipeline draws bar and keeps component labels" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\ntitle Pipeline Evolution\n\n" ++
        "component Database [0.40, 0.60]\n\n" ++
        "pipeline Database {\n  component \"File System\" [0.25]\n" ++
        "  component \"SQL DB\" [0.50]\n" ++
        "  component \"NoSQL\" [0.70]\n  component \"Cloud DB\" [0.85]\n}\n";
    const sc = try renderScene(arena, source, .{});
    try checkSceneGeometry(sc, .{});
    const text = try sceneText(arena, sc);
    for ([_][]const u8{
        "Database",
        "File System",
        "SQL DB",
        "NoSQL",
        "Cloud DB",
        "Genesis",
        "Commodity",
    }) |needle| {
        try testing.expect(mem.find(u8, text, needle) != null);
    }
    var pipeline_rects: usize = 0;
    for (sc.items) |item| {
        if (item != .rect) continue;
        if (item.rect.paint.dash.len > 0) pipeline_rects += 1;
    }
    try testing.expectEqual(@as(usize, 1), pipeline_rects);
}

const docs_expected_labels = [_][]const []const u8{
    &.{
        "Tea Shop Value Chain",
        "Business",
        "Cup of Tea",
        "Kettle",
        "Standardising power allows Kettles to evolve faster",
    },
    &.{"Your Map Title"},
    &.{ "Coordinate Examples", "Infrastructure", "Product", "User Need" },
    &.{ "Components", "API", "Database", "Custom Service" },
    &.{ "Hyphenated Names", "real-time processing", "end-user" },
    &.{ "Anchors", "Customer", "Business", "Service" },
    &.{ "Inertia", "Legacy System", "New Platform" },
    &.{
        "Sourcing Strategy",
        "Custom App",
        "Off-the-shelf Tool",
        "Managed Service",
        "Cloud Platform",
    },
    &.{ "Link Types", "User", "API", "backup" },
    &.{ "Evolution", "Database", "API" },
    &.{ "Pipeline Evolution", "File System", "SQL DB", "NoSQL", "Cloud DB" },
    &.{ "Custom Stages", "Unmodelled", "Divergent", "Convergent", "Modelled" },
    &.{ "Dual Label Stages", "Genesis / Concept", "Commodity / Accepted" },
    &.{ "Custom Widths", "Genesis", "Custom", "Product", "Commodity" },
    &.{ "Notes", "Critical decision point", "High risk area" },
    &.{ "Annotations", "1. Critical component", "2. Performance layer", "3. Data persistence" },
    &.{ "Forces", "AI Adoption", "Legacy Constraints" },
    &.{ "Custom Size", "Custom Size" },
    &.{
        "Software Platform Strategy",
        "Mobile App",
        "Cloud Native",
        "Legacy Data",
        "3. Data persistence",
        "Migrate to cloud-native database",
    },
};

test "wardley docs corpus renders all 19 examples with finite geometry and determinism" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const data = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/wardley-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{});
    const items = parsed.array.items;
    try testing.expectEqual(@as(usize, 19), items.len);
    for (items, 0..) |item, index| {
        const source = stripFrontmatter(item.string);
        const model = try parse(arena, source);
        const sc = try renderScene(arena, source, .{});
        try checkSceneGeometry(sc, .{});
        const text = try sceneText(arena, sc);
        for (docs_expected_labels[index]) |needle| {
            if (mem.find(u8, text, needle) == null) {
                print("example {d}: missing '{s}' in:\n{s}\n", .{ index, needle, text });
                return error.TestUnexpectedResult;
            }
        }
        for (model.nodes) |node| {
            if (mem.find(u8, text, node.label) == null) {
                print(
                    "example {d}: missing node label '{s}' in:\n{s}\n",
                    .{ index, node.label, text },
                );
                return error.TestUnexpectedResult;
            }
        }
        for (model.notes) |note| {
            if (mem.find(u8, text, note.text) == null) {
                print(
                    "example {d}: missing note '{s}' in:\n{s}\n",
                    .{ index, note.text, text },
                );
                return error.TestUnexpectedResult;
            }
        }
        for (model.annotations) |annotation| {
            if (mem.find(u8, text, annotation.text) == null) {
                print(
                    "example {d}: missing annotation '{s}'\n",
                    .{ index, annotation.text },
                );
                return error.TestUnexpectedResult;
            }
        }
        for (model.accelerators) |force| {
            try testing.expect(mem.find(u8, text, force.name) != null);
        }
        for (model.deaccelerators) |force| {
            try testing.expect(mem.find(u8, text, force.name) != null);
        }
        for (model.stages) |stage| {
            try testing.expect(mem.find(u8, text, stage.name) != null);
        }
        if (model.title) |title| {
            try testing.expect(mem.find(u8, text, title) != null);
        }
        var buffer: [128 * 1024]u8 = undefined;
        const svg = try renderSvg(arena, source, .{}, &buffer);
        try testing.expectStringStartsWith(svg, "<svg ");
        try testing.expectStringEndsWith(svg, "</g></svg>");
        try testing.expect(mem.find(u8, svg, "NaN") == null);
        try testing.expect(mem.find(u8, svg, "inf") == null);
        var again_buffer: [128 * 1024]u8 = undefined;
        const again = try renderSvg(arena, source, .{}, &again_buffer);
        try testing.expectEqualStrings(svg, again);
    }
}

test "wardley docs example features parse as expected" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const data = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/wardley-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{});
    const items = parsed.array.items;
    const tea = try parse(arena, items[0].string);
    try testing.expectEqual(@as(usize, 6), tea.nodes.len);
    try testing.expectEqual(@as(usize, 5), tea.links.len);
    try testing.expectEqual(@as(usize, 2), tea.evolves.len);
    try testing.expectEqual(@as(usize, 1), tea.notes.len);
    const link_types = try parse(arena, items[8].string);
    try testing.expectEqual(@as(usize, 5), link_types.links.len);
    try testing.expectEqual(LinkFlow.forward, link_types.links[1].flow);
    try testing.expectEqual(LinkFlow.bidirectional, link_types.links[3].flow);
    try testing.expectEqualStrings("backup", link_types.links[4].label.?);
    const pipeline = try parse(arena, items[10].string);
    try testing.expectEqual(@as(usize, 1), pipeline.pipelines.len);
    try testing.expectEqual(@as(usize, 4), pipeline.pipelines[0].component_ids.len);
    const stages = try parse(arena, items[13].string);
    try testing.expectEqual(@as(f32, 0.2), stages.stages[0].boundary.?);
    try testing.expectEqual(@as(f32, 1.0), stages.stages[3].boundary.?);
    const annotations = try parse(arena, items[15].string);
    try testing.expectEqual(@as(usize, 3), annotations.annotations.len);
    try testing.expect(annotations.annotations_box != null);
    const forces = try parse(arena, items[16].string);
    try testing.expectEqual(@as(usize, 1), forces.accelerators.len);
    try testing.expectEqual(@as(usize, 1), forces.deaccelerators.len);
    const full = try parse(arena, items[18].string);
    try testing.expectEqual(@as(usize, 3), full.annotations.len);
    try testing.expectEqual(@as(usize, 2), full.notes.len);
    try testing.expectEqual(@as(usize, 2), full.evolves.len);
    try testing.expect(full.nodes.len >= 7);
}

test "wardley generated hundred component map renders" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "wardley-beta\ntitle Hundred Component Map\n");
    for (0..100) |index| {
        const row = index / 10;
        const column = index % 10;
        try source.print(arena, "component Node{d:0>2} [0.{d:0>2}, 0.{d:0>2}]\n", .{
            index,
            row * 10 + 5,
            column * 10 + 5,
        });
    }
    for (0..99) |index| {
        try source.print(arena, "Node{d:0>2} -> Node{d:0>2}\n", .{ index, index + 1 });
    }
    const sc = try renderScene(arena, source.items, .{});
    try checkSceneGeometry(sc, .{});
    const text = try sceneText(arena, sc);
    for (0..100) |index| {
        var name_buffer: [16]u8 = undefined;
        const name = try mem.print(&name_buffer, "Node{d:0>2}", .{index});
        try testing.expect(mem.find(u8, text, name) != null);
    }
    var again_buffer: [256 * 1024]u8 = undefined;
    const svg = try renderSvg(arena, source.items, .{}, &again_buffer);
    try testing.expect(svg.len > 1000);
    try testing.expect(mem.find(u8, svg, "NaN") == null);
}

fn stripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---\n")) return source;
    const rest = source[4..];
    const close = mem.find(u8, rest, "\n---\n") orelse return source;
    return rest[close + "\n---\n".len ..];
}

test "wardley layout separates overlapping nodes and skips broken links" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\ncomponent A [0.5, 0.5]\ncomponent B [0.5, 0.5]\n" ++
        "A -> B\nA -> Missing\nB -> B\n";
    const sc = try renderScene(arena, source, .{});
    try checkSceneGeometry(sc, .{});
    var pos_a: ?scene.Point = null;
    var pos_b: ?scene.Point = null;
    for (sc.items) |item| {
        if (item != .text) continue;
        if (mem.eql(u8, item.text.text, "A")) pos_a = item.text.pos;
        if (mem.eql(u8, item.text.text, "B")) pos_b = item.text.pos;
    }
    try testing.expect(pos_a != null);
    try testing.expect(pos_b != null);
    const a = pos_a.?;
    const b = pos_b.?;
    try testing.expect(@abs(a.x - b.x) > 1.0 or @abs(a.y - b.y) > 1.0);
}

test "wardley layout annotation legend without a box and empty map render" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\nannotation 2,[0.5, 0.5] \"Second\"\n" ++
        "annotation 1,[0.6, 0.65] \"First\"\n";
    const sc = try renderScene(arena, source, .{});
    try checkSceneGeometry(sc, .{});
    const text = try sceneText(arena, sc);
    try testing.expect(mem.find(u8, text, "1. First") != null);
    try testing.expect(mem.find(u8, text, "2. Second") != null);
    try testing.expect(mem.find(u8, text, "1. First").? < mem.find(u8, text, "2. Second").?);

    const empty = try renderScene(arena, "wardley-beta\n", .{});
    try checkSceneGeometry(empty, .{});
    try testing.expectEqual(@as(f32, 900), empty.view_box.w);
    try testing.expectEqual(@as(f32, 600), empty.view_box.h);
    const header_title = try parse(arena, "wardley-beta title Inline\n");
    try testing.expectEqualStrings("Inline", header_title.title.?);
}

test "wardley parse link ports after endpoints and paired flows" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\nA +> B +<; both\nA +< -> B +>\n" ++
        "A +'x'<> B\nA --> B\nA -.-> B; dashed\n";
    const model = try parse(arena, source);
    try testing.expectEqual(@as(usize, 5), model.links.len);
    try testing.expectEqual(LinkFlow.forward, model.links[0].flow);
    try testing.expectEqualStrings("both", model.links[0].label.?);
    try testing.expectEqual(LinkFlow.backward, model.links[1].flow);
    try testing.expectEqual(LinkFlow.bidirectional, model.links[2].flow);
    try testing.expectEqualStrings("x", model.links[2].label.?);
    try testing.expect(!model.links[3].dashed);
    try testing.expect(model.links[4].dashed);
    try testing.expectEqualStrings("dashed", model.links[4].label.?);
}

test "wardley respects the edge limit option" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source = "wardley-beta\ncomponent A [0.2, 0.2]\ncomponent B [0.8, 0.8]\n" ++
        "A -> B\nB -> A\n";
    const opts: Options = .{ .limits = .{ .max_edges = 1 } };
    try testing.expectError(error.TooManyEdges, renderScene(arena, source, opts));
}
