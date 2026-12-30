//! Event modeling diagram: parser, model, and layout.
//!
//! Syntax follows Mermaid 12.1.0's event modeling language (Langium parser
//! upstream, no Jison grammar): an `eventmodeling` header followed by time
//! frame statements `tf <id> <kind> <name> [->> <id>]... [[DataRef]] [{...}]`
//! and reset frame statements `rf ...`. `timeframe` and `resetframe` are
//! accepted as aliases for `tf` and `rf`. Kinds are `ui`, `cmd`/`command`,
//! `evt`/`event`, `rmo`/`readmodel`, and `pcr`/`processor`. Names may be
//! qualified as `Namespace.Name`. Data blocks `data <name> { ... }` define
//! example data that a frame references with `[[name]]`; inline data is
//! `{ ... }`, `"..."`, or `'...'`, optionally preceded by a backtick data type.
//! `title`, `accTitle:`, and `accDescr:` are accepted for completeness.
//!
//! The model is arena-owned: `parse` allocates frame, data block, relation,
//! and source id arrays in `arena`; plain identifiers and inline data borrow
//! `text`, while dedented data block content is arena-owned. Keep `text` and
//! `arena` alive while the model or a scene built from it is used. `layout`
//! allocates its item and path arrays in `arena`.
//!
//! Layout is a frame grid: columns are the frames in ascending numeric id
//! order, rows are the entity kinds in canonical order (UI, Processor,
//! Command, Read Model, Event; unused rows are omitted). Cards carry the frame
//! id, qualified entity name, and resolved data lines; arrows follow explicit
//! `->>` sources and the implicit nearest-earlier-frame-in-another-lane rule.
//!
//! Differences from Mermaid and the reference renderers: configuration and
//! theme frontmatter are ignored; `note`, `gwt`, and `entity` statements are
//! rejected with `error.InvalidSyntax` rather than rendered; data lines use
//! the inherited label font (the scene has no per-item font family); `->>`
//! references resolve only to frames that appear earlier in the document,
//! as in the reference model.

const std = @import("std");
const ascii = std.ascii;
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const Options = @import("../options.zig").Options;
const scene = @import("../scene.zig");
const svg = @import("../svg.zig");
const TextStyle = @import("../text.zig").Style;
const theme_mod = @import("../theme.zig");

pub const Kind = enum { ui, processor, command, readmodel, event };

/// Canonical row order, top to bottom.
const kind_order = [_]Kind{ .ui, .processor, .command, .readmodel, .event };
const kind_names = [_][]const u8{ "UI", "Processor", "Command", "Read Model", "Event" };

pub const Frame = struct {
    /// Frame number as written, for example "01".
    id: []const u8,
    /// Numeric frame id used to order grid columns.
    number: u64,
    kind: Kind,
    /// Qualified name as written, for example "Inventory.AddItem".
    entity: []const u8,
    namespace: ?[]const u8,
    name: []const u8,
    reset: bool,
    /// Explicit `->>` source frame ids; borrow `text`.
    sources: []const []const u8,
    data_ref: ?[]const u8,
    inline_data: ?[]const u8,
    data_type: ?[]const u8,
    /// Resolved data content: inline data or the referenced data block.
    data: ?[]const u8,

    pub fn init(id: []const u8, entity: []const u8) Frame {
        return .{
            .id = id,
            .entity = entity,
            .number = 0,
            .kind = .event,
            .namespace = null,
            .name = "",
            .reset = false,
            .sources = &.{},
            .data_ref = null,
            .inline_data = null,
            .data_type = null,
            .data = null,
        };
    }
};

pub const DataBlock = struct {
    name: []const u8,
    content: []const u8,
};

pub const Relation = struct {
    /// Indices into `Model.frames`.
    source: usize,
    target: usize,
};

