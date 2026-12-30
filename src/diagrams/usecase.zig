//! Use case diagram: parser, model, and layout.
//!
//! Syntax follows the `usecase-beta` Langium grammar shipped with
//! `mermaid@12.1.0` as captured by `corpus/mermaid-12.1.0/specs/usecase*`:
//! a `usecase-beta` header, optional `direction`, `title`,
//! `accTitle`/`accDescr`, actor and use-case declarations (with labels,
//! metadata, stereotypes, and `:::` classes), `systemBoundary ... end`
//! clusters, `note for`, JSON table nodes, `classDef`/`class`/`style`
//! statements, metadata assignment statements, and the relation vocabulary
//! (`-->`, `<--`, `--`, `--o`, `o--`, `--x`, `x--`, `--|>`, `..> : include`).
//! Frontmatter and `%%` comment lines are normally stripped by
//! `preprocess.zig`; `parse` also skips `%%` full-line comments so direct
//! corpus tests work after stripping frontmatter.
//!
//! The model is arena-owned: ids and labels borrow `text` or live in `arena`,
//! arrays and flattened JSON rows live in `arena`. Layout allocates scene
//! items, labels, path ops, and style slices in `arena`; keep `text` and
//! `arena` alive while the model or scene is used.
//!
//! Layout uses `src/layout/graph.zig` for node placement and edge routes.
//! Actors are stick figures with their label below, use cases are ellipses or
//! rounded boxes, JSON nodes are two-column tables, notes are folded-corner
//! boxes, and system boundaries are cluster rectangles drawn from their
//! members' bounds. Edges carry explicit arrowhead markers, dashed styles for
//! `include`/`extend`/note links, and label plates.
//!
//! Markdown labels render as plain text (emphasis markers and backticks are
//! removed and entity codes are decoded); literal labels keep their markup.
//! Class/style declarations apply `fill`, `stroke`, `stroke-width`, `color`,
//! `font-weight`, and `stroke-dasharray`; other CSS and icon registries are
//! not modelled (icon actors draw a generic icon figure), and animation
//! metadata is parsed but not animated. Frontmatter config and theme are
//! ignored.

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

pub const Direction = enum { TB, BT, LR, RL };

pub const LabelType = enum { text, markdown };

pub const ActorType = enum { normal, hollow, awesome, icon };

pub const UseCaseShape = enum { ellipse, rect };

pub const BoundaryType = enum { rect, package };

pub const EntityKind = enum { actor, usecase, json, note };

pub const RelationshipType = enum { association, include, extend, generalization, note };

pub const ArrowMarker = enum { none, point, circle, cross, extension };

pub const Property = struct {
    key: []const u8,
    value: []const u8,
};

pub const JsonRow = struct {
    key: []const u8,
    value: []const u8,
};

pub const Entity = struct {
    id: []const u8,
    label: []const u8,
    label_type: LabelType,
    kind: EntityKind,
    shape: UseCaseShape,
    actor_type: ActorType,
    icon: ?[]const u8,
    business: bool,
    stereotype: ?[]const u8,
    parent_id: ?[]const u8,
    note_target: ?[]const u8,
    json_rows: []const JsonRow,
    classes: []const []const u8,
    styles: []const []const u8,
    explicit: bool,

    pub fn init(id: []const u8, label: []const u8) Entity {
        return .{
            .id = id,
            .label = label,
            .label_type = .text,
            .kind = .usecase,
            .shape = .ellipse,
            .actor_type = .normal,
            .icon = null,
            .business = false,
            .stereotype = null,
            .parent_id = null,
            .note_target = null,
            .json_rows = &.{},
            .classes = &.{},
            .styles = &.{},
            .explicit = false,
        };
    }
};

pub const Boundary = struct {
    id: []const u8,
    label: []const u8,
    label_type: LabelType,
    boundary_type: BoundaryType,
    members: []const []const u8,
    classes: []const []const u8,
    styles: []const []const u8,

    pub fn init(id: []const u8, label: []const u8) Boundary {
        return .{
            .id = id,
            .label = label,
            .label_type = .text,
            .boundary_type = .rect,
            .members = &.{},
            .classes = &.{},
            .styles = &.{},
        };
    }
};

pub const Relationship = struct {
    id: []const u8,
    explicit_id: bool,
    source: []const u8,
    target: []const u8,
    rel_type: RelationshipType,
    arrow_start: ArrowMarker,
    arrow_end: ArrowMarker,
    label: ?[]const u8,
    label_type: LabelType,
    min_len: u8,
    classes: []const []const u8,
    styles: []const []const u8,
    animate: bool,
    animation: ?[]const u8,

    pub fn init(id: []const u8, source: []const u8, target: []const u8) Relationship {
        return .{
            .id = id,
            .source = source,
            .target = target,
            .explicit_id = false,
            .rel_type = .association,
            .arrow_start = .none,
            .arrow_end = .point,
            .label = null,
            .label_type = .text,
            .min_len = 1,
            .classes = &.{},
            .styles = &.{},
            .animate = false,
            .animation = null,
        };
    }
};

pub const ClassDef = struct {
    name: []const u8,
    styles: []const []const u8,
};

pub const Model = struct {
    direction: Direction,
    entities: []const Entity,
    boundaries: []const Boundary,
    relationships: []const Relationship,
    classes: []const ClassDef,
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,

    pub const empty: Model = .{
        .direction = .LR,
        .entities = &.{},
        .boundaries = &.{},
        .relationships = &.{},
        .classes = &.{},
        .title = null,
        .acc_title = null,
        .acc_descr = null,
    };
};

// ---------------------------------------------------------------------------
// Line splitting that keeps quoted labels, metadata, JSON, and accDescr blocks
// ---------------------------------------------------------------------------

const LineIter = struct {
    src: []const u8,
    pos: usize = 0,

    fn next(self: *LineIter) ?[]const u8 {
        if (self.pos >= self.src.len) return null;
        const start = self.pos;
        var i = start;
        var brace_depth: usize = 0;
        var in_json_string = false;
        while (i < self.src.len) {
            const c = self.src[i];
            if (brace_depth > 0) {
                if (in_json_string) {
                    if (c == '\\' and i + 1 < self.src.len) {
                        i += 2;
                        continue;
                    }
                    if (c == '"') in_json_string = false;
                    i += 1;
                    continue;
                }
                if (c == '"') {
                    in_json_string = true;
                    i += 1;
                    continue;
                }
                if (c == '{') brace_depth += 1;
                if (c == '}') brace_depth -= 1;
                i += 1;
                continue;
            }
            if (c == '\n') {
                self.pos = i + 1;
                return trimCr(self.src[start..i]);
            }
            if (c == '"' and i + 1 < self.src.len and self.src[i + 1] == '`') {
                i += 2;
                while (i + 1 < self.src.len) : (i += 1) {
                    if (self.src[i] == '`' and self.src[i + 1] == '"') break;
                }
                i = if (i + 1 < self.src.len) i + 2 else self.src.len;
                continue;
            }
            if (c == '"' or c == '\'') {
                const quote = c;
                i += 1;
                while (i < self.src.len and self.src[i] != quote and self.src[i] != '\n') i += 1;
                if (i < self.src.len and self.src[i] == quote) i += 1;
                continue;
            }
            if ((c == '@' and i + 1 < self.src.len and self.src[i + 1] == '{') or c == '{') {
                brace_depth = 1;
                i += if (c == '@') 2 else 1;
                continue;
            }
            i += 1;
        }
        self.pos = self.src.len;
        return trimCr(self.src[start..self.src.len]);
    }
};