pub const Model = struct {
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    frames: []const Frame,
    data_blocks: []const DataBlock,
    relations: []const Relation,

    pub const empty: Model = .{
        .title = null,
        .acc_title = null,
        .acc_descr = null,
        .frames = &.{},
        .data_blocks = &.{},
        .relations = &.{},
    };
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

const Scanner = struct {
    rest: []const u8,

    fn skipSpaces(self: *Scanner) void {
        while (self.rest.len > 0 and (self.rest[0] == ' ' or self.rest[0] == '\t')) {
            self.rest = self.rest[1..];
        }
    }

    fn nextWord(self: *Scanner) ?[]const u8 {
        self.skipSpaces();
        var i: usize = 0;
        while (i < self.rest.len and self.rest[i] != ' ' and self.rest[i] != '\t') : (i += 1) {}
        if (i == 0) return null;
        const word = self.rest[0..i];
        self.rest = self.rest[i..];
        return word;
    }
};

fn isSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn stripLineComment(raw_line: []const u8) []const u8 {
    const trimmed = mem.trim(u8, raw_line, " \t");
    if (trimmed.len == 0) return trimmed;
    if (mem.startsWith(u8, trimmed, "%%")) return trimmed[0..0];
    if (mem.startsWith(u8, trimmed, "//")) return trimmed[0..0];
    return trimmed;
}

fn firstWord(line: []const u8) []const u8 {
    var i: usize = 0;
    while (i < line.len and !isSpace(line[i])) : (i += 1) {}
    return line[0..i];
}

fn accessValue(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    var i = word.len;
    while (i < line.len and isSpace(line[i])) : (i += 1) {}
    if (i >= line.len or line[i] != ':') return null;
    return mem.trim(u8, line[i + 1 ..], " \t");
}

fn parseMetaLine(line: []const u8, model: *Model) bool {
    if (accessValue(line, "accTitle")) |value| {
        model.acc_title = if (value.len == 0) null else value;
        return true;
    }
    if (accessValue(line, "accDescr")) |value| {
        model.acc_descr = if (value.len == 0) null else value;
        return true;
    }
    if (mem.startsWith(u8, line, "title")) {
        if (line.len == "title".len or isSpace(line["title".len])) {
            const value = mem.trim(u8, line["title".len..], " \t");
            model.title = if (value.len == 0) null else value;
            return true;
        }
    }
    return false;
}

fn parseKind(word: []const u8) ?Kind {
    if (mem.eql(u8, word, "ui")) return .ui;
    if (mem.eql(u8, word, "pcr") or mem.eql(u8, word, "processor")) return .processor;
    if (mem.eql(u8, word, "cmd") or mem.eql(u8, word, "command")) return .command;
    if (mem.eql(u8, word, "rmo") or mem.eql(u8, word, "readmodel")) return .readmodel;
    if (mem.eql(u8, word, "evt") or mem.eql(u8, word, "event")) return .event;
    return null;
}

fn kindIndex(kind: Kind) usize {
    return switch (kind) {
        .ui => 0,
        .processor => 1,
        .command => 2,
        .readmodel => 3,
        .event => 4,
    };
}

fn kindGroup(kind: Kind) u8 {
    return switch (kind) {
        .ui, .processor => 0,
        .command, .readmodel => 1,
        .event => 2,
    };
}

fn validFrameId(id: []const u8) bool {
    if (id.len == 0 or id.len > 3) return false;
    for (id) |byte| {
        if (byte < '0' or byte > '9') return false;
    }
    return true;
}

fn validIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| {
        if (!ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return true;
}

fn isNameChar(byte: u8) bool {
    return ascii.isAlphanumeric(byte) or byte == '_' or byte == '.';
}

fn readQualifiedName(scan: *Scanner) ![]const u8 {
    scan.skipSpaces();
    var i: usize = 0;
    while (i < scan.rest.len and isNameChar(scan.rest[i])) : (i += 1) {}
    if (i == 0) return error.InvalidSyntax;
    const name = scan.rest[0..i];
    if (name[0] == '.' or name[name.len - 1] == '.') return error.InvalidSyntax;
    if (mem.find(u8, name, "..") != null) return error.InvalidSyntax;
    scan.rest = scan.rest[i..];
    return name;
}

const Qualified = struct {
    namespace: ?[]const u8,
    name: []const u8,
};

/// Mermaid treats only a two-part name as namespaced; anything else keeps the
/// whole identifier as the name and has no namespace.
fn splitEntity(entity: []const u8) Qualified {
    if (mem.findScalar(u8, entity, '.')) |dot| {
        if (mem.findScalarPos(u8, entity, dot + 1, '.') == null) {
            return .{ .namespace = entity[0..dot], .name = entity[dot + 1 ..] };
        }
    }
    return .{ .namespace = null, .name = entity };
}

fn normalizeInline(arena: Allocator, raw: []const u8) ![]const u8 {
    const trimmed = mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return "";
    // Collapse interior whitespace runs inside the one-line inline payload.
    var needs_rewrite = false;
    var i: usize = 0;
    while (i < trimmed.len) {
        if (!isSpace(trimmed[i])) {
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < trimmed.len and isSpace(trimmed[j])) : (j += 1) {}
        if (j - i >= 2) {
            needs_rewrite = true;
            break;
        }
        i = j;
    }
    if (!needs_rewrite) return trimmed;
    const out = try arena.alloc(u8, trimmed.len);
    var n: usize = 0;
    i = 0;
    while (i < trimmed.len) {
        if (!isSpace(trimmed[i])) {
            out[n] = trimmed[i];
            n += 1;
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < trimmed.len and isSpace(trimmed[j])) : (j += 1) {}
        out[n] = ' ';
        n += 1;
        i = j;
    }
    return out[0..n];
}

fn parseFrame(
    arena: Allocator,
    line: []const u8,
    reset: bool,
    frames: []const Frame,
) !Frame {
    var scan: Scanner = .{ .rest = line };
    _ = scan.nextWord();
    const id = scan.nextWord() orelse return error.InvalidSyntax;
    if (!validFrameId(id)) return error.InvalidSyntax;
    for (frames) |existing| {
        if (mem.eql(u8, existing.id, id)) return error.DuplicateFrameId;
    }
    const kind_word = scan.nextWord() orelse return error.InvalidSyntax;
    const kind = parseKind(kind_word) orelse return error.InvalidSyntax;
    const entity = try readQualifiedName(&scan);
    const qualified = splitEntity(entity);
    const number = std.fmt.parseInt(u64, id, 10) catch return error.InvalidSyntax;

    var sources: std.ArrayList([]const u8) = .empty;
    var data_ref: ?[]const u8 = null;
    var inline_data: ?[]const u8 = null;
    var data_type: ?[]const u8 = null;
    while (true) {
        scan.skipSpaces();
        if (scan.rest.len == 0) break;
        if (mem.startsWith(u8, scan.rest, "->>")) {
            scan.rest = scan.rest[3..];
            const source = scan.nextWord() orelse return error.InvalidSyntax;
            if (!validFrameId(source)) return error.InvalidSyntax;
            try sources.append(arena, source);
            continue;
        }
        if (mem.startsWith(u8, scan.rest, "[[")) {
            const close = mem.find(u8, scan.rest, "]]") orelse return error.InvalidSyntax;
            const ref = mem.trim(u8, scan.rest[2..close], " \t");
            if (!validIdentifier(ref)) return error.InvalidSyntax;
            data_ref = ref;
            scan.rest = scan.rest[close + 2 ..];
            continue;
        }
        if (scan.rest[0] == '`') {
            const close = mem.findScalarPos(u8, scan.rest, 1, '`') orelse
                return error.InvalidSyntax;
            const name = scan.rest[1..close];
            if (!validIdentifier(name)) return error.InvalidSyntax;
            data_type = name;
            scan.rest = scan.rest[close + 1 ..];
            continue;
        }
        if (scan.rest[0] == '{') {
            const close = mem.findScalarPos(u8, scan.rest, 1, '}') orelse
                return error.InvalidSyntax;
            inline_data = try normalizeInline(arena, scan.rest[1..close]);
            scan.rest = scan.rest[close + 1 ..];
            continue;
        }
        if (scan.rest[0] == '"' or scan.rest[0] == '\'') {
            const quote = scan.rest[0];
            const close = mem.findScalarPos(u8, scan.rest, 1, quote) orelse
                return error.InvalidSyntax;
            inline_data = mem.trim(u8, scan.rest[1..close], " \t");
            scan.rest = scan.rest[close + 1 ..];
            continue;
        }
        return error.InvalidSyntax;
    }

    var frame: Frame = .init(id, entity);
    frame.number = number;
    frame.kind = kind;
    frame.namespace = qualified.namespace;
    frame.name = qualified.name;
    frame.reset = reset;
    frame.sources = try sources.toOwnedSlice(arena);
    frame.data_ref = data_ref;
    frame.inline_data = inline_data;
    frame.data_type = data_type;
    return frame;
}

fn dedentBlock(arena: Allocator, raw_lines: []const []const u8) ![]const u8 {
    var first: usize = 0;
    var last: usize = raw_lines.len;
    while (first < last and mem.trim(u8, raw_lines[first], " \t\r").len == 0) first += 1;
    while (last > first and mem.trim(u8, raw_lines[last - 1], " \t\r").len == 0) last -= 1;
    if (first >= last) return "";
    var indent: usize = std.math.maxInt(usize);
    for (raw_lines[first..last]) |raw| {
        if (mem.trim(u8, raw, " \t\r").len == 0) continue;
        var n: usize = 0;
        while (n < raw.len and isSpace(raw[n])) : (n += 1) {}
        indent = @min(indent, n);
    }
    if (indent == std.math.maxInt(usize)) indent = 0;
    var total: usize = 0;
    for (raw_lines[first..last]) |raw| total += raw.len + 1;
    const out = try arena.alloc(u8, total);
    var n: usize = 0;
    for (raw_lines[first..last], 0..) |raw, offset| {
        if (offset > 0) {
            out[n] = '\n';
            n += 1;
        }
        const line = if (raw.len >= indent)
            mem.trimEnd(u8, raw[indent..], " \t\r")
        else
            "";
        @memcpy(out[n .. n + line.len], line);
        n += line.len;
    }
    return out[0..n];
}

fn parseDataBlock(
    arena: Allocator,
    line: []const u8,
    lines: *LineIterator,
) !DataBlock {
    var scan: Scanner = .{ .rest = line };
    _ = scan.nextWord();
    const name = scan.nextWord() orelse return error.InvalidSyntax;
    if (!validIdentifier(name)) return error.InvalidSyntax;
    scan.skipSpaces();
    if (scan.rest.len > 0 and scan.rest[0] == '`') {
        const close = mem.findScalarPos(u8, scan.rest, 1, '`') orelse return error.InvalidSyntax;
        scan.rest = scan.rest[close + 1 ..];
        scan.skipSpaces();
    }
    var rest = scan.rest;
    if (rest.len == 0) {
        var found = false;
        while (lines.next()) |raw| {
            const next = mem.trim(u8, stripLineComment(raw), " \t");
            if (next.len == 0) continue;
            if (next[0] != '{') return error.InvalidSyntax;
            rest = next;
            found = true;
            break;
        }
        if (!found) return error.InvalidSyntax;
    }
    if (rest[0] != '{') return error.InvalidSyntax;
    rest = rest[1..];
    if (mem.findScalar(u8, rest, '}')) |close| {
        return .{ .name = name, .content = mem.trim(u8, rest[0..close], " \t") };
    }
    var raw_lines: std.ArrayList([]const u8) = .empty;
    const first_trim = mem.trimEnd(u8, rest, " \t\r");
    if (first_trim.len > 0) try raw_lines.append(arena, first_trim);
    while (lines.next()) |raw| {
        var row = raw;
        if (row.len > 0 and row[row.len - 1] == '\r') row = row[0 .. row.len - 1];
        if (mem.findScalar(u8, row, '}')) |close| {
            const before = mem.trimEnd(u8, row[0..close], " \t");
            if (before.len > 0) try raw_lines.append(arena, before);
            return .{ .name = name, .content = try dedentBlock(arena, raw_lines.items) };
        }
        try raw_lines.append(arena, row);
    }
    return error.InvalidSyntax;
}

fn resolveFrames(frames: []Frame, blocks: []const DataBlock) void {
    for (frames) |*frame| {
        if (frame.inline_data) |data| {
            frame.data = data;
            continue;
        }
        if (frame.data_ref) |ref| {
            for (blocks) |block| {
                if (mem.eql(u8, block.name, ref)) {
                    frame.data = block.content;
                    break;
                }
            }
        }
    }
}

fn sourceIncludes(sources: []const []const u8, id: []const u8) bool {
    for (sources) |source| {
        if (mem.eql(u8, source, id)) return true;
    }
    return false;
}

fn sameLane(a: Frame, b: Frame) bool {
    if (kindGroup(a.kind) != kindGroup(b.kind)) return false;
    if (a.namespace == null and b.namespace == null) return true;
    if (a.namespace == null or b.namespace == null) return false;
    return mem.eql(u8, a.namespace.?, b.namespace.?);
}

fn buildRelations(arena: Allocator, frames: []const Frame) ![]const Relation {
    var relations: std.ArrayList(Relation) = .empty;
    for (frames, 0..) |frame, index| {
        if (frame.sources.len > 0) {
            for (frames[0 .. index + 1], 0..) |candidate, source_index| {
                if (sourceIncludes(frame.sources, candidate.id)) {
                    try relations.append(arena, .{ .source = source_index, .target = index });
                }
            }
            continue;
        }
        if (index == 0 or frame.reset) continue;
        var previous = index;
        while (previous > 0) {
            previous -= 1;
            if (!sameLane(frames[previous], frame)) {
                try relations.append(arena, .{ .source = previous, .target = index });
                break;
            }
        }
    }
    return relations.toOwnedSlice(arena);
}

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var model: Model = .empty;
    var lines: LineIterator = .{ .rest = text };
    var frames: std.ArrayList(Frame) = .empty;
    var blocks: std.ArrayList(DataBlock) = .empty;
    var header_seen = false;

    while (lines.next()) |raw_line| {
        const line = stripLineComment(raw_line);
        if (line.len == 0) continue;
        if (!header_seen) {
            if (!mem.eql(u8, line, "eventmodeling")) return error.InvalidSyntax;
            header_seen = true;
            continue;
        }
        if (parseMetaLine(line, &model)) continue;
        const word = firstWord(line);
        if (mem.eql(u8, word, "tf") or mem.eql(u8, word, "timeframe")) {
            const frame = try parseFrame(arena, line, false, frames.items);
            try frames.append(arena, frame);
        } else if (mem.eql(u8, word, "rf") or mem.eql(u8, word, "resetframe")) {
            const frame = try parseFrame(arena, line, true, frames.items);
            try frames.append(arena, frame);
        } else if (mem.eql(u8, word, "data")) {
            try blocks.append(arena, try parseDataBlock(arena, line, &lines));
        } else {
            return error.InvalidSyntax;
        }
    }
    if (!header_seen) return error.InvalidSyntax;
    const frame_slice: []Frame = try frames.toOwnedSlice(arena);
    model.frames = frame_slice;
    model.data_blocks = try blocks.toOwnedSlice(arena);
    resolveFrames(frame_slice, model.data_blocks);
    model.relations = try buildRelations(arena, model.frames);
    return model;
}

// ---------------------------------------------------------------------------
// Layout

const card_pad_x: f32 = 10;
const card_pad_y: f32 = 8;
const cell_pad_x: f32 = 6;
const cell_pad_y: f32 = 6;
const row_gap: f32 = 6;
const label_pad: f32 = 10;
const card_min_w: f32 = 96;
const card_min_h: f32 = 44;
const id_size: f32 = 11;
const id_step: f32 = 15;
const data_size: f32 = 13;
const data_gap: f32 = 4;
const arrow_len: f32 = 8;
const arrow_half: f32 = 4;
const title_gap: f32 = 12;
/// Arial tables under-measure the wider fallback fonts viewers pick for the
/// theme font stack; DejaVu Sans runs up to 16% wider. Scale measured widths
/// when sizing columns and cards so rendered descriptions keep their card
/// padding instead of touching or crossing the border.
const fallback_width_scale: f32 = 1.2;

const KindPaint = struct {
    fill: scene.Color,
    stroke: scene.Color,
};

fn kindPaint(th: theme_mod.Theme, kind: Kind) KindPaint {
    return switch (kind) {
        .ui => .{ .fill = th.background, .stroke = th.actor_border },
        .processor => .{ .fill = th.activation_bkg, .stroke = th.activation_border },
        .command => .{ .fill = th.primary_color, .stroke = th.primary_border },
        .readmodel => .{ .fill = th.tertiary, .stroke = th.primary_border },
        .event => .{ .fill = th.secondary_color, .stroke = th.secondary_border },
    };
}

fn mutedColor(th: theme_mod.Theme) scene.Color {
    return .{ .r = th.line_color.r, .g = th.line_color.g, .b = th.line_color.b, .a = 0.65 };
}

fn splitDataLines(arena: Allocator, data: []const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= data.len) : (i += 1) {
        if (i < data.len and data[i] != '\n') continue;
        const line = mem.trim(u8, data[start..i], " \t\r");
        if (line.len > 0) try lines.append(arena, line);
        start = i + 1;
    }
    return lines.toOwnedSlice(arena);
}

const Row = struct {
    kind_index: usize,
    y: f32 = 0,
    h: f32 = 0,
};

const SortContext = struct {
    frames: []const Frame,

    fn lessThan(ctx: SortContext, a: usize, b: usize) bool {
        return ctx.frames[a].number < ctx.frames[b].number;
    }
};

fn writeArrow(ops: []scene.PathOp, tip_x: f32, tip_y: f32, ux: f32, uy: f32) void {
    const base_x = tip_x - ux * arrow_len;
    const base_y = tip_y - uy * arrow_len;
    const perp_x = -uy * arrow_half;
    const perp_y = ux * arrow_half;
    ops[0] = .{ .move_to = .{ .x = tip_x, .y = tip_y } };
    ops[1] = .{ .line_to = .{ .x = base_x + perp_x, .y = base_y + perp_y } };
    ops[2] = .{ .line_to = .{ .x = base_x - perp_x, .y = base_y - perp_y } };
    ops[3] = .close;
}

/// Routes one relation from the boundary of `source` to the boundary of
/// `target`, leaving the line short of the arrowhead base.
fn routeEdge(
    line_ops: []scene.PathOp,
    arrow_ops: []scene.PathOp,
    source: scene.Rect,
    target: scene.Rect,
    same_row: bool,
) void {
    if (same_row) {
        const source_cx = source.x + source.w / 2;
        const target_cx = target.x + target.w / 2;
        const forward = target_cx >= source_cx;
        const start_x = if (forward) source.x + source.w else source.x;
        const start_y = source.y + source.h / 2;
        const tip_x = if (forward) target.x else target.x + target.w;
        const tip_y = target.y + target.h / 2;
        const dir_x: f32 = if (forward) 1 else -1;
        line_ops[0] = .{ .move_to = .{ .x = start_x, .y = start_y } };
        line_ops[1] = .{ .line_to = .{ .x = tip_x - dir_x * arrow_len, .y = tip_y } };
        writeArrow(arrow_ops, tip_x, tip_y, dir_x, 0);
        return;
    }
    const down = (target.y + target.h / 2) > (source.y + source.h / 2);
    const start_x = source.x + source.w / 2;
    const start_y = if (down) source.y + source.h else source.y;
    const tip_x = target.x + target.w / 2;
    const tip_y = if (down) target.y else target.y + target.h;
    const dx = tip_x - start_x;
    const dy = tip_y - start_y;
    const len = @sqrt(dx * dx + dy * dy);
    var ux: f32 = 0;
    var uy: f32 = if (down) 1 else -1;
    if (len > 0.001) {
        ux = dx / len;
        uy = dy / len;
    }
    line_ops[0] = .{ .move_to = .{ .x = start_x, .y = start_y } };
    line_ops[1] = .{ .line_to = .{ .x = tip_x - ux * arrow_len, .y = tip_y - uy * arrow_len } };
    writeArrow(arrow_ops, tip_x, tip_y, ux, uy);
}