fn trimCr(line: []const u8) []const u8 {
    if (line.len > 0 and line[line.len - 1] == '\r') return line[0 .. line.len - 1];
    return line;
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

const Endpoint = struct {
    id: []const u8,
    label: []const u8,
    label_type: LabelType = .text,
    has_label: bool = false,
    shape: ?UseCaseShape = null,
    metadata: []const Property = &.{},
    stereotype: ?[]const u8 = null,
    classes: []const []const u8 = &.{},
};

const Tail = struct {
    explicit_id: ?[]const u8 = null,
    rel_type: RelationshipType = .association,
    arrow_start: ArrowMarker = .none,
    arrow_end: ArrowMarker = .none,
    label: ?[]const u8 = null,
    label_type: LabelType = .text,
    min_len: u8 = 1,
};

const AssignKind = enum { classes, styles, metadata };

const Assignment = struct {
    kind: AssignKind,
    target: []const u8,
    classes: []const []const u8 = &.{},
    styles: []const []const u8 = &.{},
    props: []const Property = &.{},
};

const Quoted = struct {
    text: []const u8,
    label_type: LabelType,
    next: usize,
};

const Parser = struct {
    arena: Allocator,
    model: Model = .{ .direction = .LR },
    entities: std.ArrayList(Entity) = .empty,
    boundaries: std.ArrayList(Boundary) = .empty,
    rels: std.ArrayList(Relationship) = .empty,
    class_defs: std.ArrayList(ClassDef) = .empty,
    assignments: std.ArrayList(Assignment) = .empty,
    edge_counter: u32 = 0,
    note_counter: u32 = 0,
    current_boundary: ?usize = null,

    fn parseLine(self: *Parser, line: []const u8) !void {
        if (self.current_boundary != null) {
            try self.boundaryLine(line);
            return;
        }
        if (mem.eql(u8, line, "end")) return error.InvalidSyntax;
        if (keywordRest(line, "direction")) |rest| {
            self.model.direction = parseDirection(rest) orelse return error.InvalidSyntax;
            return;
        }
        if (keywordRest(line, "accTitle")) |rest| {
            try self.accTitle(rest);
            return;
        }
        if (keywordRest(line, "accDescr")) |rest| {
            try self.accDescr(rest);
            return;
        }
        if (keywordRest(line, "title")) |rest| {
            const trimmed = mem.trim(u8, rest, " \t");
            if (trimmed.len > 0) self.model.title = trimmed;
            return;
        }
        if (keywordRest(line, "actor")) |rest| {
            try self.actorStatement(rest);
            return;
        }
        if (keywordRest(line, "systemBoundary")) |rest| {
            try self.boundaryStart(rest);
            return;
        }
        if (keywordRest(line, "note")) |rest| {
            try self.noteStatement(rest);
            return;
        }
        if (keywordRest(line, "json")) |rest| {
            try self.jsonStatement(rest);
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
        try self.genericLine(line);
    }

    fn boundaryLine(self: *Parser, line: []const u8) !void {
        if (mem.eql(u8, line, "end")) {
            self.current_boundary = null;
            return;
        }
        if (keywordRest(line, "actor")) |rest| {
            try self.actorStatement(rest);
            return;
        }
        if (startsReservedKeyword(line)) return error.InvalidSyntax;
        var pos: usize = 0;
        const ep = try parseEndpoint(self.arena, line, &pos, true);
        skipWs(line, &pos);
        if (pos != line.len) return error.InvalidSyntax;
        try self.declareEndpoint(ep, .usecase, self.current_boundary);
    }

    fn accTitle(self: *Parser, rest: []const u8) !void {
        const trimmed = mem.trim(u8, rest, " \t");
        if (trimmed.len == 0 or trimmed[0] != ':') return error.InvalidSyntax;
        const value = mem.trim(u8, trimmed[1..], " \t");
        self.model.acc_title = if (value.len > 0) value else null;
    }

    fn accDescr(self: *Parser, rest: []const u8) !void {
        const trimmed = mem.trim(u8, rest, " \t");
        if (trimmed.len == 0) return error.InvalidSyntax;
        if (trimmed[0] == ':') {
            const value = mem.trim(u8, trimmed[1..], " \t");
            self.model.acc_descr = if (value.len > 0) value else null;
            return;
        }
        if (trimmed[0] != '{') return error.InvalidSyntax;
        const close = mem.findScalar(u8, trimmed, '}') orelse return error.InvalidSyntax;
        const inner = trimmed[1..close];
        var lines: std.ArrayList([]const u8) = .empty;
        var it = mem.splitScalar(u8, inner, '\n');
        while (it.next()) |raw_line| {
            const trimmed_line = mem.trim(u8, raw_line, " \t\r");
            if (trimmed_line.len > 0) try lines.append(self.arena, trimmed_line);
        }
        if (lines.items.len == 0) {
            self.model.acc_descr = null;
            return;
        }
        var joined: std.ArrayList(u8) = .empty;
        for (lines.items, 0..) |entry, index| {
            if (index > 0) try joined.append(self.arena, '\n');
            try joined.appendSlice(self.arena, entry);
        }
        self.model.acc_descr = joined.items;
    }

    fn actorStatement(self: *Parser, rest: []const u8) !void {
        var pos: usize = 0;
        while (true) {
            skipWs(rest, &pos);
            if (pos >= rest.len) return error.InvalidSyntax;
            const ep = try parseEndpoint(self.arena, rest, &pos, true);
            try self.declareEndpoint(ep, .actor, self.current_boundary);
            skipWs(rest, &pos);
            if (pos < rest.len and rest[pos] == ',') {
                pos += 1;
                continue;
            }
            break;
        }
        skipWs(rest, &pos);
        if (pos != rest.len) return error.InvalidSyntax;
    }

    fn boundaryStart(self: *Parser, rest: []const u8) !void {
        var pos: usize = 0;
        skipWs(rest, &pos);
        if (pos >= rest.len) return error.InvalidSyntax;
        var label: []const u8 = undefined;
        var label_type: LabelType = .text;
        var id: []const u8 = undefined;
        if (rest[pos] == '"' or rest[pos] == '\'') {
            const q = try parseQuoted(rest, pos);
            label = q.text;
            label_type = q.label_type;
            id = try generatedId(self.arena, label);
            pos = q.next;
        } else {
            const start = pos;
            while (pos < rest.len and isWordChar(rest[pos])) pos += 1;
            if (pos == start) return error.InvalidSyntax;
            id = rest[start..pos];
            label = id;
            skipWs(rest, &pos);
            if (pos < rest.len and (rest[pos] == '(' or rest[pos] == '[')) {
                const open = rest[pos];
                const bracket = try parseBracketLabel(rest, &pos, open);
                label = bracket.text;
                label_type = bracket.label_type;
            }
        }
        var props: []const Property = &.{};
        var classes: []const []const u8 = &.{};
        while (true) {
            skipWs(rest, &pos);
            if (pos < rest.len and mem.startsWith(u8, rest[pos..], "@{")) {
                props = try parseMetadata(self.arena, rest, &pos);
                continue;
            }
            if (pos < rest.len and mem.startsWith(u8, rest[pos..], ":::")) {
                pos += 3;
                classes = try parseClassSuffix(self.arena, rest, &pos);
                continue;
            }
            break;
        }
        skipWs(rest, &pos);
        if (pos != rest.len) return error.InvalidSyntax;
        var boundary: Boundary = .{
            .id = id,
            .label = label,
            .label_type = label_type,
            .classes = classes,
        };
        try applyBoundaryMetadata(&boundary, props);
        const index = self.boundaries.items.len;
        try self.boundaries.append(self.arena, boundary);
        self.current_boundary = index;
    }

    fn noteStatement(self: *Parser, rest: []const u8) !void {
        var pos: usize = 0;
        skipWs(rest, &pos);
        const word_start = pos;
        while (pos < rest.len and isWordChar(rest[pos])) pos += 1;
        if (!ascii.eqlIgnoreCase(rest[word_start..pos], "for")) return error.InvalidSyntax;
        skipWs(rest, &pos);
        const target_start = pos;
        if (pos < rest.len and (rest[pos] == '"' or rest[pos] == '\'')) {
            const q = try parseQuoted(rest, pos);
            pos = q.next;
        } else {
            while (pos < rest.len and isWordChar(rest[pos])) pos += 1;
        }
        if (pos == target_start) return error.InvalidSyntax;
        const target = rest[target_start..pos];
        skipWs(rest, &pos);
        if (pos >= rest.len) return error.InvalidSyntax;
        var label: []const u8 = undefined;
        var label_type: LabelType = .text;
        if (rest[pos] == '"' or rest[pos] == '\'') {
            const q = try parseQuoted(rest, pos);
            label = q.text;
            label_type = q.label_type;
            pos = q.next;
            skipWs(rest, &pos);
            if (pos != rest.len) return error.InvalidSyntax;
        } else {
            label = mem.trim(u8, rest[pos..], " \t");
            if (label.len == 0) return error.InvalidSyntax;
        }
        const id = try self.arena.print("note-{d}", .{self.note_counter});
        self.note_counter += 1;
        try self.entities.append(self.arena, .{
            .id = id,
            .label = label,
            .label_type = label_type,
            .kind = .note,
            .note_target = target,
            .explicit = true,
        });
    }

    fn jsonStatement(self: *Parser, rest: []const u8) !void {
        var pos: usize = 0;
        skipWs(rest, &pos);
        const id_start = pos;
        while (pos < rest.len and isWordChar(rest[pos])) pos += 1;
        if (pos == id_start) return error.InvalidSyntax;
        const id = rest[id_start..pos];
        skipWs(rest, &pos);
        if (pos + 1 >= rest.len or rest[pos] != '@' or rest[pos + 1] != '{') {
            return error.InvalidSyntax;
        }
        const open = pos + 1;
        const close = findMatchingBrace(rest, open) orelse return error.InvalidSyntax;
        const json_slice = rest[open .. close + 1];
        const rows = try parseJsonRows(self.arena, json_slice);
        pos = close + 1;
        var classes: []const []const u8 = &.{};
        skipWs(rest, &pos);
        if (pos < rest.len and mem.startsWith(u8, rest[pos..], ":::")) {
            pos += 3;
            classes = try parseClassSuffix(self.arena, rest, &pos);
        }
        skipWs(rest, &pos);
        if (pos != rest.len) return error.InvalidSyntax;
        try self.entities.append(self.arena, .{
            .id = id,
            .label = id,
            .label_type = .text,
            .kind = .json,
            .json_rows = rows,
            .classes = classes,
            .explicit = true,
        });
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
        const names = try takeNameList(self.arena, rest, &pos);
        if (targets.len == 0 or names.len == 0) return error.InvalidSyntax;
        skipWs(rest, &pos);
        if (pos != rest.len) return error.InvalidSyntax;
        for (targets) |target| {
            try self.assignments.append(self.arena, .{
                .kind = .classes,
                .target = target,
                .classes = names,
            });
        }
    }

    fn styleAssign(self: *Parser, rest: []const u8) !void {
        var pos: usize = 0;
        const targets = try takeNameList(self.arena, rest, &pos);
        if (targets.len == 0) return error.InvalidSyntax;
        const styles = try splitStyles(self.arena, rest[pos..]);
        if (styles.len == 0) return error.InvalidSyntax;
        for (targets) |target| {
            try self.assignments.append(self.arena, .{
                .kind = .styles,
                .target = target,
                .styles = styles,
            });
        }
    }

    fn genericLine(self: *Parser, line: []const u8) !void {
        if (try self.metadataAssignment(line)) return;
        if (try self.shorthandClass(line)) return;
        var pos: usize = 0;
        const source = try parseEndpoint(self.arena, line, &pos, true);
        skipWs(line, &pos);
        if (pos >= line.len) {
            try self.declareEndpoint(source, .usecase, self.current_boundary);
            return;
        }
        const parsed_tail = try parseRelationTail(self.arena, line, pos);
        pos = parsed_tail.pos;
        skipWs(line, &pos);
        if (pos != line.len) return error.InvalidSyntax;
        try self.upsertEndpoint(source);
        try self.upsertEndpoint(parsed_tail.target);
        const id = if (parsed_tail.tail.explicit_id) |explicit|
            explicit
        else blk: {
            const generated = try self.arena.print("edge-{d}", .{self.edge_counter});
            self.edge_counter += 1;
            break :blk generated;
        };
        try self.rels.append(self.arena, .{
            .id = id,
            .explicit_id = parsed_tail.tail.explicit_id != null,
            .source = source.id,
            .target = parsed_tail.target.id,
            .rel_type = parsed_tail.tail.rel_type,
            .arrow_start = parsed_tail.tail.arrow_start,
            .arrow_end = parsed_tail.tail.arrow_end,
            .label = parsed_tail.tail.label,
            .label_type = parsed_tail.tail.label_type,
            .min_len = parsed_tail.tail.min_len,
        });
    }

    fn metadataAssignment(self: *Parser, line: []const u8) !bool {
        var pos: usize = 0;
        const start = pos;
        while (pos < line.len and isWordChar(line[pos])) pos += 1;
        if (pos == start) return false;
        const target = line[start..pos];
        skipWs(line, &pos);
        if (!(pos + 1 < line.len and line[pos] == '@' and line[pos + 1] == '{')) {
            return false;
        }
        const props = try parseMetadata(self.arena, line, &pos);
        skipWs(line, &pos);
        if (pos != line.len) return error.InvalidSyntax;
        try self.assignments.append(self.arena, .{
            .kind = .metadata,
            .target = target,
            .props = props,
        });
        return true;
    }

    fn shorthandClass(self: *Parser, line: []const u8) !bool {
        var pos: usize = 0;
        const start = pos;
        while (pos < line.len and isWordChar(line[pos])) pos += 1;
        if (pos == start) return false;
        const target = line[start..pos];
        skipWs(line, &pos);
        if (!mem.startsWith(u8, line[pos..], ":::")) return false;
        pos += 3;
        const names = try parseClassSuffix(self.arena, line, &pos);
        skipWs(line, &pos);
        if (pos != line.len or names.len == 0) return error.InvalidSyntax;
        try self.assignments.append(self.arena, .{
            .kind = .classes,
            .target = target,
            .classes = names,
        });
        return true;
    }

    fn upsertEndpoint(self: *Parser, ep: Endpoint) !void {
        if (self.findEntityIndex(ep.id)) |index| {
            const entity = &self.entities.items[index];
            if (!entity.explicit) {
                if (ep.has_label) {
                    entity.label = ep.label;
                    entity.label_type = ep.label_type;
                }
                if (ep.shape) |shape| entity.shape = shape;
            }
            return;
        }
        try self.entities.append(self.arena, .{
            .id = ep.id,
            .label = ep.label,
            .label_type = ep.label_type,
            .kind = .usecase,
            .shape = ep.shape orelse .ellipse,
            .explicit = false,
        });
    }

    fn declareEndpoint(
        self: *Parser,
        ep: Endpoint,
        kind: EntityKind,
        parent_boundary: ?usize,
    ) !void {
        var index: usize = undefined;
        if (self.findEntityIndex(ep.id)) |existing| {
            index = existing;
            const entity = &self.entities.items[index];
            if (entity.explicit and entity.kind != kind) return error.InvalidSyntax;
            entity.kind = kind;
            if (ep.has_label or !entity.explicit) {
                entity.label = ep.label;
                entity.label_type = ep.label_type;
            }
            if (ep.shape) |shape| entity.shape = shape;
            if (ep.stereotype) |stereo| entity.stereotype = stereo;
            entity.classes = try appendUniqueNames(self.arena, entity.classes, ep.classes);
            entity.explicit = true;
            try applyEntityMetadata(entity, ep.metadata);
        } else {
            index = self.entities.items.len;
            try self.entities.append(self.arena, .{
                .id = ep.id,
                .label = ep.label,
                .label_type = ep.label_type,
                .kind = kind,
                .shape = ep.shape orelse .ellipse,
                .stereotype = ep.stereotype,
                .classes = ep.classes,
                .explicit = true,
            });
            try applyEntityMetadata(&self.entities.items[index], ep.metadata);
        }
        if (parent_boundary) |boundary_index| {
            const boundary = &self.boundaries.items[boundary_index];
            self.entities.items[index].parent_id = boundary.id;
            boundary.members = try appendUniqueNames(self.arena, boundary.members, &.{
                self.entities.items[index].id,
            });
        }
    }

    fn findEntityIndex(self: *Parser, id: []const u8) ?usize {
        for (self.entities.items, 0..) |entity, index| {
            if (mem.eql(u8, entity.id, id)) return index;
        }
        return null;
    }

    fn findBoundaryIndex(self: *Parser, id: []const u8) ?usize {
        for (self.boundaries.items, 0..) |boundary, index| {
            if (mem.eql(u8, boundary.id, id)) return index;
        }
        return null;
    }

    fn findRelationshipIndex(self: *Parser, id: []const u8) ?usize {
        for (self.rels.items, 0..) |relationship, index| {
            if (mem.eql(u8, relationship.id, id)) return index;
        }
        return null;
    }

    fn resolveAssignments(self: *Parser) !void {
        for (self.assignments.items) |assignment| {
            if (self.findEntityIndex(assignment.target)) |index| {
                const entity = &self.entities.items[index];
                switch (assignment.kind) {
                    .classes => entity.classes = try appendUniqueNames(
                        self.arena,
                        entity.classes,
                        assignment.classes,
                    ),
                    .styles => entity.styles = try appendStyles(
                        self.arena,
                        entity.styles,
                        assignment.styles,
                    ),
                    .metadata => try applyEntityMetadata(entity, assignment.props),
                }
                continue;
            }
            if (self.findBoundaryIndex(assignment.target)) |index| {
                const boundary = &self.boundaries.items[index];
                switch (assignment.kind) {
                    .classes => boundary.classes = try appendUniqueNames(
                        self.arena,
                        boundary.classes,
                        assignment.classes,
                    ),
                    .styles => boundary.styles = try appendStyles(
                        self.arena,
                        boundary.styles,
                        assignment.styles,
                    ),
                    .metadata => try applyBoundaryMetadata(boundary, assignment.props),
                }
                continue;
            }
            if (self.findRelationshipIndex(assignment.target)) |index| {
                const relationship = &self.rels.items[index];
                switch (assignment.kind) {
                    .classes => relationship.classes = try appendUniqueNames(
                        self.arena,
                        relationship.classes,
                        assignment.classes,
                    ),
                    .styles => relationship.styles = try appendStyles(
                        self.arena,
                        relationship.styles,
                        assignment.styles,
                    ),
                    .metadata => applyRelationshipMetadata(relationship, assignment.props),
                }
            }
        }
    }

    fn validateNotes(self: *Parser) !void {
        for (self.entities.items) |entity| {
            if (entity.kind != .note) continue;
            const target = entity.note_target orelse return error.InvalidSyntax;
            const index = self.findEntityIndex(target) orelse return error.InvalidSyntax;
            const kind = self.entities.items[index].kind;
            if (kind != .actor and kind != .usecase) return error.InvalidSyntax;
        }
    }
};

/// Parse preprocessed `usecase-beta` text into an arena-owned model.
pub fn parse(arena: Allocator, text: []const u8) !Model {
    var p: Parser = .{ .arena = arena };
    var lines: LineIter = .{ .src = text };
    var header_seen = false;
    while (lines.next()) |raw_line| {
        const line = mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (mem.startsWith(u8, line, "%%")) continue;
        if (!header_seen) {
            if (!mem.eql(u8, line, "usecase-beta")) return error.InvalidSyntax;
            header_seen = true;
            continue;
        }
        try p.parseLine(line);
    }
    if (!header_seen) return error.InvalidSyntax;
    if (p.current_boundary != null) return error.InvalidSyntax;
    try p.validateNotes();
    try p.resolveAssignments();
    p.model.entities = p.entities.items;
    p.model.boundaries = p.boundaries.items;
    p.model.relationships = p.rels.items;
    p.model.classes = p.class_defs.items;
    return p.model;
}

fn applyEntityMetadata(entity: *Entity, props: []const Property) !void {
    for (props) |prop| {
        if (ascii.eqlIgnoreCase(prop.key, "type")) {
            if (entity.kind == .actor) {
                if (ascii.eqlIgnoreCase(prop.value, "normal")) {
                    entity.actor_type = .normal;
                } else if (ascii.eqlIgnoreCase(prop.value, "hollow")) {
                    entity.actor_type = .hollow;
                } else if (ascii.eqlIgnoreCase(prop.value, "awesome")) {
                    entity.actor_type = .awesome;
                } else if (ascii.eqlIgnoreCase(prop.value, "icon")) {
                    entity.actor_type = .icon;
                }
            }
        } else if (ascii.eqlIgnoreCase(prop.key, "icon")) {
            if (entity.kind == .actor) {
                entity.actor_type = .icon;
                entity.icon = prop.value;
            }
        } else if (ascii.eqlIgnoreCase(prop.key, "business")) {
            if (ascii.eqlIgnoreCase(prop.value, "true")) {
                entity.business = true;
            } else if (ascii.eqlIgnoreCase(prop.value, "false")) {
                entity.business = false;
            }
        }
    }
}

fn applyBoundaryMetadata(boundary: *Boundary, props: []const Property) !void {
    for (props) |prop| {
        if (!ascii.eqlIgnoreCase(prop.key, "type")) continue;
        if (ascii.eqlIgnoreCase(prop.value, "package")) {
            boundary.boundary_type = .package;
        } else if (ascii.eqlIgnoreCase(prop.value, "rect")) {
            boundary.boundary_type = .rect;
        }
    }
}

fn applyRelationshipMetadata(relationship: *Relationship, props: []const Property) void {
    for (props) |prop| {
        if (ascii.eqlIgnoreCase(prop.key, "animate")) {
            if (ascii.eqlIgnoreCase(prop.value, "true")) {
                relationship.animate = true;
            } else if (ascii.eqlIgnoreCase(prop.value, "false")) {
                relationship.animate = false;
            }
        } else if (ascii.eqlIgnoreCase(prop.key, "animation")) {
            if (ascii.eqlIgnoreCase(prop.value, "fast") or
                ascii.eqlIgnoreCase(prop.value, "slow"))
            {
                relationship.animation = prop.value;
                relationship.animate = true;
            }
        }
    }
}

fn startsReservedKeyword(line: []const u8) bool {
    const keywords = [_][]const u8{
        "direction", "accTitle", "accDescr", "title", "systemBoundary",
        "note",      "json",     "classDef", "class", "style",
        "end",
    };
    for (keywords) |keyword| {
        if (keywordRest(line, keyword) != null) return true;
    }
    return false;
}

fn keywordRest(line: []const u8, keyword: []const u8) ?[]const u8 {
    if (line.len < keyword.len) return null;
    if (!mem.eql(u8, line[0..keyword.len], keyword)) return null;
    if (line.len == keyword.len) return "";
    const next = line[keyword.len];
    if (!(ascii.isWhitespace(next) or next == ':')) return null;
    return mem.trimStart(u8, line[keyword.len..], " \t");
}

fn parseDirection(rest: []const u8) ?Direction {
    const value = mem.trim(u8, rest, " \t");
    if (mem.eql(u8, value, "TB") or mem.eql(u8, value, "TD")) return .TB;
    if (mem.eql(u8, value, "BT")) return .BT;
    if (mem.eql(u8, value, "LR")) return .LR;
    if (mem.eql(u8, value, "RL")) return .RL;
    return null;
}

fn skipWs(line: []const u8, pos: *usize) void {
    while (pos.* < line.len and (line[pos.*] == ' ' or line[pos.*] == '\t')) pos.* += 1;
}

fn isWordChar(c: u8) bool {
    return ascii.isAlphanumeric(c) or c == '_';
}

fn generatedId(arena: Allocator, label: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, label.len);
    for (label, 0..) |byte, index| {
        out[index] = if (isWordChar(byte)) byte else '_';
    }
    return out;
}

fn parseQuoted(line: []const u8, pos: usize) !Quoted {
    if (pos >= line.len) return error.InvalidSyntax;
    const quote = line[pos];
    if (quote != '"' and quote != '\'') return error.InvalidSyntax;
    if (quote == '"' and pos + 1 < line.len and line[pos + 1] == '`') {
        const start = pos + 2;
        var i = start;
        while (i + 1 < line.len) : (i += 1) {
            if (line[i] == '`' and line[i + 1] == '"') {
                return .{ .text = line[start..i], .label_type = .markdown, .next = i + 2 };
            }
        }
        return error.InvalidSyntax;
    }
    const start = pos + 1;
    var i = start;
    while (i < line.len and line[i] != quote) : (i += 1) {
        if (line[i] == '\n') return error.InvalidSyntax;
    }
    if (i >= line.len) return error.InvalidSyntax;
    return .{ .text = line[start..i], .label_type = .text, .next = i + 1 };
}

const BracketLabel = struct {
    text: []const u8,
    label_type: LabelType,
};

fn parseBracketLabel(line: []const u8, pos: *usize, open: u8) !BracketLabel {
    const close: u8 = if (open == '(') ')' else ']';
    var i = pos.* + 1;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i < line.len and (line[i] == '"' or line[i] == '\'')) {
        const q = try parseQuoted(line, i);
        i = q.next;
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        if (i >= line.len or line[i] != close) return error.InvalidSyntax;
        pos.* = i + 1;
        return .{ .text = q.text, .label_type = q.label_type };
    }
    const start = i;
    while (i < line.len and line[i] != close) : (i += 1) {
        const c = line[i];
        if (c == '\n' or c == open or c == '"' or c == '\'' or c == '{') {
            return error.InvalidSyntax;
        }
        if (c == '@' and i + 1 < line.len and line[i + 1] == '{') return error.InvalidSyntax;
        if (c == ':' and i + 2 < line.len and line[i + 1] == ':' and line[i + 2] == ':') {
            return error.InvalidSyntax;
        }
        if (c == '-' and i + 1 < line.len and line[i + 1] == '-') return error.InvalidSyntax;
    }
    if (i >= line.len) return error.InvalidSyntax;
    const text = mem.trim(u8, line[start..i], " \t");
    pos.* = i + 1;
    return .{ .text = text, .label_type = .text };
}

fn parseStereotype(line: []const u8, pos: *usize) ![]const u8 {
    if (!mem.startsWith(u8, line[pos.*..], "<<")) return error.InvalidSyntax;
    const start = pos.* + 2;
    var i = start;
    while (i + 1 < line.len) : (i += 1) {
        if (line[i] == '\n') return error.InvalidSyntax;
        if (line[i] == '>' and line[i + 1] == '>') {
            const text = mem.trim(u8, line[start..i], " \t");
            if (text.len == 0) return error.InvalidSyntax;
            pos.* = i + 2;
            return text;
        }
    }
    return error.InvalidSyntax;
}

fn findMatchingBrace(line: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var i = open;
    var in_string = false;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_string) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == '"') in_string = false;
            continue;
        }
        if (c == '"') {
            in_string = true;
            continue;
        }
        if (c == '{') depth += 1;
        if (c == '}') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn parseMetadata(arena: Allocator, line: []const u8, pos: *usize) ![]const Property {
    if (pos.* + 1 >= line.len or line[pos.*] != '@' or line[pos.* + 1] != '{') {
        return error.InvalidSyntax;
    }
    const open = pos.* + 1;
    const close = findMatchingBrace(line, open) orelse return error.InvalidSyntax;
    const inner = line[open + 1 .. close];
    pos.* = close + 1;
    return parseProperties(arena, inner);
}

fn parseProperties(arena: Allocator, inner: []const u8) ![]const Property {
    var props: std.ArrayList(Property) = .empty;
    var i: usize = 0;
    while (true) {
        while (i < inner.len and (ascii.isWhitespace(inner[i]) or inner[i] == ',')) i += 1;
        if (i >= inner.len) break;
        const key = try parsePropertyToken(inner, &i);
        while (i < inner.len and ascii.isWhitespace(inner[i])) i += 1;
        if (i >= inner.len or inner[i] != ':') return error.InvalidSyntax;
        i += 1;
        while (i < inner.len and ascii.isWhitespace(inner[i])) i += 1;
        if (i >= inner.len) return error.InvalidSyntax;
        const value = try parsePropertyToken(inner, &i);
        try props.append(arena, .{ .key = key, .value = value });
    }
    return props.items;
}

fn parsePropertyToken(inner: []const u8, pos: *usize) ![]const u8 {
    if (inner[pos.*] == '"' or inner[pos.*] == '\'') {
        const q = try parseQuoted(inner, pos.*);
        if (q.label_type != .text) return error.InvalidSyntax;
        pos.* = q.next;
        return q.text;
    }
    const start = pos.*;
    while (pos.* < inner.len and !ascii.isWhitespace(inner[pos.*]) and inner[pos.*] != ',' and
        inner[pos.*] != ':') pos.* += 1;
    if (pos.* == start) return error.InvalidSyntax;
    return inner[start..pos.*];
}

fn parseClassSuffix(arena: Allocator, line: []const u8, pos: *usize) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    while (true) {
        skipWs(line, pos);
        const start = pos.*;
        while (pos.* < line.len and isWordChar(line[pos.*])) pos.* += 1;
        if (pos.* == start) return error.InvalidSyntax;
        try names.append(arena, line[start..pos.*]);
        skipWs(line, pos);
        if (pos.* < line.len and line[pos.*] == ',') {
            pos.* += 1;
            continue;
        }
        break;
    }
    return names.items;
}

fn parseEndpoint(
    arena: Allocator,
    line: []const u8,
    pos: *usize,
    allow_label: bool,
) !Endpoint {
    skipWs(line, pos);
    if (pos.* >= line.len) return error.InvalidSyntax;
    var ep: Endpoint = .{ .id = "", .label = "" };
    if (line[pos.*] == '"' or line[pos.*] == '\'') {
        const q = try parseQuoted(line, pos.*);
        ep.label = q.text;
        ep.label_type = q.label_type;
        ep.has_label = true;
        ep.id = try generatedId(arena, q.text);
        pos.* = q.next;
    } else {
        const start = pos.*;
        while (pos.* < line.len and isWordChar(line[pos.*])) pos.* += 1;
        if (pos.* == start) return error.InvalidSyntax;
        ep.id = line[start..pos.*];
        ep.label = ep.id;
        if (allow_label and pos.* < line.len and (line[pos.*] == '(' or line[pos.*] == '[')) {
            const open = line[pos.*];
            const bracket = try parseBracketLabel(line, pos, open);
            ep.label = bracket.text;
            ep.label_type = bracket.label_type;
            ep.has_label = true;
            ep.shape = if (open == '(') .ellipse else .rect;
        }
    }
    while (true) {
        skipWs(line, pos);
        if (pos.* < line.len and mem.startsWith(u8, line[pos.*..], "@{")) {
            ep.metadata = try parseMetadata(arena, line, pos);
            continue;
        }
        if (pos.* < line.len and mem.startsWith(u8, line[pos.*..], "<<")) {
            ep.stereotype = try parseStereotype(line, pos);
            continue;
        }
        if (pos.* < line.len and mem.startsWith(u8, line[pos.*..], ":::")) {
            pos.* += 3;
            const classes = try parseClassSuffix(arena, line, pos);
            ep.classes = try appendUniqueNames(arena, ep.classes, classes);
            continue;
        }
        break;
    }
    return ep;
}

const TailParse = struct {
    tail: Tail,
    target: Endpoint,
    pos: usize,
};

fn parseRelationTail(arena: Allocator, line: []const u8, start: usize) !TailParse {
    var pos = start;
    skipWs(line, &pos);
    var tail: Tail = .{};
    if (pos < line.len and isWordChar(line[pos])) {
        const save = pos;
        const id_start = pos;
        while (pos < line.len and isWordChar(line[pos])) pos += 1;
        const word = line[id_start..pos];
        skipWs(line, &pos);
        const not_metadata = !(pos + 1 < line.len and line[pos + 1] == '{');
        if (pos < line.len and line[pos] == '@' and not_metadata) {
            tail.explicit_id = word;
            pos += 1;
            skipWs(line, &pos);
        } else {
            pos = save;
        }
    }
    const endpoint = try parseArrowAndTarget(arena, line, &pos, &tail);
    return .{ .tail = tail, .target = endpoint, .pos = pos };
}

fn parseArrowAndTarget(
    arena: Allocator,
    line: []const u8,
    pos: *usize,
    tail: *Tail,
) !Endpoint {
    skipWs(line, pos);
    if (pos.* >= line.len) return error.InvalidSyntax;
    if (mem.startsWith(u8, line[pos.*..], "--|>")) {
        pos.* += 4;
        tail.rel_type = .generalization;
        tail.arrow_end = .extension;
        return parseTarget(arena, line, pos);
    }
    if (mem.startsWith(u8, line[pos.*..], "..>")) {
        pos.* += 3;
        skipWs(line, pos);
        if (pos.* >= line.len or line[pos.*] != ':') return error.InvalidSyntax;
        pos.* += 1;
        skipWs(line, pos);
        const word_start = pos.*;
        while (pos.* < line.len and isWordChar(line[pos.*])) pos.* += 1;
        const word = line[word_start..pos.*];
        if (ascii.eqlIgnoreCase(word, "include")) {
            tail.rel_type = .include;
            tail.label = "include";
        } else if (ascii.eqlIgnoreCase(word, "extend")) {
            tail.rel_type = .extend;
            tail.label = "extend";
        } else {
            return error.InvalidSyntax;
        }
        tail.arrow_end = .point;
        return parseTarget(arena, line, pos);
    }
    if (line[pos.*] == '<' and pos.* + 2 < line.len and line[pos.* + 1] == '-' and
        line[pos.* + 2] == '-')
    {
        pos.* += 1;
        const dashes = countDashes(line, pos.*);
        pos.* += dashes;
        tail.arrow_start = .point;
        tail.min_len = minLenForDashes(dashes);
        if (dashes == 2) {
            if (try tryLabeledClose(arena, line, pos, tail)) |target| return target;
        }
        return parseTarget(arena, line, pos);
    }
    if ((line[pos.*] == 'o' or line[pos.*] == 'x') and pos.* + 2 < line.len and
        line[pos.* + 1] == '-' and line[pos.* + 2] == '-')
    {
        const marker_char = line[pos.*];
        if (pos.* + 3 < line.len and line[pos.* + 3] == '-') return error.InvalidSyntax;
        pos.* += 3;
        tail.arrow_start = if (marker_char == 'o') .circle else .cross;
        if (try tryLabeledClose(arena, line, pos, tail)) |target| return target;
        return parseTarget(arena, line, pos);
    }
    if (line[pos.*] == '-') {
        const dashes = countDashes(line, pos.*);
        if (dashes < 2) return error.InvalidSyntax;
        pos.* += dashes;
        if (pos.* < line.len and line[pos.*] == '>') {
            pos.* += 1;
            tail.arrow_end = .point;
            tail.min_len = minLenForDashes(dashes);
            return parseTarget(arena, line, pos);
        }
        if (dashes == 2 and pos.* < line.len and line[pos.*] == 'o') {
            pos.* += 1;
            tail.arrow_end = .circle;
            return parseTarget(arena, line, pos);
        }
        if (dashes == 2 and pos.* < line.len and line[pos.*] == 'x') {
            pos.* += 1;
            tail.arrow_end = .cross;
            return parseTarget(arena, line, pos);
        }
        tail.min_len = minLenForDashes(dashes);
        if (try tryLabeledClose(arena, line, pos, tail)) |target| return target;
        return parseTarget(arena, line, pos);
    }
    return error.InvalidSyntax;
}

fn parseTarget(arena: Allocator, line: []const u8, pos: *usize) !Endpoint {
    skipWs(line, pos);
    if (pos.* >= line.len) return error.InvalidSyntax;
    return parseEndpoint(arena, line, pos, true);
}