const Grid = struct {
    data_lines: [][]const []const u8,
    col_of: []usize,
    col_x: []f32,
    col_w: []f32,
    rows: []Row,
    row_of_kind: [5]usize,
    label_col_w: f32,
    width: f32,
    height: f32,
};

fn layoutWidth(opts: Options, label: []const u8, size: f32, style: TextStyle) f32 {
    return opts.measurer.width(label, size, style) * fallback_width_scale;
}

fn measureGrid(arena: Allocator, model: Model, opts: Options) !Grid {
    const th = opts.theme;
    const frames = model.frames;
    const count = frames.len;
    const name_step = th.font_size * th.label_line_height;
    const data_step = data_size * th.label_line_height;

    const data_lines = try arena.alloc([]const []const u8, count);
    const natural_w = try arena.alloc(f32, count);
    const natural_h = try arena.alloc(f32, count);
    var row_has = [_]bool{ false, false, false, false, false };
    var row_max_h = [_]f32{ 0, 0, 0, 0, 0 };
    for (frames, 0..) |frame, index| {
        const lines: []const []const u8 = if (frame.data) |data|
            try splitDataLines(arena, data)
        else
            &.{};
        data_lines[index] = lines;
        var text_w = layoutWidth(opts, frame.entity, th.font_size, .{ .bold = true });
        text_w = @max(text_w, layoutWidth(opts, frame.id, id_size, .{}));
        for (lines) |line| text_w = @max(text_w, layoutWidth(opts, line, data_size, .{}));
        natural_w[index] = @max(card_min_w, text_w + 2 * card_pad_x);
        const data_h: f32 = if (lines.len > 0)
            data_gap + @as(f32, @floatFromInt(lines.len)) * data_step
        else
            0;
        natural_h[index] = @max(card_min_h, 2 * card_pad_y + id_step + name_step + data_h);
        const row = kindIndex(frame.kind);
        row_has[row] = true;
        row_max_h[row] = @max(row_max_h[row], natural_h[index]);
    }

    const order = try arena.alloc(usize, count);
    for (order, 0..) |*slot, index| slot.* = index;
    std.sort.insertion(usize, order, SortContext{ .frames = frames }, SortContext.lessThan);
    const col_of = try arena.alloc(usize, count);
    for (order, 0..) |frame_index, col| col_of[frame_index] = col;
    const col_w = try arena.alloc(f32, count);
    for (frames, 0..) |_, index| col_w[col_of[index]] = natural_w[index] + 2 * cell_pad_x;

    var label_w: f32 = 0;
    for (kind_order, 0..) |_, k| {
        if (!row_has[k]) continue;
        const width = layoutWidth(opts, kind_names[k], th.font_size, .{ .bold = true });
        label_w = @max(label_w, width);
    }
    const label_col_w = label_w + 2 * label_pad;
    const col_x = try arena.alloc(f32, count);
    var cursor_x = label_col_w;
    for (col_w, 0..) |value, col| {
        col_x[col] = cursor_x;
        cursor_x += value;
    }

    var row_of_kind = [_]usize{ 0, 0, 0, 0, 0 };
    var rows_list: std.ArrayList(Row) = .empty;
    for (kind_order, 0..) |_, k| {
        if (!row_has[k]) continue;
        row_of_kind[k] = rows_list.items.len;
        try rows_list.append(arena, .{ .kind_index = k, .h = row_max_h[k] + 2 * cell_pad_y });
    }
    const rows = try rows_list.toOwnedSlice(arena);
    var cursor_y: f32 = 0;
    for (rows) |*row| {
        row.y = cursor_y;
        cursor_y += row.h + row_gap;
    }
    return .{
        .data_lines = data_lines,
        .col_of = col_of,
        .col_x = col_x,
        .col_w = col_w,
        .rows = rows,
        .row_of_kind = row_of_kind,
        .label_col_w = label_col_w,
        .width = cursor_x,
        .height = if (rows.len > 0) cursor_y - row_gap else 0,
    };
}

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    if (model.relations.len > opts.limits.max_edges) return error.TooManyEdges;
    const th = opts.theme;
    const pad = th.diagram_padding;
    const frames = model.frames;
    const count = frames.len;
    const title_size = th.font_size + 2;
    const title_step = title_size * th.label_line_height;
    const name_step = th.font_size * th.label_line_height;
    const data_step = data_size * th.label_line_height;

    const grid = try measureGrid(arena, model, opts);
    const title_width: f32 = if (model.title) |title|
        layoutWidth(opts, title, title_size, .{ .bold = true })
    else
        0;
    const content_w = @max(grid.width, title_width);
    const offset_x = (content_w - grid.width) / 2;
    const title_h: f32 = if (model.title != null) title_step + title_gap else 0;
    const total_w = @max(content_w + 2 * pad, 2 * pad);
    const total_h = pad + title_h + grid.height + pad;
    const origin_x = pad + offset_x;
    const origin_y = pad + title_h;

    const placed = try arena.alloc(scene.Rect, count);
    for (frames, 0..) |frame, index| {
        const row_index = grid.row_of_kind[kindIndex(frame.kind)];
        const col = grid.col_of[index];
        placed[index] = .{
            .x = origin_x + grid.col_x[col] + cell_pad_x,
            .y = origin_y + grid.rows[row_index].y + cell_pad_y,
            .w = grid.col_w[col] - 2 * cell_pad_x,
            .h = grid.rows[row_index].h - 2 * cell_pad_y,
        };
    }

    var edge_count: usize = 0;
    for (model.relations) |relation| {
        if (relation.source >= count or relation.target >= count) return error.InvalidModel;
        if (relation.source != relation.target) edge_count += 1;
    }
    var data_text_count: usize = 0;
    for (grid.data_lines) |lines| data_text_count += lines.len;
    var item_count: usize = if (model.title != null) 1 else 0;
    item_count += grid.rows.len * 2;
    item_count += count;
    item_count += edge_count * 2;
    item_count += count * 2 + data_text_count;

    const items = try arena.alloc(scene.Item, item_count);
    const line_ops: []scene.PathOp = if (edge_count > 0)
        try arena.alloc(scene.PathOp, edge_count * 2)
    else
        &.{};
    const arrow_ops: []scene.PathOp = if (edge_count > 0)
        try arena.alloc(scene.PathOp, edge_count * 4)
    else
        &.{};
    var at: usize = 0;

    if (model.title) |title| {
        items[at] = .{ .text = .{
            .pos = .{ .x = total_w / 2, .y = pad + title_step / 2 },
            .text = title,
            .size = title_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        at += 1;
    }
    for (grid.rows) |row| {
        items[at] = .{ .rect = .{
            .rect = .{ .x = origin_x, .y = origin_y + row.y, .w = grid.width, .h = row.h },
            .radius = th.radius,
            .paint = .{ .fill = th.alt_background },
        } };
        at += 1;
        items[at] = .{ .text = .{
            .pos = .{
                .x = origin_x + grid.label_col_w - label_pad,
                .y = origin_y + row.y + row.h / 2,
            },
            .text = kind_names[row.kind_index],
            .size = th.font_size,
            .anchor = .end,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        at += 1;
    }
    for (frames, 0..) |frame, index| {
        const palette = kindPaint(th, frame.kind);
        items[at] = .{ .rect = .{
            .rect = placed[index],
            .radius = th.radius,
            .paint = .{
                .fill = palette.fill,
                .stroke = palette.stroke,
                .stroke_width = th.stroke_width,
            },
        } };
        at += 1;
    }
    var edge_index: usize = 0;
    for (model.relations) |relation| {
        if (relation.source == relation.target) continue;
        const source = frames[relation.source];
        const target = frames[relation.target];
        const same_row = kindIndex(source.kind) == kindIndex(target.kind);
        const edge_line_ops = line_ops[edge_index * 2 ..][0..2];
        const edge_arrow_ops = arrow_ops[edge_index * 4 ..][0..4];
        routeEdge(
            edge_line_ops,
            edge_arrow_ops,
            placed[relation.source],
            placed[relation.target],
            same_row,
        );
        items[at] = .{ .path = .{
            .ops = edge_line_ops,
            .paint = .{ .stroke = th.line_color, .stroke_width = 1.2 },
        } };
        at += 1;
        items[at] = .{ .path = .{
            .ops = edge_arrow_ops,
            .paint = .{ .fill = th.line_color },
        } };
        at += 1;
        edge_index += 1;
    }
    for (frames, 0..) |frame, index| {
        const rect = placed[index];
        items[at] = .{ .text = .{
            .pos = .{ .x = rect.x + card_pad_x, .y = rect.y + card_pad_y + id_step / 2 },
            .text = frame.id,
            .size = id_size,
            .anchor = .start,
            .baseline = .middle,
            .color = mutedColor(th),
        } };
        at += 1;
        items[at] = .{ .text = .{
            .pos = .{
                .x = rect.x + rect.w / 2,
                .y = rect.y + card_pad_y + id_step + name_step / 2,
            },
            .text = frame.entity,
            .size = th.font_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        at += 1;
        const data_top = rect.y + card_pad_y + id_step + name_step + data_gap;
        for (grid.data_lines[index], 0..) |line, line_index| {
            const line_y = data_top + data_step * (@as(f32, @floatFromInt(line_index)) + 0.5);
            items[at] = .{ .text = .{
                .pos = .{ .x = rect.x + card_pad_x, .y = line_y },
                .text = line,
                .size = data_size,
                .anchor = .start,
                .baseline = .middle,
                .color = th.text_color,
            } };
            at += 1;
        }
    }
    assert(at == item_count);

    return .{
        .view_box = .{ .x = 0, .y = 0, .w = total_w, .h = total_h },
        .items = items,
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

fn testStripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---")) return source;
    var pos = mem.findScalar(u8, source, '\n') orelse return source;
    pos += 1;
    while (pos < source.len) {
        const line_end = mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = mem.trim(u8, source[pos..line_end], " \t\r");
        if (mem.eql(u8, line, "---")) {
            return if (line_end < source.len) source[line_end + 1 ..] else source[source.len..];
        }
        if (line_end >= source.len) break;
        pos = line_end + 1;
    }
    return source;
}

fn loadEventmodelingDocs(arena: Allocator) ![]const []const u8 {
    const docs_json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/eventmodeling-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const items = parsed.array.items;
    const docs = try arena.alloc([]const u8, items.len);
    for (items, 0..) |item, index| docs[index] = item.string;
    return docs;
}

fn expectPointInside(point: scene.Point, box: scene.Rect) !void {
    try testing.expect(point.isFinite());
    try testing.expect(point.x >= box.x);
    try testing.expect(point.x <= box.x + box.w);
    try testing.expect(point.y >= box.y);
    try testing.expect(point.y <= box.y + box.h);
}

fn expectRectInside(rect: scene.Rect, box: scene.Rect) !void {
    try testing.expect(rect.isFinite());
    try testing.expect(rect.x >= box.x);
    try testing.expect(rect.y >= box.y);
    try testing.expect(rect.x + rect.w <= box.x + box.w + 0.001);
    try testing.expect(rect.y + rect.h <= box.y + box.h + 0.001);
}

fn expectSceneFiniteInside(sc: *const scene.Scene) !void {
    const box = sc.view_box;
    try testing.expect(box.isFinite());
    try testing.expect(box.w > 0);
    try testing.expect(box.h > 0);
    for (sc.items) |item| switch (item) {
        .rect => |r| try expectRectInside(r.rect, box),
        .ellipse => |e| try expectRectInside(e.rect, box),
        .text => |t| try expectPointInside(t.pos, box),
        .path => |p| for (p.ops) |op| switch (op) {
            .move_to => |point| try expectPointInside(point, box),
            .line_to => |point| try expectPointInside(point, box),
            .quad_to => |q| {
                try expectPointInside(q.ctrl, box);
                try expectPointInside(q.to, box);
            },
            .cubic_to => |c| {
                try expectPointInside(c.c1, box);
                try expectPointInside(c.c2, box);
                try expectPointInside(c.to, box);
            },
            .arc_to => |a| try expectPointInside(a.to, box),
            .close => {},
        },
    };
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (mem.find(u8, haystack, needle) == null) {
        print("missing '{s}' in:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

const test_fallback_scale: f32 = 1.18;

/// Re-measures text at DejaVu Sans's wider advance ratio with headroom above
/// the widest measured run, to check the layout's fallback allowance.
fn wideMeasure(_: ?*anyopaque, label: []const u8, size: f32, style: TextStyle) f32 {
    const base: Options = .{};
    return base.measurer.width(label, size, style) * test_fallback_scale;
}

fn wideTextBox(t: scene.Text, wide: Options) scene.Rect {
    const w = wide.measurer.width(t.text, t.size, .{ .bold = t.weight == .bold });
    const x = switch (t.anchor) {
        .start => t.pos.x,
        .middle => t.pos.x - w / 2,
        .end => t.pos.x - w,
    };
    return .{ .x = x, .y = t.pos.y - t.size / 2, .w = w, .h = t.size };
}

fn pointInsideRect(point: scene.Point, rect: scene.Rect) bool {
    return point.x >= rect.x and point.x <= rect.x + rect.w and
        point.y >= rect.y and point.y <= rect.y + rect.h;
}

test "eventmodeling fallback font text fits cards and stays inside the view box" {
    var parse_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer parse_state.deinit();
    const docs = try loadEventmodelingDocs(parse_state.allocator());
    const wide: Options = .{ .measurer = .{ .measureFn = wideMeasure } };
    for (docs) |raw| {
        var state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state.deinit();
        const arena = state.allocator();
        const source = testStripFrontmatter(raw);
        const model = try parse(arena, source);
        const sc = try renderScene(arena, source, .{});
        const box = sc.view_box;
        var row_width: f32 = 0;
        for (sc.items) |item| {
            switch (item) {
                .rect => |r| row_width = @max(row_width, r.rect.w),
                else => {},
            }
        }
        try testing.expect(model.frames.len <= 16);
        var cards: [16]scene.Rect = undefined;
        var card_count: usize = 0;
        for (sc.items) |item| {
            switch (item) {
                .rect => |r| if (r.rect.w < row_width) {
                    cards[card_count] = r.rect;
                    card_count += 1;
                },
                else => {},
            }
        }
        try testing.expectEqual(model.frames.len, card_count);
        var card_texts: usize = 0;
        for (sc.items) |item| {
            switch (item) {
                .text => |t| {
                    const text_box = wideTextBox(t, wide);
                    try testing.expect(text_box.x >= box.x + 4);
                    try testing.expect(text_box.y >= box.y + 4);
                    try testing.expect(text_box.x + text_box.w <= box.x + box.w - 4);
                    try testing.expect(text_box.y + text_box.h <= box.y + box.h - 4);
                    for (cards[0..card_count]) |card| {
                        if (!pointInsideRect(t.pos, card)) continue;
                        try testing.expect(text_box.x >= card.x + 8);
                        try testing.expect(text_box.y >= card.y + 8);
                        try testing.expect(text_box.x + text_box.w <= card.x + card.w - 8);
                        try testing.expect(text_box.y + text_box.h <= card.y + card.h - 8);
                        card_texts += 1;
                    }
                },
                else => {},
            }
        }
        try testing.expect(card_texts >= model.frames.len);
    }
}

fn renderChecked(arena: Allocator, source: []const u8) ![]const u8 {
    const sc = try renderScene(arena, source, .{});
    try expectSceneFiniteInside(&sc);
    const buffer = try arena.alloc(u8, 1 << 20);
    var writer: Io.Writer = .fixed(buffer);
    try svg.write(&sc, &writer);
    const bytes = writer.buffered();
    try testing.expectStringStartsWith(bytes, "<svg xmlns=\"http://www.w3.org/2000/svg\" ");
    try testing.expectStringEndsWith(bytes, "</g></svg>");
    try testing.expect(mem.find(u8, bytes, "NaN") == null);
    try testing.expect(mem.find(u8, bytes, "inf") == null);
    try testing.expect(mem.find(u8, bytes, "-0\"") == null);
    return bytes;
}

fn expectRelations(relations: []const Relation, expected: []const [2]usize) !void {
    try testing.expectEqual(expected.len, relations.len);
    for (relations, expected) |relation, pair| {
        try testing.expectEqual(pair[0], relation.source);
        try testing.expectEqual(pair[1], relation.target);
    }
}

test "eventmodeling parses all 12 corpus docs examples" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadEventmodelingDocs(arena);
    try testing.expectEqual(@as(usize, 12), docs.len);

    var models: std.ArrayList(Model) = .empty;
    for (docs) |raw| {
        const source = testStripFrontmatter(raw);
        const model = try parse(arena, source);
        try models.append(arena, model);
    }

    // 0: simple frames and implicit lane relations.
    const m0 = models.items[0];
    try testing.expectEqual(@as(usize, 3), m0.frames.len);
    try testing.expectEqual(Kind.ui, m0.frames[0].kind);
    try testing.expectEqualStrings("01", m0.frames[0].id);
    try testing.expectEqual(@as(u64, 1), m0.frames[0].number);
    try testing.expectEqualStrings("CartUI", m0.frames[0].entity);
    try testing.expectEqual(Kind.command, m0.frames[1].kind);
    try testing.expectEqual(Kind.event, m0.frames[2].kind);
    try expectRelations(m0.relations, &.{ .{ 0, 1 }, .{ 1, 2 } });

    // 1: inline data.
    const m1 = models.items[1];
    try testing.expectEqualStrings("description: string", m1.frames[1].data.?);
    try testing.expectEqualStrings("description: string", m1.frames[2].data.?);

    // 2: timeframe aliases and long kind spellings.
    const m2 = models.items[2];
    try testing.expectEqual(@as(usize, 3), m2.frames.len);
    try testing.expectEqual(Kind.ui, m2.frames[0].kind);
    try testing.expectEqual(Kind.command, m2.frames[1].kind);
    try testing.expectEqual(Kind.event, m2.frames[2].kind);
    try testing.expectEqualStrings("description: string", m2.frames[1].data.?);

    // 3: data blocks referenced by frames, defined after the frames.
    const m3 = models.items[3];
    try testing.expectEqual(@as(usize, 5), m3.frames.len);
    try testing.expectEqual(@as(usize, 3), m3.data_blocks.len);
    try expectContains(m3.data_blocks[0].content, "description: 'john'");
    try expectContains(m3.data_blocks[0].content, "price: 20.4");
    try expectContains(m3.frames[1].data.?, "description: 'john'");
    try expectContains(m3.frames[2].data.?, "description: string");
    try expectContains(m3.frames[3].data.?, "description: 'jack'");
    try expectContains(m3.frames[4].data.?, "description: string");

    // 4: timeframe with data references.
    const m4 = models.items[4];
    try testing.expectEqual(@as(usize, 5), m4.frames.len);
    try testing.expectEqual(@as(usize, 3), m4.data_blocks.len);
    try expectContains(m4.frames[1].data.?, "price: 20.4");
    try expectContains(m4.frames[3].data.?, "price: 12.5");

    // 5: reset frame stops implicit inference, next frame infers from it.
    const m5 = models.items[5];
    try testing.expectEqual(@as(usize, 7), m5.frames.len);
    try testing.expect(m5.frames[3].reset);
    try testing.expectEqualStrings("External.InventoryChanged", m5.frames[3].entity);
    try testing.expect(!m5.frames[4].reset);
    try expectRelations(m5.relations, &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 3, 4 }, .{ 4, 5 }, .{ 5, 6 } });

    // 6: resetframe alias.
    const m6 = models.items[6];
    try testing.expectEqual(@as(usize, 7), m6.frames.len);
    try testing.expect(m6.frames[3].reset);
    try expectRelations(m6.relations, &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 3, 4 }, .{ 4, 5 }, .{ 5, 6 } });

    // 7: explicit source on a reset frame.
    const m7 = models.items[7];
    try testing.expectEqual(@as(usize, 3), m7.frames.len);
    try testing.expectEqual(@as(usize, 1), m7.frames[2].sources.len);
    try testing.expectEqualStrings("01", m7.frames[2].sources[0]);
    try testing.expect(m7.frames[2].reset);
    try expectRelations(m7.relations, &.{ .{ 0, 1 }, .{ 0, 2 } });

    // 8: reset frames referenced later by a multi-source frame.
    const m8 = models.items[8];
    try testing.expectEqual(@as(usize, 5), m8.frames.len);
    try testing.expectEqual(@as(usize, 4), m8.frames[4].sources.len);
    try expectRelations(m8.relations, &.{ .{ 0, 4 }, .{ 1, 4 }, .{ 2, 4 }, .{ 3, 4 } });

    // 9: out-of-order frame ids in document order.
    const m9 = models.items[9];
    try testing.expectEqual(@as(usize, 3), m9.frames.len);
    try testing.expectEqualStrings("03", m9.frames[0].id);
    try testing.expectEqualStrings("02", m9.frames[1].id);
    try testing.expectEqualStrings("04", m9.frames[2].id);
    try expectRelations(m9.relations, &.{ .{ 0, 1 }, .{ 1, 2 } });

    // 10: namespaces and out-of-order ids.
    const m10 = models.items[10];
    try testing.expectEqualStrings("External", m10.frames[0].namespace.?);
    try testing.expectEqualStrings("InventoryChanged", m10.frames[0].name);
    try testing.expectEqualStrings("Cart", m10.frames[3].namespace.?);
    try expectRelations(m10.relations, &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 } });

    // 11: reset frames only.
    const m11 = models.items[11];
    try testing.expectEqual(@as(usize, 2), m11.frames.len);
    try testing.expect(m11.frames[0].reset);
    try testing.expect(m11.frames[1].reset);
    try testing.expectEqual(@as(usize, 0), m11.relations.len);
}

test "eventmodeling parses parser spec cases" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const all_kinds = "eventmodeling\n" ++
        "tf 01 ui UI\n" ++
        "tf 02 ui UI2\n" ++
        "tf 03 cmd Command\n" ++
        "tf 04 command Command2\n" ++
        "tf 05 evt Event\n" ++
        "tf 06 event Event2\n" ++
        "tf 07 pcr Processor\n" ++
        "tf 08 processor Processor2\n" ++
        "tf 09 rmo ReadModel\n" ++
        "tf 10 readmodel ReadModel2\n";
    const mk = try parse(arena, all_kinds);
    const expected_kinds = [_]Kind{
        .ui,    .ui,        .command,   .command,   .event,
        .event, .processor, .processor, .readmodel, .readmodel,
    };
    try testing.expectEqual(expected_kinds.len, mk.frames.len);
    for (mk.frames, expected_kinds) |frame, expected| {
        try testing.expectEqual(expected, frame.kind);
    }

    const inline_source = "eventmodeling\n" ++
        "tf 01 cmd AddItem { productId: 7 }\n" ++
        "tf 02 evt ItemAdded { productId: 7 }\n";
    const mi = try parse(arena, inline_source);
    try testing.expectEqualStrings("productId: 7", mi.frames[0].data.?);
    try testing.expectEqualStrings("productId: 7", mi.frames[1].data.?);

    const block = "eventmodeling\n" ++
        "tf 01 cmd AddItem\n" ++
        "tf 02 evt ItemAdded [[ItemAddedData]]\n\n" ++
        "data ItemAddedData\n{\n  productId: 7\n}\n";
    const mb = try parse(arena, block);
    try testing.expectEqualStrings("productId: 7", mb.frames[1].data.?);

    const qualified = "eventmodeling\n" ++
        "tf 01 ui CartUI\n" ++
        "tf 02 cmd Inventory.AddItem\n" ++
        "tf 03 evt Inventory.ItemAdded\n";
    const mq = try parse(arena, qualified);
    try testing.expectEqualStrings("Inventory.AddItem", mq.frames[1].entity);
    try testing.expectEqualStrings("Inventory", mq.frames[1].namespace.?);
    try testing.expectEqualStrings("AddItem", mq.frames[1].name);
    try testing.expect(mq.frames[0].namespace == null);
    try testing.expectEqualStrings("CartUI", mq.frames[0].name);

    const reset_sources = "eventmodeling\n" ++
        "  tf 01 ui UI\n" ++
        "  tf 02 cmd Command\n" ++
        "  tf 03 evt Event\n" ++
        "  rf 04 rmo ReadModel ->> 03\n" ++
        "  rf 05 ui OtherUI\n";
    const mr = try parse(arena, reset_sources);
    try expectRelations(mr.relations, &.{ .{ 0, 1 }, .{ 1, 2 }, .{ 2, 3 } });

    try testing.expectError(
        error.DuplicateFrameId,
        parse(arena, "eventmodeling\ntf 01 ui UI\ntf 02 cmd Command\nrf 01 evt Event\n"),
    );
    try testing.expectError(
        error.DuplicateFrameId,
        parse(arena, "eventmodeling\ntf 01 ui UI\n%% comment\nrf 01 evt Event\n"),
    );

    const invalid_sources = [_][]const u8{
        "",
        "flowchart LR\n",
        "eventmodeling\nnot a statement\n",
        "eventmodeling\ntf 01 bogus X\n",
        "eventmodeling\ntf xx ui X\n",
        "eventmodeling\ntf 01 ui\n",
        "eventmodeling\ntf 01 ui Bad..Name\n",
        "eventmodeling\ndata X { a: 1\n",
    };
    for (invalid_sources) |source| {
        try testing.expectError(error.InvalidSyntax, parse(arena, source));
    }
}

test "all eventmodeling docs examples render deterministic finite SVG" {
    var parse_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer parse_state.deinit();
    const docs = try loadEventmodelingDocs(parse_state.allocator());
    try testing.expectEqual(@as(usize, 12), docs.len);

    for (docs, 0..) |raw, index| {
        const source = testStripFrontmatter(raw);
        var state_a: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state_a.deinit();
        var state_b: std.heap.ArenaAllocator = .init(testing.allocator);
        defer state_b.deinit();
        const bytes_a = try renderChecked(state_a.allocator(), source);
        const bytes_b = try renderChecked(state_b.allocator(), source);
        try testing.expectEqualStrings(bytes_a, bytes_b);
        switch (index) {
            0 => {
                try expectContains(bytes_a, ">CartUI</text>");
                try expectContains(bytes_a, ">AddItem</text>");
                try expectContains(bytes_a, ">ItemAdded</text>");
                try expectContains(bytes_a, ">01</text>");
                try expectContains(bytes_a, ">UI</text>");
                try expectContains(bytes_a, ">Command</text>");
                try expectContains(bytes_a, ">Event</text>");
            },
            1 => {
                try expectContains(bytes_a, ">CartUI</text>");
                try expectContains(bytes_a, "description: string");
            },
            2 => {
                try expectContains(bytes_a, ">AddItem</text>");
                try expectContains(bytes_a, ">ItemAdded</text>");
                try expectContains(bytes_a, "description: string");
            },
            3 => {
                try expectContains(bytes_a, "description: &apos;john&apos;");
                try expectContains(bytes_a, "price: 20.4");
                try expectContains(bytes_a, "description: &apos;jack&apos;");
                try expectContains(bytes_a, "price: 12.5");
                try expectContains(bytes_a, "description: string");
            },
            4 => {
                try expectContains(bytes_a, "description: &apos;john&apos;");
                try expectContains(bytes_a, "price: 12.5");
                try expectContains(bytes_a, ">CartUI</text>");
            },
            5 => {
                try expectContains(bytes_a, ">External.InventoryChanged</text>");
                try expectContains(bytes_a, ">Cart.InventoryChanged</text>");
                try expectContains(bytes_a, ">InventoryProcessor</text>");
                try expectContains(bytes_a, ">Processor</text>");
            },
            6 => {
                try expectContains(bytes_a, ">External.InventoryChanged</text>");
                try expectContains(bytes_a, ">InventoryProcessor</text>");
                try expectContains(bytes_a, ">ChangeInventory</text>");
            },
            7 => {
                try expectContains(bytes_a, ">CartItems</text>");
                try expectContains(bytes_a, ">OtherUI</text>");
                try expectContains(bytes_a, ">ItemAdded</text>");
                try expectContains(bytes_a, ">Read Model</text>");
            },
            8 => {
                try expectContains(bytes_a, ">CartCreated</text>");
                try expectContains(bytes_a, ">CartCleared</text>");
                try expectContains(bytes_a, ">CartUI</text>");
            },
            9 => {
                try expectContains(bytes_a, ">CartItems</text>");
                try expectContains(bytes_a, ">CartUI</text>");
                try expectContains(bytes_a, ">Read Model</text>");
            },
            10 => {
                try expectContains(bytes_a, ">External.InventoryChanged</text>");
                try expectContains(bytes_a, ">InventoryProcessor</text>");
                try expectContains(bytes_a, ">ChangeInventory</text>");
                try expectContains(bytes_a, ">Cart.InventoryChanged</text>");
            },
            11 => {
                try expectContains(bytes_a, ">Inventory.InventoryChanged</text>");
                try expectContains(bytes_a, ">External.InventoryChanged</text>");
            },
            else => unreachable,
        }
        if (index == 7 or index == 8 or index == 9) {
            try expectContains(bytes_a, ">Read Model</text>");
        }
    }
}

test "eventmodeling layout edge cases stay finite and inside the view box" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const empty = try renderScene(arena, "eventmodeling\n", .{});
    try expectSceneFiniteInside(&empty);
    try testing.expectEqual(@as(usize, 0), empty.items.len);

    const sources = [_][]const u8{
        "eventmodeling\ntf 01 ui UI\n",
        "eventmodeling\ntitle A Title\ntf 01 ui UI\ntf 02 ui UI2\n",
        "eventmodeling\naccTitle: acc\ntf 01 cmd A\ntf 02 cmd B\n",
        "eventmodeling\ntf 01 evt Event [[Missing]]\n",
        "eventmodeling\nrf 01 evt A\nrf 02 evt B\n",
        "eventmodeling\ntf 01 rmo Read\n",
    };
    for (sources) |source| {
        const sc = try renderScene(arena, source, .{});
        try expectSceneFiniteInside(&sc);
        try testing.expect(sc.view_box.w > 0);
        try testing.expect(sc.view_box.h > 0);
    }

    const same_row = try parse(arena, "eventmodeling\ntf 01 ui A\ntf 02 ui B ->> 01\n");
    try testing.expectEqual(@as(usize, 2), same_row.frames.len);
    const sc = try layout(arena, same_row, .{});
    try expectSceneFiniteInside(&sc);
    var path_count: usize = 0;
    for (sc.items) |item| {
        if (item == .path) path_count += 1;
    }
    try testing.expect(path_count >= 2);
}

test "eventmodeling renders a generated 100-frame diagram deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "eventmodeling\n title Generated Event Model\n");
    const kinds = [_][]const u8{ "ui", "cmd", "evt", "pcr", "rmo" };
    for (0..100) |index| {
        const kind = kinds[index % kinds.len];
        const line = if (index % 10 == 0)
            try arena.print(
                "tf {d:0>2} {s} Entity{d} {{ value: {d} }}\n",
                .{ index, kind, index, index },
            )
        else
            try arena.print("tf {d:0>2} {s} Entity{d}\n", .{ index, kind, index });
        try source.appendSlice(arena, line);
    }

    const model = try parse(arena, source.items);
    try testing.expectEqual(@as(usize, 100), model.frames.len);
    try testing.expect(model.relations.len > 0);

    const bytes_a = try renderChecked(arena, source.items);
    const bytes_b = try renderChecked(arena, source.items);
    try testing.expectEqualStrings(bytes_a, bytes_b);
    try expectContains(bytes_a, "Generated Event Model");
    try expectContains(bytes_a, ">Entity0</text>");
    try expectContains(bytes_a, ">Entity99</text>");
    try expectContains(bytes_a, "value: 90");
}