fn countDashes(line: []const u8, start: usize) usize {
    var i = start;
    while (i < line.len and line[i] == '-') i += 1;
    return i - start;
}

fn minLenForDashes(dashes: usize) u8 {
    const value = if (dashes <= 2) 1 else dashes - 1;
    return @intCast(@min(value, 255));
}

const ClosingOp = struct {
    pos: usize,
    after: usize,
    arrow_end: ArrowMarker,
    min_len: u8,
};

fn findClosingOp(line: []const u8, start: usize) ?ClosingOp {
    var i = start;
    while (i < line.len) {
        if (line[i] == '"' and i + 1 < line.len and line[i + 1] == '`') {
            i += 2;
            while (i + 1 < line.len and !(line[i] == '`' and line[i + 1] == '"')) i += 1;
            i = if (i + 1 < line.len) i + 2 else line.len;
            continue;
        }
        if (line[i] == '"' or line[i] == '\'') {
            const quote = line[i];
            i += 1;
            while (i < line.len and line[i] != quote) i += 1;
            if (i < line.len) i += 1;
            continue;
        }
        if (line[i] == '-' and i + 1 < line.len and line[i + 1] == '-') {
            const dashes = countDashes(line, i);
            const end = i + dashes;
            if (end < line.len and line[end] == '>') {
                return .{
                    .pos = i,
                    .after = end + 1,
                    .arrow_end = .point,
                    .min_len = minLenForDashes(dashes),
                };
            }
            if (dashes == 2 and end < line.len and line[end] == 'o') {
                return .{
                    .pos = i,
                    .after = end + 1,
                    .arrow_end = .circle,
                    .min_len = 1,
                };
            }
            if (dashes == 2 and end < line.len and line[end] == 'x') {
                return .{
                    .pos = i,
                    .after = end + 1,
                    .arrow_end = .cross,
                    .min_len = 1,
                };
            }
            return .{
                .pos = i,
                .after = end,
                .arrow_end = .none,
                .min_len = minLenForDashes(dashes),
            };
        }
        i += 1;
    }
    return null;
}

fn tryLabeledClose(
    arena: Allocator,
    line: []const u8,
    pos: *usize,
    tail: *Tail,
) !?Endpoint {
    const close = findClosingOp(line, pos.*) orelse return null;
    const label_slice = mem.trim(u8, line[pos.*..close.pos], " \t");
    if (label_slice.len == 0) return error.InvalidSyntax;
    const parsed_label = try parseLabelText(label_slice);
    tail.label = parsed_label.text;
    tail.label_type = parsed_label.label_type;
    tail.arrow_end = close.arrow_end;
    if (close.arrow_end != .none) tail.min_len = close.min_len;
    pos.* = close.after;
    const target = try parseTarget(arena, line, pos);
    return target;
}

const ParsedLabel = struct {
    text: []const u8,
    label_type: LabelType,
};

fn parseLabelText(slice: []const u8) !ParsedLabel {
    if (slice.len > 0 and (slice[0] == '"' or slice[0] == '\'')) {
        const q = try parseQuoted(slice, 0);
        if (q.next != slice.len) return error.InvalidSyntax;
        return .{ .text = q.text, .label_type = q.label_type };
    }
    for (slice) |c| {
        if (c == '"' or c == '\'') return error.InvalidSyntax;
    }
    return .{ .text = slice, .label_type = .text };
}

fn takeNameList(arena: Allocator, text: []const u8, pos: *usize) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    while (true) {
        skipWs(text, pos);
        if (pos.* >= text.len) break;
        const start = pos.*;
        while (pos.* < text.len and isWordChar(text[pos.*])) pos.* += 1;
        if (pos.* == start) break;
        try names.append(arena, text[start..pos.*]);
        skipWs(text, pos);
        if (pos.* < text.len and text[pos.*] == ',') {
            pos.* += 1;
            continue;
        }
        break;
    }
    return names.items;
}

fn splitStyles(arena: Allocator, text: []const u8) ![]const []const u8 {
    var styles: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        if (i < text.len and text[i] == '\\' and i + 1 < text.len and text[i + 1] == ',') {
            i += 1;
            continue;
        }
        if (i == text.len or text[i] == ',') {
            const raw = text[start..i];
            const cleaned = try unescapeCommas(arena, raw);
            const decl = mem.trim(u8, cleaned, " \t");
            if (decl.len > 0) try styles.append(arena, decl);
            start = i + 1;
        }
    }
    return styles.items;
}

fn unescapeCommas(arena: Allocator, raw: []const u8) ![]const u8 {
    if (mem.find(u8, raw, "\\,") == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '\\' and i + 1 < raw.len and raw[i + 1] == ',') {
            try out.append(arena, ',');
            i += 2;
        } else {
            try out.append(arena, raw[i]);
            i += 1;
        }
    }
    return out.items;
}

fn appendUniqueNames(
    arena: Allocator,
    existing: []const []const u8,
    more: []const []const u8,
) ![]const []const u8 {
    if (more.len == 0) return existing;
    var result = existing;
    for (more) |name| {
        var found = false;
        for (result) |item| {
            if (mem.eql(u8, item, name)) {
                found = true;
                break;
            }
        }
        if (found) continue;
        const next = try arena.alloc([]const u8, result.len + 1);
        @memcpy(next[0..result.len], result);
        next[result.len] = name;
        result = next;
    }
    return result;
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

// ---------------------------------------------------------------------------
// JSON table rows
// ---------------------------------------------------------------------------

fn parseJsonRows(arena: Allocator, json_slice: []const u8) ![]const JsonRow {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json_slice, .{
        .duplicate_field_behavior = .use_last,
        .parse_numbers = false,
    }) catch return error.InvalidSyntax;
    if (value != .object) return error.InvalidSyntax;
    var rows: std.ArrayList(JsonRow) = .empty;
    try flattenJsonObject(arena, value.object, "", &rows);
    return rows.items;
}

fn flattenJsonObject(
    arena: Allocator,
    object: std.json.ObjectMap,
    path: []const u8,
    rows: *std.ArrayList(JsonRow),
) Allocator.Error!void {
    if (object.count() == 0) {
        if (path.len > 0) try rows.append(arena, .{ .key = path, .value = "{}" });
        return;
    }
    const keys = object.keys();
    const values = object.values();
    for (keys, values) |key, value| {
        const child_path = if (path.len == 0)
            key
        else
            try arena.print("{s}.{s}", .{ path, key });
        try flattenJsonChild(arena, value, child_path, rows);
    }
}

fn flattenJsonChild(
    arena: Allocator,
    value: std.json.Value,
    path: []const u8,
    rows: *std.ArrayList(JsonRow),
) Allocator.Error!void {
    switch (value) {
        .object => |object| try flattenJsonObject(arena, object, path, rows),
        .array => |array| {
            if (array.items.len == 0) {
                try rows.append(arena, .{ .key = path, .value = "[]" });
                return;
            }
            var all_scalars = true;
            for (array.items) |item| {
                if (item == .object or item == .array) {
                    all_scalars = false;
                    break;
                }
            }
            if (all_scalars) {
                for (array.items, 0..) |item, index| {
                    const key = if (index == 0) path else "";
                    try rows.append(arena, .{
                        .key = key,
                        .value = try scalarToString(arena, item),
                    });
                }
                return;
            }
            for (array.items, 0..) |item, index| {
                const child_path = try arena.print("{s}[{d}]", .{ path, index });
                try flattenJsonChild(arena, item, child_path, rows);
            }
        },
        else => try rows.append(arena, .{
            .key = path,
            .value = try scalarToString(arena, value),
        }),
    }
}

fn scalarToString(arena: Allocator, value: std.json.Value) ![]const u8 {
    return switch (value) {
        .null => "null",
        .bool => |flag| if (flag) "true" else "false",
        .string => |text| text,
        .number_string => |text| text,
        .integer => |number| try arena.print("{d}", .{number}),
        .float => |number| try arena.print("{d}", .{number}),
        else => "",
    };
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
    class_defs: []const ClassDef,
    classes: []const []const u8,
    direct: []const []const u8,
) ResolvedStyle {
    var style: ResolvedStyle = .{};
    for (class_defs) |definition| {
        if (mem.eql(u8, definition.name, "default")) applyStyles(arena, &style, definition.styles);
    }
    for (classes) |class_name| {
        for (class_defs) |definition| {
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
        if (parseDash(arena, value)) |dash| {
            style.dash = dash;
            style.dash_set = true;
        }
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
// Labels and text helpers
// ---------------------------------------------------------------------------

const Label = struct {
    lines: []const []const u8 = &.{},
    width: f32 = 0.0,
    height: f32 = 0.0,
    line_h: f32 = 0.0,
    size: f32 = 0.0,
};

fn stripMarkdown(arena: Allocator, raw: []const u8) ![]const u8 {
    var needs = false;
    for (raw) |byte| {
        if (byte == '*' or byte == '`') {
            needs = true;
            break;
        }
    }
    if (!needs) return raw;
    var out: std.ArrayList(u8) = .empty;
    for (raw) |byte| {
        if (byte == '*' or byte == '`') continue;
        try out.append(arena, byte);
    }
    return out.items;
}

fn decodeEntities(arena: Allocator, text: []const u8) ![]const u8 {
    if (mem.findScalar(u8, text, '#') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '#') {
            if (try decodeEntityAt(arena, &out, text[i..])) |consumed| {
                i += consumed;
                continue;
            }
        }
        try out.append(arena, text[i]);
        i += 1;
    }
    return out.items;
}

fn decodeEntityAt(arena: Allocator, out: *std.ArrayList(u8), slice: []const u8) !?usize {
    const semicolon = mem.findScalarPos(u8, slice, 1, ';') orelse return null;
    if (semicolon < 2 or semicolon > 10) return null;
    const body = slice[1..semicolon];
    var name: []const u8 = body;
    var radix: u8 = 10;
    if (body.len > 1 and (body[0] == 'x' or body[0] == 'X')) {
        radix = 16;
        name = body[1..];
    }
    if (radix == 16) {
        const cp = std.fmt.parseInt(u21, name, 16) catch {
            const named = try decodeNamedEntity(arena, out, body, semicolon + 1);
            return named;
        };
        if (cp == 0 or cp > 0x10FFFF) return null;
        try appendCodepoint(arena, out, cp);
        return semicolon + 1;
    }
    const numeric = std.fmt.parseInt(u21, name, 10) catch {
        const named = try decodeNamedEntity(arena, out, body, semicolon + 1);
        return named;
    };
    if (numeric == 0 or numeric > 0x10FFFF) return null;
    try appendCodepoint(arena, out, numeric);
    return semicolon + 1;
}

fn decodeNamedEntity(
    arena: Allocator,
    out: *std.ArrayList(u8),
    body: []const u8,
    consumed: usize,
) !?usize {
    if (eqlLower(body, "quot")) {
        try out.append(arena, '"');
        return consumed;
    }
    if (eqlLower(body, "amp")) {
        try out.append(arena, '&');
        return consumed;
    }
    if (eqlLower(body, "lt")) {
        try out.append(arena, '<');
        return consumed;
    }
    if (eqlLower(body, "gt")) {
        try out.append(arena, '>');
        return consumed;
    }
    if (eqlLower(body, "apos")) {
        try out.append(arena, '\'');
        return consumed;
    }
    if (eqlLower(body, "nbsp")) {
        try appendCodepoint(arena, out, 0xA0);
        return consumed;
    }
    return null;
}

fn eqlLower(body: []const u8, expected: []const u8) bool {
    return ascii.eqlIgnoreCase(body, expected);
}

fn appendCodepoint(arena: Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    if (cp <= 0x7F) {
        try out.append(arena, @intCast(cp));
    } else if (cp <= 0x7FF) {
        try out.append(arena, @intCast(0xC0 | (cp >> 6)));
        try out.append(arena, @intCast(0x80 | (cp & 0x3F)));
    } else if (cp <= 0xFFFF) {
        try out.append(arena, @intCast(0xE0 | (cp >> 12)));
        try out.append(arena, @intCast(0x80 | ((cp >> 6) & 0x3F)));
        try out.append(arena, @intCast(0x80 | (cp & 0x3F)));
    } else {
        try out.append(arena, @intCast(0xF0 | (cp >> 18)));
        try out.append(arena, @intCast(0x80 | ((cp >> 12) & 0x3F)));
        try out.append(arena, @intCast(0x80 | ((cp >> 6) & 0x3F)));
        try out.append(arena, @intCast(0x80 | (cp & 0x3F)));
    }
}

fn makeLabel(
    arena: Allocator,
    measurer: TextMeasurer,
    raw: []const u8,
    label_type: LabelType,
    size: f32,
    bold: bool,
    line_factor: f32,
) !Label {
    const unstyled = if (label_type == .markdown) try stripMarkdown(arena, raw) else raw;
    const text = try decodeEntities(arena, unstyled);
    var lines: std.ArrayList([]const u8) = .empty;
    var iterate = mem.splitScalar(u8, text, '\n');
    while (iterate.next()) |line| {
        if (line.len > 0 and line[line.len - 1] == '\r') {
            try lines.append(arena, line[0 .. line.len - 1]);
        } else {
            try lines.append(arena, line);
        }
    }
    if (lines.items.len == 0) try lines.append(arena, "");
    var width: f32 = 0;
    for (lines.items) |line| {
        width = @max(width, measurer.width(line, size, .{ .bold = bold }));
    }
    const line_h = size * line_factor;
    return .{
        .lines = lines.items,
        .width = width,
        .height = line_h * @as(f32, @floatFromInt(lines.items.len)),
        .line_h = line_h,
        .size = size,
    };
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

fn emitCenteredLabel(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    label: Label,
    center_x: f32,
    top_y: f32,
    weight: scene.FontWeight,
    color: scene.Color,
) !void {
    for (label.lines, 0..) |line, index| {
        const cy = top_y + label.line_h * (@as(f32, @floatFromInt(index)) + 0.5);
        try addText(arena, items, center_x, cy, line, label.size, .middle, weight, color);
    }
}

// ---------------------------------------------------------------------------
// Layout constants and views
// ---------------------------------------------------------------------------

const margin: f32 = 16.0;
const title_gap: f32 = 8.0;
const actor_figure_w: f32 = 40.0;
const actor_figure_h: f32 = 60.0;
const actor_gap: f32 = 6.0;
const label_line_factor: f32 = 1.3;
const tiny_line_factor: f32 = 1.25;
const small_scale: f32 = 0.875;
const tiny_scale: f32 = 0.8125;
const cell_pad: f32 = 10.0;
const note_fold: f32 = 9.0;
const boundary_pad: f32 = 12.0;
const boundary_gap: f32 = 24.0;
const edge_small_factor: f32 = 1.35;
const arrow_length: f32 = 9.0;
const arrow_half: f32 = 4.5;
const marker_radius: f32 = 4.5;
const loop_reach: f32 = 26.0;
const loop_step: f32 = 8.0;
const loop_spread_max: f32 = 8.0;
const base_node_spacing: f32 = 60.0;
const base_rank_spacing: f32 = 60.0;
const include_dash = [_]f32{ 5.0, 4.0 };
const note_dash = [_]f32{ 2.0, 3.0 };

const NodeView = struct {
    entity_index: usize,
    w: f32 = 0.0,
    h: f32 = 0.0,
    label: Label = .empty,
    has_stereo: bool = false,
    stereo: Label = .empty,
    json_key_w: f32 = 0.0,
    json_value_w: f32 = 0.0,
    json_header_h: f32 = 0.0,
    json_row_h: f32 = 0.0,
    style: ResolvedStyle = .{},
    fill: ?scene.Color = null,
    stroke: scene.Color = .{ .r = 0x93, .g = 0x70, .b = 0xDB, .a = 1.0 },
    stroke_width: f32 = 1.0,
    text_color: scene.Color = .{ .r = 0x33, .g = 0x33, .b = 0x33, .a = 1.0 },
    font_size: f32 = 16.0,
    small_size: f32 = 14.0,
    tiny_size: f32 = 13.0,
};

const BoundaryInfo = struct {
    label: Label = .empty,
    style: ResolvedStyle = .{},
    fill: ?scene.Color = null,
    stroke: scene.Color = .{ .r = 0xAA, .g = 0xAA, .b = 0x33, .a = 1.0 },
    stroke_width: f32 = 1.0,
    text_color: scene.Color = .{ .r = 0x33, .g = 0x33, .b = 0x33, .a = 1.0 },
    tab_h: f32 = 0.0,
};

const DrawnEdge = struct {
    from: u32,
    to: u32,
    rel_type: RelationshipType = .association,
    arrow_start: ArrowMarker = .none,
    arrow_end: ArrowMarker = .none,
    min_len: u8 = 1,
    label: ?[]const u8 = null,
    label_type: LabelType = .text,
    classes: []const []const u8 = &.{},
    styles: []const []const u8 = &.{},
    is_note: bool = false,
};

const EdgeView = struct {
    route: []const graph.Point,
    label: ?Label = null,
    label_w: f32 = 0.0,
    label_h: f32 = 0.0,
    label_x: f32 = 0.0,
    label_y: f32 = 0.0,
    label_color: scene.Color = .{ .r = 0x33, .g = 0x33, .b = 0x33, .a = 1.0 },
    self_loop: bool = false,
    from_place: graph.NodePlacement = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    reach: f32 = 0.0,
    spread: f32 = 0.0,
    arrow_start: ArrowMarker = .none,
    arrow_end: ArrowMarker = .none,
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

fn directionOf(direction: Direction) graph.Direction {
    return switch (direction) {
        .TB => .TB,
        .BT => .BT,
        .LR => .LR,
        .RL => .RL,
    };
}

fn withAlpha(color: scene.Color, alpha: f32) scene.Color {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = alpha };
}

fn buildNodeViews(arena: Allocator, model: Model, opts: Options) ![]NodeView {
    const th = opts.theme;
    const font_size = th.font_size;
    const small_size = font_size * small_scale;
    const tiny_size = font_size * tiny_scale;
    const views = try arena.alloc(NodeView, model.entities.len);
    for (model.entities, 0..) |entity, index| {
        const style = resolveStyle(arena, model.classes, entity.classes, entity.styles);
        var view: NodeView = .{
            .entity_index = index,
            .style = style,
            .font_size = font_size,
            .small_size = small_size,
            .tiny_size = tiny_size,
        };
        switch (entity.kind) {
            .actor => {
                view.label = try makeLabel(
                    arena,
                    opts.measurer,
                    entity.label,
                    entity.label_type,
                    font_size,
                    style.bold,
                    label_line_factor,
                );
                if (entity.stereotype) |stereo_text| {
                    const formatted = try arena.print("\u{00AB}{s}\u{00BB}", .{stereo_text});
                    view.stereo = try makeLabel(
                        arena,
                        opts.measurer,
                        formatted,
                        .text,
                        tiny_size,
                        style.bold,
                        tiny_line_factor,
                    );
                    view.has_stereo = true;
                }
                const stereo_w: f32 = if (view.has_stereo) view.stereo.width else 0.0;
                view.w = @max(44.0, @max(actor_figure_w, @max(view.label.width, stereo_w)));
                view.h = actor_figure_h + actor_gap +
                    (if (view.has_stereo) view.stereo.height else 0.0) + view.label.height;
                view.fill = style.fill.resolve(th.actor_bkg) orelse th.background;
                view.stroke = style.stroke.resolve(th.actor_line) orelse th.actor_line;
                view.stroke_width = style.stroke_width orelse 1.5;
                view.text_color = style.text_color orelse th.actor_text;
            },
            .usecase => {
                view.label = try makeLabel(
                    arena,
                    opts.measurer,
                    entity.label,
                    entity.label_type,
                    font_size,
                    style.bold,
                    label_line_factor,
                );
                if (entity.stereotype) |stereo_text| {
                    const formatted = try arena.print("\u{00AB}{s}\u{00BB}", .{stereo_text});
                    view.stereo = try makeLabel(
                        arena,
                        opts.measurer,
                        formatted,
                        .text,
                        tiny_size,
                        style.bold,
                        tiny_line_factor,
                    );
                    view.has_stereo = true;
                }
                const stereo_w: f32 = if (view.has_stereo) view.stereo.width else 0.0;
                const stereo_h: f32 = if (view.has_stereo) view.stereo.height else 0.0;
                const content_w = @max(view.label.width, stereo_w);
                const content_h = view.label.height + stereo_h;
                if (entity.shape == .ellipse) {
                    const extra: f32 = if (entity.business) 60.0 else 44.0;
                    view.w = @max(content_w + extra, 88.0);
                    view.h = @max(content_h + 28.0, 48.0);
                    view.fill = style.fill.resolve(th.primary_color) orelse th.background;
                    view.stroke = style.stroke.resolve(th.primary_border) orelse th.primary_border;
                } else {
                    view.w = @max(content_w + 36.0, 80.0);
                    view.h = @max(content_h + 24.0, 44.0);
                    view.fill = style.fill.resolve(th.primary_color) orelse th.background;
                    view.stroke = style.stroke.resolve(th.primary_border) orelse th.primary_border;
                }
                view.stroke_width = style.stroke_width orelse 1.0;
                view.text_color = style.text_color orelse th.primary_text;
            },
            .json => {
                view.label = try makeLabel(
                    arena,
                    opts.measurer,
                    entity.label,
                    .text,
                    font_size,
                    true,
                    label_line_factor,
                );
                var key_w: f32 = 0.0;
                var value_w: f32 = 0.0;
                for (entity.json_rows) |row| {
                    key_w = @max(key_w, opts.measurer.width(row.key, small_size, .{}));
                    value_w = @max(value_w, opts.measurer.width(row.value, small_size, .{}));
                }
                const gap: f32 = if (key_w > 0) cell_pad else 0.0;
                const header_h = view.label.height + 12.0;
                const row_h = small_size * 1.5 + 4.0;
                view.json_key_w = key_w;
                view.json_value_w = value_w;
                view.json_header_h = header_h;
                view.json_row_h = row_h;
                const body_w = key_w + gap + value_w;
                view.w = @max(@max(view.label.width, body_w) + 2 * cell_pad, 72.0);
                view.h = header_h + row_h * @as(f32, @floatFromInt(entity.json_rows.len)) + 4.0;
                view.fill = style.fill.resolve(th.background) orelse th.background;
                view.stroke = style.stroke.resolve(th.primary_border) orelse th.primary_border;
                view.stroke_width = style.stroke_width orelse 1.0;
                view.text_color = style.text_color orelse th.primary_text;
            },
            .note => {
                view.label = try makeLabel(
                    arena,
                    opts.measurer,
                    entity.label,
                    entity.label_type,
                    small_size,
                    style.bold,
                    label_line_factor,
                );
                view.w = @max(view.label.width + 2 * cell_pad + 6.0, 60.0);
                view.h = @max(view.label.height + 18.0, 32.0);
                view.fill = style.fill.resolve(th.note_bkg) orelse th.background;
                view.stroke = style.stroke.resolve(th.note_border) orelse th.note_border;
                view.stroke_width = style.stroke_width orelse 1.0;
                view.text_color = style.text_color orelse th.text_color;
            },
        }
        views[index] = view;
    }
    return views;
}

fn buildBoundaryInfos(arena: Allocator, model: Model, opts: Options) ![]BoundaryInfo {
    const th = opts.theme;
    const infos = try arena.alloc(BoundaryInfo, model.boundaries.len);
    const default_fill = withAlpha(th.secondary_color, 0.45);
    for (model.boundaries, 0..) |boundary, index| {
        const style = resolveStyle(arena, model.classes, boundary.classes, boundary.styles);
        const label = try makeLabel(
            arena,
            opts.measurer,
            boundary.label,
            boundary.label_type,
            th.font_size,
            style.bold,
            label_line_factor,
        );
        const fill: ?scene.Color = switch (style.fill) {
            .unset => default_fill,
            .none => null,
            .color => |color| color,
        };
        infos[index] = .{
            .label = label,
            .style = style,
            .fill = fill,
            .stroke = style.stroke.resolve(th.secondary_border) orelse th.secondary_border,
            .stroke_width = style.stroke_width orelse 1.0,
            .text_color = style.text_color orelse th.text_color,
            .tab_h = @max(label.height, th.font_size * 1.2) + 8.0,
        };
    }
    return infos;
}

fn findEntityIndex(model: Model, id: []const u8) ?usize {
    for (model.entities, 0..) |entity, index| {
        if (mem.eql(u8, entity.id, id)) return index;
    }
    return null;
}

fn computeBoundaryRects(
    arena: Allocator,
    model: Model,
    infos: []const BoundaryInfo,
    placements: []const graph.NodePlacement,
    graph_width: f32,
) ![]scene.Rect {
    const rects = try arena.alloc(scene.Rect, model.boundaries.len);
    var empty_x = graph_width + boundary_gap;
    for (model.boundaries, 0..) |boundary, bi| {
        var has_member = false;
        var min_x: f32 = math.inf(f32);
        var min_y: f32 = math.inf(f32);
        var max_x: f32 = -math.inf(f32);
        var max_y: f32 = -math.inf(f32);
        for (placements, 0..) |place, ei| {
            if (ei >= model.entities.len) break;
            const parent = model.entities[ei].parent_id orelse continue;
            if (!mem.eql(u8, parent, boundary.id)) continue;
            has_member = true;
            min_x = @min(min_x, place.x);
            min_y = @min(min_y, place.y);
            max_x = @max(max_x, place.x + place.w);
            max_y = @max(max_y, place.y + place.h);
        }
        const info = infos[bi];
        if (!has_member) {
            const w = @max(info.label.width + 2 * boundary_pad + 8.0, 72.0);
            rects[bi] = .{
                .x = empty_x,
                .y = 0,
                .w = w,
                .h = info.tab_h + 2 * boundary_pad,
            };
            empty_x += w + boundary_gap;
            continue;
        }
        const tab_w = @max(info.label.width + 16.0, 48.0);
        const w = @max(
            @max(max_x - min_x + 2 * boundary_pad, tab_w + 8.0),
            info.label.width + 2 * boundary_pad + 8.0,
        );
        rects[bi] = .{
            .x = min_x - boundary_pad,
            .y = min_y - boundary_pad - info.tab_h,
            .w = w,
            .h = (max_y - min_y) + 2 * boundary_pad + info.tab_h,
        };
    }
    return rects;
}

fn boundaryRectsOverlap(rects: []const scene.Rect) bool {
    for (rects, 0..) |a, i| {
        for (rects[i + 1 ..]) |b| {
            if (a.x < b.x + b.w + 1.0 and b.x < a.x + a.w + 1.0 and
                a.y < b.y + b.h + 1.0 and b.y < a.y + a.h + 1.0)
            {
                return true;
            }
        }
    }
    return false;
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

fn defaultDash(edge: DrawnEdge) []const f32 {
    if (edge.is_note) return &note_dash;
    if (edge.rel_type == .include or edge.rel_type == .extend) return &include_dash;
    return &.{};
}

// ---------------------------------------------------------------------------
// Scene item helpers
// ---------------------------------------------------------------------------

fn appendMarker(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    marker: ArrowMarker,
    tip: scene.Point,
    direction: scene.Point,
    color: scene.Color,
    background: scene.Color,
) !void {
    switch (marker) {
        .none => {},
        .point, .extension => {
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
            const hollow = marker == .extension;
            try items.append(arena, .{ .path = .{ .ops = ops, .paint = .{
                .fill = if (hollow) background else color,
                .stroke = color,
                .stroke_width = if (hollow) 1.2 else 1.0,
                .line_join = .round,
            } } });
        },
        .circle => {
            try items.append(arena, .{ .ellipse = .{
                .rect = .{
                    .x = tip.x - marker_radius,
                    .y = tip.y - marker_radius,
                    .w = 2 * marker_radius,
                    .h = 2 * marker_radius,
                },
                .paint = .{
                    .fill = background,
                    .stroke = color,
                    .stroke_width = 1.2,
                },
            } });
        },
        .cross => {
            const dx = direction.x;
            const dy = direction.y;
            const px = -dy;
            const py = dx;
            const extent = 4.0;
            const ops = try arena.alloc(scene.PathOp, 4);
            ops[0] = .{ .move_to = .{
                .x = tip.x + (dx + px) * extent,
                .y = tip.y + (dy + py) * extent,
            } };
            ops[1] = .{ .line_to = .{
                .x = tip.x - (dx + px) * extent,
                .y = tip.y - (dy + py) * extent,
            } };
            ops[2] = .{ .move_to = .{
                .x = tip.x + (dx - px) * extent,
                .y = tip.y + (dy - py) * extent,
            } };
            ops[3] = .{ .line_to = .{
                .x = tip.x - (dx - px) * extent,
                .y = tip.y - (dy - py) * extent,
            } };
            try items.append(arena, .{ .path = .{ .ops = ops, .paint = .{
                .stroke = color,
                .stroke_width = 1.5,
                .line_cap = .round,
            } } });
        },
    }
}

fn emitEdge(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    edge: EdgeView,
    shift_x: f32,
    shift_y: f32,
    background: scene.Color,
) !void {
    if (edge.self_loop) {
        const place = edge.from_place;
        const right = place.x + place.w + shift_x;
        const cy = place.y + place.h * 0.5 + shift_y;
        const start: scene.Point = .{ .x = right, .y = cy - edge.spread };
        const c1: scene.Point = .{ .x = right + edge.reach, .y = cy - edge.spread };
        const c2: scene.Point = .{ .x = right + edge.reach, .y = cy + edge.spread };
        const end: scene.Point = .{ .x = right, .y = cy + edge.spread };
        const ops = try arena.alloc(scene.PathOp, 2);
        ops[0] = .{ .move_to = start };
        ops[1] = .{ .cubic_to = .{ .c1 = c1, .c2 = c2, .to = end } };
        try items.append(arena, .{ .path = .{ .ops = ops, .paint = .{
            .stroke = edge.stroke,
            .stroke_width = edge.stroke_width,
            .dash = edge.dash,
            .line_cap = .round,
        } } });
        try appendMarker(
            arena,
            items,
            edge.arrow_start,
            start,
            .{ .x = -1, .y = 0 },
            edge.stroke,
            background,
        );
        try appendMarker(
            arena,
            items,
            edge.arrow_end,
            end,
            .{ .x = -1, .y = 0 },
            edge.stroke,
            background,
        );
        return;
    }
    if (edge.route.len < 2) return;
    const ops = try arena.alloc(scene.PathOp, edge.route.len);
    ops[0] = .{ .move_to = .{
        .x = edge.route[0].x + shift_x,
        .y = edge.route[0].y + shift_y,
    } };
    for (edge.route[1..], 1..) |point, index| {
        ops[index] = .{ .line_to = .{ .x = point.x + shift_x, .y = point.y + shift_y } };
    }
    try items.append(arena, .{ .path = .{ .ops = ops, .paint = .{
        .stroke = edge.stroke,
        .stroke_width = edge.stroke_width,
        .dash = edge.dash,
        .line_cap = .round,
    } } });
    const first_canonical = edge.route[0];
    const second = edge.route[1];
    var start_dir: scene.Point = .{
        .x = first_canonical.x - second.x,
        .y = first_canonical.y - second.y,
    };
    const start_len = @sqrt(start_dir.x * start_dir.x + start_dir.y * start_dir.y);
    if (start_len > 0) {
        start_dir.x /= start_len;
        start_dir.y /= start_len;
        try appendMarker(
            arena,
            items,
            edge.arrow_start,
            .{ .x = first_canonical.x + shift_x, .y = first_canonical.y + shift_y },
            start_dir,
            edge.stroke,
            background,
        );
    }
    const last_canonical = edge.route[edge.route.len - 1];
    const prev = edge.route[edge.route.len - 2];
    var end_dir: scene.Point = .{
        .x = last_canonical.x - prev.x,
        .y = last_canonical.y - prev.y,
    };
    const end_len = @sqrt(end_dir.x * end_dir.x + end_dir.y * end_dir.y);
    if (end_len > 0) {
        end_dir.x /= end_len;
        end_dir.y /= end_len;
        try appendMarker(
            arena,
            items,
            edge.arrow_end,
            .{ .x = last_canonical.x + shift_x, .y = last_canonical.y + shift_y },
            end_dir,
            edge.stroke,
            background,
        );
    }
}

fn emitBoundaries(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    model: Model,
    infos: []const BoundaryInfo,
    rects: []const scene.Rect,
    opts: Options,
    shift_x: f32,
    shift_y: f32,
) !void {
    const th = opts.theme;
    for (model.boundaries, 0..) |boundary, index| {
        const rect = rects[index];
        const info = infos[index];
        const x = rect.x + shift_x;
        const y = rect.y + shift_y;
        const paint: scene.Paint = .{
            .fill = info.fill,
            .stroke = info.stroke,
            .stroke_width = info.stroke_width,
            .dash = if (info.style.dash_set) info.style.dash else &.{},
        };
        if (boundary.boundary_type == .package) {
            const tab_w = @min(@max(info.label.width + 16.0, 48.0), rect.w);
            try items.append(arena, .{ .rect = .{
                .rect = .{ .x = x, .y = y, .w = tab_w, .h = info.tab_h },
                .paint = paint,
            } });
            try items.append(arena, .{ .rect = .{
                .rect = .{ .x = x, .y = y + info.tab_h, .w = rect.w, .h = rect.h - info.tab_h },
                .paint = paint,
            } });
            const label_top = y + (info.tab_h - info.label.height) * 0.5;
            try emitCenteredLabel(
                arena,
                items,
                info.label,
                x + tab_w * 0.5,
                label_top,
                if (info.style.bold) .bold else .normal,
                info.text_color,
            );
        } else {
            try items.append(arena, .{ .rect = .{
                .rect = .{ .x = x, .y = y, .w = rect.w, .h = rect.h },
                .radius = th.radius,
                .paint = paint,
            } });
            const label_top = y + (info.tab_h - info.label.height) * 0.5;
            try emitCenteredLabel(
                arena,
                items,
                info.label,
                x + rect.w * 0.5,
                label_top,
                if (info.style.bold) .bold else .normal,
                info.text_color,
            );
        }
    }
}

fn emitActor(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    entity: Entity,
    view: NodeView,
    place: graph.NodePlacement,
    opts: Options,
    shift_x: f32,
    shift_y: f32,
) !void {
    const th = opts.theme;
    const x = place.x + shift_x;
    const y = place.y + shift_y;
    const cx = x + place.w * 0.5;
    const fig_top = y;
    const fill = view.fill orelse th.background;
    const stroke = view.stroke;
    const limb_width = view.stroke_width;
    switch (entity.actor_type) {
        .normal, .hollow => {
            const head_fill: scene.Color = if (entity.actor_type == .hollow)
                th.background
            else
                fill;
            try items.append(arena, .{ .ellipse = .{
                .rect = .{ .x = cx - 9.0, .y = fig_top + 3.0, .w = 18.0, .h = 18.0 },
                .paint = .{ .fill = head_fill, .stroke = stroke, .stroke_width = limb_width },
            } });
            const ops = try arena.alloc(scene.PathOp, 8);
            ops[0] = .{ .move_to = .{ .x = cx, .y = fig_top + 21.0 } };
            ops[1] = .{ .line_to = .{ .x = cx, .y = fig_top + 38.0 } };
            ops[2] = .{ .move_to = .{ .x = cx - 14.0, .y = fig_top + 27.0 } };
            ops[3] = .{ .line_to = .{ .x = cx + 14.0, .y = fig_top + 27.0 } };
            ops[4] = .{ .move_to = .{ .x = cx, .y = fig_top + 38.0 } };
            ops[5] = .{ .line_to = .{ .x = cx - 11.0, .y = fig_top + 57.0 } };
            ops[6] = .{ .move_to = .{ .x = cx, .y = fig_top + 38.0 } };
            ops[7] = .{ .line_to = .{ .x = cx + 11.0, .y = fig_top + 57.0 } };
            try items.append(arena, .{ .path = .{ .ops = ops, .paint = .{
                .stroke = stroke,
                .stroke_width = limb_width,
                .line_cap = .round,
            } } });
        },
        .awesome => {
            try items.append(arena, .{ .ellipse = .{
                .rect = .{ .x = cx - 9.0, .y = fig_top + 2.0, .w = 18.0, .h = 18.0 },
                .paint = .{ .fill = stroke, .stroke = stroke, .stroke_width = limb_width },
            } });
            const torso = try arena.alloc(scene.PathOp, 6);
            torso[0] = .{ .move_to = .{ .x = cx - 12.0, .y = fig_top + 56.0 } };
            torso[1] = .{ .line_to = .{ .x = cx - 9.0, .y = fig_top + 34.0 } };
            torso[2] = .{ .quad_to = .{
                .ctrl = .{ .x = cx, .y = fig_top + 22.0 },
                .to = .{ .x = cx + 9.0, .y = fig_top + 34.0 },
            } };
            torso[3] = .{ .line_to = .{ .x = cx + 12.0, .y = fig_top + 56.0 } };
            torso[4] = .{ .line_to = .{ .x = cx - 12.0, .y = fig_top + 56.0 } };
            torso[5] = .close;
            try items.append(arena, .{ .path = .{ .ops = torso, .paint = .{
                .fill = stroke,
                .stroke = stroke,
                .stroke_width = limb_width,
                .line_join = .round,
            } } });
        },
        .icon => {
            try items.append(arena, .{ .rect = .{
                .rect = .{ .x = cx - 14.0, .y = fig_top + 10.0, .w = 28.0, .h = 28.0 },
                .radius = 4.0,
                .paint = .{ .fill = fill, .stroke = stroke, .stroke_width = limb_width },
            } });
            try items.append(arena, .{ .ellipse = .{
                .rect = .{ .x = cx - 4.0, .y = fig_top + 15.0, .w = 8.0, .h = 8.0 },
                .paint = .{ .fill = stroke, .stroke = stroke, .stroke_width = 1.0 },
            } });
            const shoulders = try arena.alloc(scene.PathOp, 2);
            shoulders[0] = .{ .move_to = .{ .x = cx - 7.0, .y = fig_top + 31.0 } };
            shoulders[1] = .{ .quad_to = .{
                .ctrl = .{ .x = cx, .y = fig_top + 22.0 },
                .to = .{ .x = cx + 7.0, .y = fig_top + 31.0 },
            } };
            try items.append(arena, .{ .path = .{ .ops = shoulders, .paint = .{
                .stroke = stroke,
                .stroke_width = 1.5,
                .line_cap = .round,
            } } });
        },
    }
    if (entity.business) {
        const slash = try arena.alloc(scene.PathOp, 2);
        if (entity.actor_type == .icon) {
            slash[0] = .{ .move_to = .{ .x = cx - 11.0, .y = fig_top + 33.0 } };
            slash[1] = .{ .line_to = .{ .x = cx + 11.0, .y = fig_top + 15.0 } };
        } else {
            slash[0] = .{ .move_to = .{ .x = cx - 7.0, .y = fig_top + 21.0 } };
            slash[1] = .{ .line_to = .{ .x = cx + 7.0, .y = fig_top + 3.0 } };
        }
        try items.append(arena, .{ .path = .{ .ops = slash, .paint = .{
            .stroke = stroke,
            .stroke_width = 1.2,
            .line_cap = .round,
        } } });
    }
    var text_top = fig_top + actor_figure_h + actor_gap;
    const weight: scene.FontWeight = if (view.style.bold) .bold else .normal;
    if (view.has_stereo) {
        try emitCenteredLabel(arena, items, view.stereo, cx, text_top, weight, view.text_color);
        text_top += view.stereo.height;
    }
    try emitCenteredLabel(arena, items, view.label, cx, text_top, weight, view.text_color);
}

fn emitUseCase(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    entity: Entity,
    view: NodeView,
    place: graph.NodePlacement,
    opts: Options,
    shift_x: f32,
    shift_y: f32,
) !void {
    const th = opts.theme;
    const x = place.x + shift_x;
    const y = place.y + shift_y;
    const cx = x + place.w * 0.5;
    const cy = y + place.h * 0.5;
    const fill = view.fill orelse th.background;
    const paint: scene.Paint = .{
        .fill = fill,
        .stroke = view.stroke,
        .stroke_width = view.stroke_width,
    };
    if (entity.shape == .ellipse) {
        try items.append(arena, .{ .ellipse = .{
            .rect = .{ .x = x, .y = y, .w = place.w, .h = place.h },
            .paint = paint,
        } });
        if (entity.business) {
            const right = x + place.w;
            const slash = try arena.alloc(scene.PathOp, 2);
            slash[0] = .{ .move_to = .{ .x = right - 24.0, .y = cy + 11.0 } };
            slash[1] = .{ .line_to = .{ .x = right - 10.0, .y = cy - 11.0 } };
            try items.append(arena, .{ .path = .{ .ops = slash, .paint = .{
                .stroke = view.stroke,
                .stroke_width = view.stroke_width,
            } } });
        }
    } else {
        try items.append(arena, .{ .rect = .{
            .rect = .{ .x = x, .y = y, .w = place.w, .h = place.h },
            .radius = th.radius,
            .paint = paint,
        } });
        if (entity.business) {
            const right = x + place.w;
            const slash = try arena.alloc(scene.PathOp, 2);
            slash[0] = .{ .move_to = .{ .x = right - 16.0, .y = cy + 10.0 } };
            slash[1] = .{ .line_to = .{ .x = right - 7.0, .y = cy - 10.0 } };
            try items.append(arena, .{ .path = .{ .ops = slash, .paint = .{
                .stroke = view.stroke,
                .stroke_width = view.stroke_width,
            } } });
        }
    }
    const stereo_h: f32 = if (view.has_stereo) view.stereo.height else 0.0;
    const total_h = stereo_h + view.label.height;
    var text_top = cy - total_h * 0.5;
    const weight: scene.FontWeight = if (view.style.bold) .bold else .normal;
    if (view.has_stereo) {
        try emitCenteredLabel(arena, items, view.stereo, cx, text_top, weight, view.text_color);
        text_top += stereo_h;
    }
    try emitCenteredLabel(arena, items, view.label, cx, text_top, weight, view.text_color);
}

fn emitNote(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    view: NodeView,
    place: graph.NodePlacement,
    opts: Options,
    shift_x: f32,
    shift_y: f32,
) !void {
    const th = opts.theme;
    const x = place.x + shift_x;
    const y = place.y + shift_y;
    const fold = @min(note_fold, @min(place.w, place.h) * 0.4);
    const fill = view.fill orelse th.note_bkg;
    const body = try arena.alloc(scene.PathOp, 6);
    body[0] = .{ .move_to = .{ .x = x, .y = y } };
    body[1] = .{ .line_to = .{ .x = x + place.w - fold, .y = y } };
    body[2] = .{ .line_to = .{ .x = x + place.w, .y = y + fold } };
    body[3] = .{ .line_to = .{ .x = x + place.w, .y = y + place.h } };
    body[4] = .{ .line_to = .{ .x = x, .y = y + place.h } };
    body[5] = .close;
    try items.append(arena, .{ .path = .{ .ops = body, .paint = .{
        .fill = fill,
        .stroke = view.stroke,
        .stroke_width = view.stroke_width,
        .line_join = .round,
    } } });
    const flap = try arena.alloc(scene.PathOp, 3);
    flap[0] = .{ .move_to = .{ .x = x + place.w - fold, .y = y } };
    flap[1] = .{ .line_to = .{ .x = x + place.w - fold, .y = y + fold } };
    flap[2] = .{ .line_to = .{ .x = x + place.w, .y = y + fold } };
    try items.append(arena, .{ .path = .{ .ops = flap, .paint = .{
        .stroke = view.stroke,
        .stroke_width = view.stroke_width,
        .line_join = .round,
    } } });
    const cx = x + place.w * 0.5;
    const top = y + (place.h - view.label.height) * 0.5;
    try emitCenteredLabel(
        arena,
        items,
        view.label,
        cx,
        top,
        if (view.style.bold) .bold else .normal,
        view.text_color,
    );
}

fn emitJson(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    entity: Entity,
    view: NodeView,
    place: graph.NodePlacement,
    opts: Options,
    shift_x: f32,
    shift_y: f32,
) !void {
    const th = opts.theme;
    const x = place.x + shift_x;
    const y = place.y + shift_y;
    const fill = view.fill orelse th.background;
    try items.append(arena, .{ .rect = .{
        .rect = .{ .x = x, .y = y, .w = place.w, .h = place.h },
        .radius = th.radius,
        .paint = .{
            .fill = fill,
            .stroke = view.stroke,
            .stroke_width = view.stroke_width,
        },
    } });
    const cx = x + place.w * 0.5;
    const header_top = y + (view.json_header_h - view.label.height) * 0.5;
    try emitCenteredLabel(
        arena,
        items,
        view.label,
        cx,
        header_top,
        .bold,
        view.text_color,
    );
    const divider = try arena.alloc(scene.PathOp, 2);
    divider[0] = .{ .move_to = .{ .x = x, .y = y + view.json_header_h } };
    divider[1] = .{ .line_to = .{ .x = x + place.w, .y = y + view.json_header_h } };
    try items.append(arena, .{ .path = .{ .ops = divider, .paint = .{
        .stroke = view.stroke,
        .stroke_width = 1.0,
    } } });
    const key_col_w = if (view.json_key_w > 0) view.json_key_w + cell_pad else 0.0;
    if (key_col_w > 0) {
        const column = try arena.alloc(scene.PathOp, 2);
        column[0] = .{ .move_to = .{
            .x = x + cell_pad + view.json_key_w + cell_pad * 0.5,
            .y = y + view.json_header_h,
        } };
        column[1] = .{ .line_to = .{
            .x = x + cell_pad + view.json_key_w + cell_pad * 0.5,
            .y = y + place.h,
        } };
        try items.append(arena, .{ .path = .{ .ops = column, .paint = .{
            .stroke = view.stroke,
            .stroke_width = 1.0,
        } } });
    }
    const rows_top = y + view.json_header_h + 2.0;
    const weight: scene.FontWeight = if (view.style.bold) .bold else .normal;
    for (entity.json_rows, 0..) |row, index| {
        const row_center = rows_top + view.json_row_h *
            (@as(f32, @floatFromInt(index)) + 0.5);
        try addText(
            arena,
            items,
            x + cell_pad,
            row_center,
            row.key,
            view.small_size,
            .start,
            weight,
            view.text_color,
        );
        try addText(
            arena,
            items,
            x + cell_pad + key_col_w,
            row_center,
            row.value,
            view.small_size,
            .start,
            weight,
            view.text_color,
        );
    }
}

fn emitNode(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    model: Model,
    view: NodeView,
    place: graph.NodePlacement,
    opts: Options,
    shift_x: f32,
    shift_y: f32,
) !void {
    const entity = model.entities[view.entity_index];
    switch (entity.kind) {
        .actor => try emitActor(arena, items, entity, view, place, opts, shift_x, shift_y),
        .usecase => try emitUseCase(arena, items, entity, view, place, opts, shift_x, shift_y),
        .note => try emitNote(arena, items, view, place, opts, shift_x, shift_y),
        .json => try emitJson(arena, items, entity, view, place, opts, shift_x, shift_y),
    }
}

fn emptyScene(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    model: Model,
    opts: Options,
) !scene.Scene {
    const th = opts.theme;
    const base: f32 = @max(2 * margin, 32.0);
    const title_text = model.title;
    if (title_text) |title| {
        const width = opts.measurer.width(title, th.font_size, .{ .bold = true });
        const view_w = @max(base, width + 2 * margin);
        const title_h = th.font_size * 1.5;
        const view_h = @max(base, title_h + title_gap + 2 * margin);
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
            .background = th.background,
            .font_family = th.font_family,
            .title = model.acc_title orelse model.title,
            .desc = model.acc_descr,
        };
    }
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = base, .h = base },
        .items = items.items,
        .background = th.background,
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------

/// Lay out a parsed use case model into a scene.
pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    var items: std.ArrayList(scene.Item) = .empty;
    if (model.relationships.len > opts.limits.max_edges) return error.TooManyEdges;
    if (model.entities.len == 0 and model.boundaries.len == 0) {
        return emptyScene(arena, &items, model, opts);
    }
    const views = try buildNodeViews(arena, model, opts);
    const infos = try buildBoundaryInfos(arena, model, opts);

    const node_inputs = try arena.alloc(graph.NodeInput, model.entities.len);
    for (views, 0..) |view, index| {
        node_inputs[index] = .{ .size = .{ .w = view.w, .h = view.h } };
    }
    var drawn: std.ArrayList(DrawnEdge) = .empty;
    var edge_inputs: std.ArrayList(graph.EdgeInput) = .empty;
    for (model.relationships) |relationship| {
        const from = findEntityIndex(model, relationship.source) orelse continue;
        const to = findEntityIndex(model, relationship.target) orelse continue;
        try drawn.append(arena, .{
            .from = @intCast(from),
            .to = @intCast(to),
            .rel_type = relationship.rel_type,
            .arrow_start = relationship.arrow_start,
            .arrow_end = relationship.arrow_end,
            .min_len = relationship.min_len,
            .label = relationship.label,
            .label_type = relationship.label_type,
            .classes = relationship.classes,
            .styles = relationship.styles,
        });
        try edge_inputs.append(arena, .{
            .from = @intCast(from),
            .to = @intCast(to),
            .min_len = relationship.min_len,
        });
    }
    for (model.entities, 0..) |entity, index| {
        if (entity.kind != .note) continue;
        const target_id = entity.note_target orelse continue;
        const target = findEntityIndex(model, target_id) orelse continue;
        try drawn.append(arena, .{
            .from = @intCast(index),
            .to = @intCast(target),
            .rel_type = .note,
            .arrow_start = .none,
            .arrow_end = .none,
            .min_len = 1,
            .is_note = true,
        });
        try edge_inputs.append(arena, .{
            .from = @intCast(index),
            .to = @intCast(target),
            .min_len = 1,
        });
    }

    var node_spacing = base_node_spacing;
    var rank_spacing = base_rank_spacing;
    var result: graph.Result = undefined;
    var rects: []scene.Rect = &.{};
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const candidate = try graph.layout(arena, node_inputs, edge_inputs.items, .{
            .direction = directionOf(model.direction),
            .node_spacing = node_spacing,
            .rank_spacing = rank_spacing,
        });
        const candidate_rects = try computeBoundaryRects(
            arena,
            model,
            infos,
            candidate.nodes,
            candidate.width,
        );
        result = candidate;
        rects = candidate_rects;
        if (attempt >= 4 or !boundaryRectsOverlap(candidate_rects)) break;
        node_spacing = node_spacing * 1.5 + 10.0;
        rank_spacing = rank_spacing * 1.3 + 10.0;
    }

    const small = th.font_size * small_scale;
    const edges = try arena.alloc(EdgeView, drawn.items.len);
    var bounds: Bounds = .{};
    if (result.width > 0 or result.height > 0) {
        bounds.includeRect(.{ .x = 0, .y = 0, .w = result.width, .h = result.height });
    }
    for (result.nodes) |place| {
        bounds.includeRect(.{ .x = place.x, .y = place.y, .w = place.w, .h = place.h });
    }
    for (rects) |rect| bounds.includeRect(rect);
    const loop_seen = try arena.alloc(u32, model.entities.len);
    @memset(loop_seen, 0);
    for (drawn.items, 0..) |edge, index| {
        const route = result.routes[index].points;
        const style = resolveStyle(arena, model.classes, edge.classes, edge.styles);
        var label: ?Label = null;
        if (edge.label) |raw| {
            if (raw.len > 0) {
                label = try makeLabel(
                    arena,
                    opts.measurer,
                    raw,
                    edge.label_type,
                    small,
                    style.bold,
                    edge_small_factor,
                );
            }
        }
        const plate_w: f32 = if (label) |value| value.width + 8.0 else 0.0;
        const plate_h: f32 = if (label) |value| value.height + 4.0 else 0.0;
        var view: EdgeView = .{
            .route = route,
            .label = label,
            .label_w = plate_w,
            .label_h = plate_h,
            .label_color = style.text_color orelse th.text_color,
            .arrow_start = edge.arrow_start,
            .arrow_end = edge.arrow_end,
            .stroke = style.stroke.resolve(th.line_color) orelse th.line_color,
            .stroke_width = style.stroke_width orelse 1.0,
            .dash = if (style.dash_set) style.dash else defaultDash(edge),
        };
        if (edge.from == edge.to) {
            const place = result.nodes[edge.from];
            const seen = loop_seen[edge.from];
            loop_seen[edge.from] = seen + 1;
            view.self_loop = true;
            view.from_place = place;
            view.reach = loop_reach + @as(f32, @floatFromInt(seen)) * loop_step;
            const limit = @max(place.h * 0.4, 0.0);
            view.spread = @min(
                loop_spread_max + @as(f32, @floatFromInt(seen)) * 4.0,
                limit,
            );
            const right = place.x + place.w;
            const cy = place.y + place.h * 0.5;
            view.label_x = right + view.reach * 0.75 + 6.0 + plate_w * 0.5;
            view.label_y = cy;
            bounds.includePoint(.{ .x = right + view.reach, .y = cy - view.spread });
            bounds.includePoint(.{ .x = right + view.reach, .y = cy + view.spread });
        } else {
            const mid = routeMidpoint(route);
            view.label_x = mid.x;
            view.label_y = mid.y;
            for (route) |point| bounds.includePoint(.{ .x = point.x, .y = point.y });
        }
        if (label != null) {
            bounds.includeRect(.{
                .x = view.label_x - plate_w * 0.5,
                .y = view.label_y - plate_h * 0.5,
                .w = plate_w,
                .h = plate_h,
            });
        }
        edges[index] = view;
    }

    const title_text = model.title;
    const title_w: f32 = if (title_text) |title|
        opts.measurer.width(title, th.font_size, .{ .bold = true })
    else
        0.0;
    const title_h: f32 = if (title_text != null) th.font_size * 1.5 else 0.0;
    const title_band: f32 = if (title_text != null) title_h + title_gap else 0.0;
    const bounds_w = if (bounds.empty()) 0.0 else @max(bounds.max_x - bounds.min_x, 0.0);
    const bounds_h = if (bounds.empty()) 0.0 else @max(bounds.max_y - bounds.min_y, 0.0);
    const content_w = @max(bounds_w, title_w);
    const view_w = @max(content_w + 2 * margin, 2 * margin);
    const view_h = @max(bounds_h + title_band + 2 * margin, 2 * margin);
    const shift_x = if (bounds.empty())
        margin
    else
        margin + (view_w - 2 * margin - bounds_w) * 0.5 - bounds.min_x;
    const shift_y = if (bounds.empty())
        margin + title_band
    else
        margin + title_band - bounds.min_y;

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
    try emitBoundaries(arena, &items, model, infos, rects, opts, shift_x, shift_y);
    for (edges) |edge| try emitEdge(arena, &items, edge, shift_x, shift_y, th.background);
    for (views, 0..) |view, index| {
        try emitNode(
            arena,
            &items,
            model,
            view,
            result.nodes[index],
            opts,
            shift_x,
            shift_y,
        );
    }
    for (edges) |edge| {
        const label = edge.label orelse continue;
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
        try emitCenteredLabel(
            arena,
            &items,
            label,
            lx,
            ly - label.height * 0.5,
            .normal,
            edge.label_color,
        );
    }

    return .{
        .view_box = .{ .x = 0, .y = 0, .w = view_w, .h = view_h },
        .items = items.items,
        .background = th.background,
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
        "corpus/mermaid-12.1.0/docs/usecase-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    return parsed.array.items;
}

fn hasAll(bytes: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (mem.find(u8, bytes, needle) == null) return false;
    }
    return true;
}

test "usecase: all 24 docs examples parse and render deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const items = try readDocs(arena);
    try testing.expectEqual(@as(usize, 24), items.len);
    const expected = [_][]const []const u8{
        &.{ "Customer", "Place order", "Order system" },
        &.{
            "Support",    "Browse catalogue", "Track delivery",
            "Storefront", "Fulfilment",       "include",
        },
        &.{
            "Support",    "Browse catalogue", "Track delivery",
            "Storefront", "Fulfilment",       "include",
        },
        &.{ "Main administrator", "Sign in", "Generate report", "Reset password" },
        &.{
            "Normal actor",    "Hollow actor",          "Awesome actor",
            "Registered icon", "Missing icon fallback", "Manage",
        },
        &.{
            "Sales agent",          "\u{00AB}Employee\u{00BB}", "Prepare quote",
            "\u{00AB}Core\u{00BB}", "Archive quote",            "\u{00AB}Record\u{00BB}",
        },
        &.{ "*Analyst*", "**Literal markers**", "Costs 19.95 EUR", "files R&amp;D report" },
        &.{
            "Reviewer",                   "**Literal markers**",          "Formatted label",
            "with a physical line break", "Show &quot;quoted&quot; text", "opens form",
        },
        &.{ "User", "Login", "Dashboard" },
        &.{
            "Payment service", "Payment clerk", "Authorize payment",
            "Create receipt",  "#4b4b7a",
        },
        &.{ "Payment service", "Payment clerk", "Authorize payment" },
        &.{ "User", "Support", "Start", "Finish" },
        &.{"include account details"},
        &.{
            "Admin",   "Person", "Checkout", "Payment", "ApplyCoupon",
            "include", "extend",
        },
        &.{ "starts checkout", "include", "#0066cc", "#dd3333" },
        &.{ "Requires an active session", "Starts the workflow", "Sign in" },
        &.{
            "Inspect payload", "Payload", "second in source", "first after 2",
            "enabled",         "count",   "missing",          "colors",
            "Red",             "Green",   "address.city",     "Oslo",
            "items[0].name",   "Book",    "emptyObject",      "emptyArray",
        },
        &.{
            "Customer", "Checkout", "Edit profile", "Account", "Session",
            "active",   "#cc3333",  "#536878",
        },
        &.{ "Customer", "Browse catalogue", "Checkout", "Catalogue", "Payment", "include" },
        &.{ "Customer", "Auditor", "Browse catalogue", "Checkout" },
        &.{ "Customer", "Browse catalog" },
        &.{ "Account access use cases", "Sign in", "Reset password" },
        &.{
            "Ordering System",                   "\u{00AB}Employee\u{00BB}", "Browse products",
            "Checkout",                          "Process payment",          "Review order",
            "OrderData",                         "pending",                  "items[0].name",
            "Validates the cart before payment", "places order",             "include",
            "#c8a02a",                           "#6b46c1",
        },
        &.{ "Reset", "password", "Refund (partial)" },
    };
    for (items, 0..) |item, index| {
        const source = stripFrontmatter(item.string);
        const first = renderSvg(arena, source, .{}) catch |err| {
            print("usecase docs[{d}] render failed: {s}\n", .{ index, @errorName(err) });
            return err;
        };
        try expectCleanSvg(first);
        const sc = try renderScene(arena, source, .{});
        try expectSceneInside(&sc);
        try testing.expect(sc.items.len > 0);
        try testing.expect(mem.find(u8, first, "<text ") != null);
        if (!hasAll(first, expected[index])) {
            print("usecase docs[{d}] missing expected text\n", .{index});
            return error.TestUnexpectedResult;
        }
        const second = try renderSvg(arena, source, .{});
        try testing.expectEqualStrings(first, second);
    }
}

test "usecase: parse structure for declarations, boundaries, edges, and json" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const items = try readDocs(arena);

    const basics = try parse(arena, stripFrontmatter(items[0].string));
    try testing.expectEqual(Direction.LR, basics.direction);
    try testing.expectEqual(@as(usize, 2), basics.entities.len);
    try testing.expectEqual(EntityKind.actor, basics.entities[0].kind);
    try testing.expectEqualStrings("Customer", basics.entities[0].label);
    try testing.expectEqual(EntityKind.usecase, basics.entities[1].kind);
    try testing.expectEqualStrings("Place order", basics.entities[1].label);
    try testing.expectEqualStrings("Order_system", basics.entities[1].parent_id.?);
    try testing.expectEqual(@as(usize, 1), basics.boundaries.len);
    try testing.expectEqualStrings("Order_system", basics.boundaries[0].id);
    try testing.expectEqualStrings("Order system", basics.boundaries[0].label);
    try testing.expectEqual(@as(usize, 1), basics.boundaries[0].members.len);
    try testing.expectEqual(@as(usize, 1), basics.relationships.len);
    try testing.expectEqualStrings("Customer", basics.relationships[0].source);
    try testing.expectEqualStrings("Checkout", basics.relationships[0].target);
    try testing.expectEqual(ArrowMarker.point, basics.relationships[0].arrow_end);

    const forward = try parse(arena, stripFrontmatter(items[3].string));
    try testing.expectEqual(EntityKind.actor, forward.entities[0].kind);
    try testing.expectEqualStrings("Main administrator", forward.entities[2].label);
    try testing.expectEqualStrings("Sign in", forward.entities[1].label);
    try testing.expectEqual(UseCaseShape.rect, forward.entities[3].shape);
    try testing.expectEqualStrings("Reset_password", forward.entities[4].id);
    try testing.expectEqualStrings("Reset password", forward.entities[4].label);

    const arrows = try parse(arena, stripFrontmatter(items[11].string));
    try testing.expectEqual(@as(usize, 7), arrows.relationships.len);
    const markers = [_]struct { start: ArrowMarker, end: ArrowMarker }{
        .{ .start = .none, .end = .point },
        .{ .start = .point, .end = .none },
        .{ .start = .none, .end = .none },
        .{ .start = .none, .end = .circle },
        .{ .start = .circle, .end = .none },
        .{ .start = .none, .end = .cross },
        .{ .start = .cross, .end = .none },
    };
    for (arrows.relationships, markers) |relationship, expected| {
        try testing.expectEqual(expected.start, relationship.arrow_start);
        try testing.expectEqual(expected.end, relationship.arrow_end);
    }

    const typed = try parse(arena, stripFrontmatter(items[13].string));
    try testing.expectEqual(RelationshipType.generalization, typed.relationships[0].rel_type);
    try testing.expectEqual(ArrowMarker.extension, typed.relationships[0].arrow_end);
    try testing.expectEqual(RelationshipType.include, typed.relationships[1].rel_type);
    try testing.expectEqual(RelationshipType.extend, typed.relationships[2].rel_type);
    try testing.expectEqualStrings("include", typed.relationships[1].label.?);
    try testing.expectEqualStrings("extend", typed.relationships[2].label.?);

    const decorated = try parse(arena, stripFrontmatter(items[14].string));
    try testing.expectEqualStrings("opens", decorated.relationships[0].id);
    try testing.expect(decorated.relationships[0].explicit_id);
    try testing.expectEqual(@as(u8, 2), decorated.relationships[0].min_len);
    try testing.expectEqualStrings("starts checkout", decorated.relationships[0].label.?);
    try testing.expectEqualStrings("emphasized", decorated.relationships[0].classes[0]);
    try testing.expectEqual(@as(usize, 2), decorated.relationships[0].styles.len);
    try testing.expectEqualStrings("fast", decorated.relationships[0].animation.?);
    try testing.expect(decorated.relationships[0].animate);
    try testing.expectEqualStrings("payment", decorated.relationships[1].id);
    try testing.expectEqual(RelationshipType.include, decorated.relationships[1].rel_type);
    try testing.expectEqual(@as(usize, 1), decorated.classes.len);

    const table = try parse(arena, stripFrontmatter(items[16].string));
    const json_entity = table.entities[1];
    try testing.expectEqual(EntityKind.json, json_entity.kind);
    try testing.expectEqual(@as(usize, 11), json_entity.json_rows.len);
    try testing.expectEqualStrings("2", json_entity.json_rows[0].key);
    try testing.expectEqualStrings("second in source", json_entity.json_rows[0].value);
    try testing.expectEqualStrings("colors", json_entity.json_rows[5].key);
    try testing.expectEqualStrings("Red", json_entity.json_rows[5].value);
    try testing.expectEqualStrings("", json_entity.json_rows[6].key);
    try testing.expectEqualStrings("Green", json_entity.json_rows[6].value);
    try testing.expectEqualStrings("items[0].name", json_entity.json_rows[8].key);
    try testing.expectEqualStrings("Book", json_entity.json_rows[8].value);
    try testing.expectEqualStrings("emptyObject", json_entity.json_rows[9].key);
    try testing.expectEqualStrings("{}", json_entity.json_rows[9].value);
    try testing.expectEqualStrings("emptyArray", json_entity.json_rows[10].key);
    try testing.expectEqualStrings("[]", json_entity.json_rows[10].value);

    const escaped = try parse(arena, stripFrontmatter(items[23].string));
    try testing.expectEqualStrings("Reset\npassword", escaped.entities[1].label);
    try testing.expectEqual(LabelType.markdown, escaped.entities[1].label_type);
    try testing.expectEqualStrings("Refund #40;partial#41;", escaped.entities[2].label);

    const package = try parse(arena, stripFrontmatter(items[9].string));
    try testing.expectEqual(BoundaryType.package, package.boundaries[0].boundary_type);
    try testing.expectEqualStrings("Payment service", package.boundaries[0].label);
    try testing.expectEqual(@as(usize, 3), package.boundaries[0].members.len);
    try testing.expectEqualStrings("system", package.boundaries[0].classes[0]);

    const derived = try parse(arena, stripFrontmatter(items[10].string));
    try testing.expectEqualStrings("Payment_service", derived.boundaries[0].id);
    try testing.expectEqual(BoundaryType.package, derived.boundaries[0].boundary_type);

    const rich = try parse(arena, stripFrontmatter(items[22].string));
    try testing.expectEqualStrings("Online ordering use cases", rich.acc_title.?);
    try testing.expectStringStartsWith(rich.acc_descr.?, "A customer places an order");
    try testing.expectEqual(BoundaryType.package, rich.boundaries[0].boundary_type);
    try testing.expectEqual(@as(usize, 4), rich.boundaries[0].members.len);
    const staff = rich.entities[1];
    try testing.expectEqual(ActorType.hollow, staff.actor_type);
    try testing.expect(staff.business);
    try testing.expectEqualStrings("Employee", staff.stereotype.?);
    try testing.expectEqualStrings("Core", rich.entities[3].stereotype.?);
    try testing.expectEqual(EntityKind.note, rich.entities[7].kind);
    try testing.expectEqualStrings("Checkout", rich.entities[7].note_target.?);
    try testing.expectEqualStrings("starts", rich.relationships[0].id);
    try testing.expectEqual(@as(u8, 2), rich.relationships[0].min_len);
    try testing.expectEqual(@as(usize, 2), rich.relationships[2].styles.len);

    const titles = try parse(arena, stripFrontmatter(items[21].string));
    try testing.expectEqualStrings("Account access use cases", titles.acc_title.?);
    try testing.expectStringStartsWith(titles.acc_descr.?, "A customer signs in");
}

test "usecase: edge cases, self loops, parallel edges, and errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const empty_svg = try renderSvg(arena, "usecase-beta\n", .{});
    try expectCleanSvg(empty_svg);
    const empty_sc = try renderScene(arena, "usecase-beta\n", .{});
    try expectSceneInside(&empty_sc);

    const direction_source =
        "usecase-beta\n" ++
        "direction TD\n" ++
        "actor A\n" ++
        "actor B\n" ++
        "Use\n" ++
        "A --> Use\n" ++
        "B --> Use\n" ++
        "Use ..> : include Use\n" ++
        "A -- \"label\" --> Use\n";
    const model = try parse(arena, direction_source);
    try testing.expectEqual(Direction.TB, model.direction);
    const sc = try renderScene(arena, direction_source, .{});
    try expectSceneInside(&sc);
    const svg = try renderSvg(arena, direction_source, .{});
    try expectCleanSvg(svg);
    try testing.expect(mem.find(u8, svg, ">include</text>") != null);
    try testing.expect(mem.find(u8, svg, ">label</text>") != null);

    const metadata_multiline =
        "usecase-beta\n" ++
        "actor \"Customer Service\"@{\n" ++
        "  type: hollow,\n" ++
        "  business: true,\n" ++
        "} <<Human>>:::external\n" ++
        "\"Customer Service\" --> \"Handle Tickets\"\n";
    const mm = try parse(arena, metadata_multiline);
    try testing.expectEqualStrings("Customer_Service", mm.entities[0].id);
    try testing.expectEqualStrings("Customer Service", mm.entities[0].label);
    try testing.expectEqual(ActorType.hollow, mm.entities[0].actor_type);
    try testing.expect(mm.entities[0].business);
    try testing.expectEqualStrings("Human", mm.entities[0].stereotype.?);
    try testing.expectEqualStrings("external", mm.entities[0].classes[0]);
    try testing.expectEqualStrings("Handle_Tickets", mm.entities[1].id);
    try testing.expectEqualStrings("Handle Tickets", mm.entities[1].label);
    try testing.expectEqualStrings("Customer_Service", mm.relationships[0].source);

    const empty_boundary = "usecase-beta\nsystemBoundary Empty\nend\n";
    const eb_sc = try renderScene(arena, empty_boundary, .{});
    try expectSceneInside(&eb_sc);

    try testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "Usecase-beta\nA\n"));
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "usecase-beta\nunknown command\n"),
    );
    try testing.expectError(error.InvalidSyntax, parse(arena, "usecase-beta\nactor User as U\n"));
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "usecase-beta\nsystemBoundary Open\nA\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "usecase-beta\nsystemBoundary Outer\nsystemBoundary Inner\nend\nend\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "usecase-beta\nsystemBoundary B\nUser --> Login\nend\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "usecase-beta\nnote for Ghost \"missing\"\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "usecase-beta\nactor User\nnote for User\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "usecase-beta\nactor User\nUser -->\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "usecase-beta\nactor User\nUser -left-> Login\n"),
    );
    try testing.expectError(error.InvalidSyntax, parse(arena, "usecase-beta\nactor \"Bob\n"));
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "usecase-beta\njson Payload@{\"a\": }\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "usecase-beta\njson Payload@{\"a\": 1}\nnote for Payload \"bad\"\n"),
    );
}

test "usecase: generated 50-node diagram renders deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "usecase-beta\ndirection LR\n");
    for (0..10) |i| {
        try source.print(arena, "actor Actor{d}(\"Actor {d}\")\n", .{ i, i });
    }
    try source.appendSlice(arena, "systemBoundary Core\n");
    for (0..20) |i| {
        try source.print(arena, "  Case{d}(\"Use case {d}\")\n", .{ i, i });
    }
    try source.appendSlice(arena, "end\nsystemBoundary Extra\n");
    for (20..40) |i| {
        try source.print(arena, "  Case{d}[\"Record {d}\"]\n", .{ i, i });
    }
    try source.appendSlice(arena, "end\n");
    for (0..10) |i| {
        try source.print(arena, "Actor{d} --> Case{d}\n", .{ i, i });
        try source.print(arena, "Actor{d} -- \"flow {d}\" --> Case{d}\n", .{ i, i, i + 20 });
    }
    for (0..20) |i| {
        try source.print(arena, "Case{d} --> Case{d}\n", .{ i, (i + 1) % 20 });
    }
    for (0..10) |i| {
        try source.print(arena, "Case{d} ..> : include Case{d}\n", .{ i, (i + 2) % 20 });
    }
    const first = try renderSvg(arena, source.items, .{});
    const second = try renderSvg(arena, source.items, .{});
    try expectCleanSvg(first);
    try testing.expectEqualStrings(first, second);
    const sc = try renderScene(arena, source.items, .{});
    try expectSceneInside(&sc);
    try testing.expect(mem.find(u8, first, ">Actor 0</text>") != null);
    try testing.expect(mem.find(u8, first, ">Use case 19</text>") != null);
    try testing.expect(mem.find(u8, first, ">Record 39</text>") != null);
    try testing.expect(mem.find(u8, first, ">flow 0</text>") != null);
    try testing.expect(mem.find(u8, first, ">include</text>") != null);
}
