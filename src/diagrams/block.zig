//! Block diagram: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0` (`block` / `block-beta`,
//! `corpus/mermaid-12.1.0/grammar/block/block.jison`): `columns N|auto`,
//! nodes with flowchart-style bracket shapes and optional `:span`, `space` and
//! `space:N`, nested composites (`block ... end`, `block:ID ... end`, optional
//! `block:ID:span`), block arrows (`id<["label"]>(right, down)`), links
//! (`-->`, `==>`, `-.->`, `~~~`, labelled `-- "x" -->`, arrow ends), and
//! `style` / `classDef` / `class` declarations. `%%` comment lines and
//! frontmatter are normally removed by `preprocess.zig`; `parse` also skips
//! `%%` full-line comments so direct model tests can pass corpus examples.
//!
//! The model is arena-owned: ids, labels, and class names borrow `text` or live
//! in `arena`. Layout allocates views, path ops, and scene items in `arena`;
//! keep `text` and `arena` alive while the model or scene is used.
//!
//! Layout is a grid: each container fills rows sequentially with `columns`
//! cells (auto puts every child in one row), spans cover adjacent columns, and
//! nesting containers reserve an inset and a title band. Cell sizes come from
//! measured labels; rows and columns stretch to the widest/tallest member.
//! Edges route as straight or orthogonal polylines between block borders with
//! explicit arrowheads, labels, and a small obstacle check. Shapes follow the
//! grammar's bracket vocabulary; unknown bracket pairs fall back to a plain
//! rectangle, matching the grammar's `na` type.
//!
//! Deliberate limits: `:::` classes, frontmatter config/theme, `linkStyle` and
//! `accTitle` are not part of the block grammar and are not read. Style
//! declarations accept `fill`, `stroke`, `stroke-width`, `color` and
//! `stroke-dasharray` with `#rgb`/`#rrggbb` colors or `none`; other properties
//! and color syntaxes are ignored. Composites use the theme's secondary palette
//! (`#ffffde` / `#aaaa33`); the `blockColorIndex.spec.ts` per-palette CSS slots
//! are not emitted. Label spans wider than the remaining row columns are clamped
//! to the row (as Pele does) instead of overflowing.

const std = @import("std");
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
const text_mod = @import("../text.zig");
const TextMeasurer = text_mod.TextMeasurer;
const theme_mod = @import("../theme.zig");

// Hard bounds so a malformed or hostile diagram cannot grow without limit.
const max_columns: u32 = 10_000;
const max_span: u32 = 1_000;
const max_blocks: usize = 20_000;
const default_max_edges: usize = 5_000;

// Layout metrics in CSS pixels, tuned against Mermaid's block spacing.
const cell_gap: f32 = 12;
const container_inset: f32 = 12;
const composite_title_gap: f32 = 4;
const min_node_width: f32 = 48;
const min_node_height: f32 = 40;
const node_pad_x: f32 = 14;
const node_pad_y: f32 = 10;
const edge_font_scale: f32 = 0.875;
const edge_font_min: f32 = 10;
const edge_line_factor: f32 = 1.25;
const arrow_overhang: f32 = 6;
const arrow_max_depth: f32 = 18;
const arrow_nub: f32 = 12;
const arrow_head_length: f32 = 9;
const arrow_head_half: f32 = 4.5;
const corner_radius: f32 = 8;
const edge_width: f32 = 1.5;
const edge_thick_width: f32 = 3;
const marker_radius: f32 = 4;
const obstacle_budget: usize = 200_000;
const dotted_dash = [_]f32{ 3, 4 };

const arrow_right: u8 = 1;
const arrow_left: u8 = 2;
const arrow_up: u8 = 4;
const arrow_down: u8 = 8;

/// Bracket shape vocabulary from the block grammar's `typeStr2Type`.
pub const Shape = enum {
    none,
    square,
    round,
    circle,
    double_circle,
    diamond,
    hexagon,
    stadium,
    subroutine,
    cylinder,
    rect_left_inv_arrow,
    lean_right,
    lean_left,
    trapezoid,
    inv_trapezoid,
    block_arrow,
};

pub const Kind = enum { leaf, composite, space };

pub const ArrowKind = enum { none, point, circle, cross };

/// A paint property in a style declaration: unset keeps the inherited value,
/// `none` clears paint, and `color` overrides it.
pub const StyleValue = union(enum) {
    unset,
    none,
    color: scene.Color,
};

/// Parsed CSS-ish declaration subset: `fill`, `stroke`, `stroke-width`,
/// `color`, and `stroke-dasharray`. Unknown declarations are ignored.
pub const Style = struct {
    fill: StyleValue,
    stroke: StyleValue,
    text_color: StyleValue,
    stroke_width: ?f32,
    dash: ?[]const f32,

    pub const empty: Style = .{
        .fill = .unset,
        .stroke = .unset,
        .text_color = .unset,
        .stroke_width = null,
        .dash = null,
    };
};

pub const Block = struct {
    id: []const u8,
    label: []const u8,
    kind: Kind,
    shape: Shape,
    /// Columns occupied in the parent grid (minimum 1).
    span: u32,
    /// Grid width for this block's children; 0 is `columns auto` (one row).
    columns: u32,
    /// Bitmask of `right=1, left=2, up=4, down=8` for block arrows.
    arrow_mask: u8,
    /// Indices into `Model.blocks`.
    children: []const u32,
    classes: []const []const u8,
    style: Style,

    pub fn init(id: []const u8, label: []const u8) Block {
        return .{
            .id = id,
            .label = label,
            .kind = .leaf,
            .shape = .none,
            .span = 1,
            .columns = 0,
            .arrow_mask = 0,
            .children = &.{},
            .classes = &.{},
            .style = .{},
        };
    }
};

pub const Edge = struct {
    /// Indices into `Model.blocks`.
    start: u32,
    end: u32,
    label: []const u8,
    start_arrow: ArrowKind,
    end_arrow: ArrowKind,
    thick: bool,
    dotted: bool,

    pub fn init(start: u32, end: u32) Edge {
        return .{
            .start = start,
            .end = end,
            .label = "",
            .start_arrow = .none,
            .end_arrow = .none,
            .thick = false,
            .dotted = false,
        };
    }
};

pub const ClassDef = struct {
    name: []const u8,
    style: Style,
};

pub const Model = struct {
    /// Block 0 is the implicit root container (`id` "root", not addressable).
    blocks: []const Block,
    edges: []const Edge,
    class_defs: []const ClassDef,

    pub fn init(blocks: []const Block) Model {
        return .{
            .blocks = blocks,
            .edges = &.{},
            .class_defs = &.{},
        };
    }
};

const PendingStyle = struct {
    id: []const u8,
    style: Style,
};

const PendingClass = struct {
    id: []const u8,
    class_name: []const u8,
};

const BuilderBlock = struct {
    id: []const u8,
    label: []const u8 = "",
    kind: Kind = .leaf,
    shape: Shape = .none,
    span: u32 = 1,
    columns: u32 = 0,
    arrow_mask: u8 = 0,
    children: std.ArrayList(u32) = .empty,
    classes: std.ArrayList([]const u8) = .empty,
    style: Style = .empty,
};

const ParsedNode = struct {
    id: []const u8,
    label: ?[]const u8 = null,
    shape: Shape = .none,
    arrow_mask: u8 = 0,
    span: u32 = 1,
    has_shape: bool = false,
    has_span: bool = false,
};

const ShapeInfo = struct {
    label: []const u8,
    shape: Shape,
    arrow_mask: u8,
};

const LinkInfo = struct {
    start_link: bool = false,
    start_arrow: ArrowKind = .none,
    end_arrow: ArrowKind = .none,
    thick: bool = false,
    dotted: bool = false,
};

const LinkMatch = struct {
    end: usize,
    info: LinkInfo,
};

const LinkCandidates = struct {
    full_end: usize = 0,
    start_end: usize = 0,
};

const Parser = struct {
    arena: Allocator,
    src: []const u8,
    pos: usize = 0,
    blocks: std.ArrayList(BuilderBlock) = .empty,
    by_id: std.StringHashMapUnmanaged(u32) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    class_defs: std.ArrayList(ClassDef) = .empty,
    pending_styles: std.ArrayList(PendingStyle) = .empty,
    pending_classes: std.ArrayList(PendingClass) = .empty,
    open: std.ArrayList(u32) = .empty,
    next_anon: u32 = 1,
    max_edges: usize = default_max_edges,

    fn run(arena: Allocator, text: []const u8, max_edges: usize) !Model {
        var p: Parser = .{ .arena = arena, .src = text, .max_edges = max_edges };
        try p.blocks.append(arena, .{
            .id = "root",
            .label = "",
            .kind = .composite,
        });
        try p.open.append(arena, 0);
        try p.parseHeader();
        try p.parseStatements();
        return p.finish();
    }

    fn parseHeader(self: *Parser) !void {
        self.skipTrivia();
        if (self.consumeKeyword("block-beta")) return;
        if (self.startsWith("block") and self.boundaryAt(self.pos + "block".len) and
            self.byteAt(self.pos + "block".len) != ':')
        {
            self.pos += "block".len;
            return;
        }
        return error.InvalidSyntax;
    }

    fn parseStatements(self: *Parser) !void {
        while (true) {
            self.skipTrivia();
            if (self.pos >= self.src.len) {
                if (self.open.items.len != 1) return error.InvalidSyntax;
                return;
            }
            if (self.consumeKeyword("end")) {
                if (self.open.items.len == 1) return error.InvalidSyntax;
                _ = self.open.pop();
                continue;
            }
            if (self.startsWith("block:")) {
                try self.parseNamedBlock();
                continue;
            }
            if (try self.tryOpenAnonymousBlock()) continue;
            if (try self.tryParseColumns()) continue;
            if (try self.tryParseSpace()) continue;
            if (try self.tryParseClassDef()) continue;
            if (try self.tryParseClassStmt()) continue;
            if (try self.tryParseStyleStmt()) continue;
            try self.parseNodeStatement();
        }
    }

    fn parseNamedBlock(self: *Parser) !void {
        self.pos += "block:".len;
        self.skipTrivia();
        const node = try self.parseNode();
        const index = try self.ensureComposite(node);
        try self.open.append(self.arena, index);
    }

    fn ensureComposite(self: *Parser, node: ParsedNode) !u32 {
        if (self.by_id.get(node.id)) |index| {
            const block = &self.blocks.items[index];
            if (node.label) |label| block.label = label;
            if (node.has_span) block.span = node.span;
            block.kind = .composite;
            return index;
        }
        const index: u32 = @intCast(self.blocks.items.len);
        if (index >= max_blocks) return error.TooManyBlocks;
        try self.blocks.append(self.arena, .{
            .id = node.id,
            .label = node.label orelse "",
            .kind = .composite,
            .shape = node.shape,
            .span = node.span,
            .arrow_mask = node.arrow_mask,
        });
        try self.by_id.put(self.arena, node.id, index);
        try self.attach(index);
        return index;
    }

    fn tryOpenAnonymousBlock(self: *Parser) !bool {
        var width: usize = 0;
        if (self.startsWith("block-beta") and
            self.boundaryAt(self.pos + "block-beta".len))
        {
            width = "block-beta".len;
        } else if (self.startsWith("block") and
            self.boundaryAt(self.pos + "block".len) and
            self.byteAt(self.pos + "block".len) != ':')
        {
            width = "block".len;
        } else {
            return false;
        }
        self.pos += width;
        const id = try self.arena.print("__anon-{d}", .{self.nextAnon()});
        const index: u32 = @intCast(self.blocks.items.len);
        if (index >= max_blocks) return error.TooManyBlocks;
        try self.blocks.append(self.arena, .{
            .id = id,
            .label = "",
            .kind = .composite,
        });
        try self.attach(index);
        try self.open.append(self.arena, index);
        return true;
    }

    fn tryParseColumns(self: *Parser) !bool {
        if (!self.startsWith("columns")) return false;
        var q = self.pos + "columns".len;
        if (q >= self.src.len or !isHorizontalSpace(self.src[q])) return false;
        while (q < self.src.len and isHorizontalSpace(self.src[q])) q += 1;
        if (self.startsWithAt(q, "auto") and
            (q + "auto".len >= self.src.len or !isWordChar(self.src[q + "auto".len])))
        {
            self.blocks.items[self.current()].columns = 0;
            self.pos = q + "auto".len;
            return true;
        }
        const start = q;
        while (q < self.src.len and std.ascii.isDigit(self.src[q])) q += 1;
        if (q == start) return false;
        const value = std.fmt.parseInt(u32, self.src[start..q], 10) catch
            return error.InvalidColumns;
        if (value == 0 or value > max_columns) return error.InvalidColumns;
        self.blocks.items[self.current()].columns = value;
        self.pos = q;
        return true;
    }

    fn tryParseSpace(self: *Parser) !bool {
        if (!self.startsWith("space")) return false;
        const after = self.pos + "space".len;
        if (after < self.src.len and self.src[after] == ':') {
            var q = after + 1;
            const start = q;
            while (q < self.src.len and std.ascii.isDigit(self.src[q])) q += 1;
            if (q == start) return false;
            const width = std.fmt.parseInt(u32, self.src[start..q], 10) catch
                return error.InvalidSyntax;
            self.pos = q;
            if (width > 0) try self.addSpace(@min(width, max_span));
            return true;
        }
        if (after < self.src.len and !isIdStop(self.src[after])) return false;
        self.pos = after;
        try self.addSpace(1);
        return true;
    }

    fn addSpace(self: *Parser, width: u32) !void {
        const id = try self.arena.print("__space-{d}", .{self.nextAnon()});
        const index: u32 = @intCast(self.blocks.items.len);
        if (index >= max_blocks) return error.TooManyBlocks;
        try self.blocks.append(self.arena, .{
            .id = id,
            .label = "",
            .kind = .space,
            .span = width,
        });
        try self.attach(index);
    }

    fn tryParseClassDef(self: *Parser) !bool {
        if (!self.startsWith("classDef")) return false;
        var q = self.pos + "classDef".len;
        if (q >= self.src.len or !isHorizontalSpace(self.src[q])) return false;
        while (q < self.src.len and isHorizontalSpace(self.src[q])) q += 1;
        const id_start = q;
        while (q < self.src.len and isWordChar(self.src[q])) q += 1;
        if (q == id_start) return error.InvalidSyntax;
        const id = self.src[id_start..q];
        if (q < self.src.len and isHorizontalSpace(self.src[q])) {
            while (q < self.src.len and isHorizontalSpace(self.src[q])) q += 1;
        } else if (q < self.src.len and self.src[q] != '\n' and self.src[q] != '\r') {
            return error.InvalidSyntax;
        }
        const line_end = self.lineEnd(q);
        const css = mem.trim(u8, self.src[q..line_end], " \t\r");
        self.pos = line_end;
        try self.addClassDef(id, try parseStyleDecls(self.arena, css));
        return true;
    }

    fn addClassDef(self: *Parser, name: []const u8, style: Style) !void {
        for (self.class_defs.items) |*def| {
            if (mem.eql(u8, def.name, name)) {
                def.style = mergeStyle(def.style, style);
                return;
            }
        }
        try self.class_defs.append(self.arena, .{ .name = name, .style = style });
    }

    fn tryParseClassStmt(self: *Parser) !bool {
        if (!self.startsWith("class")) return false;
        var q = self.pos + "class".len;
        if (q >= self.src.len or !isHorizontalSpace(self.src[q])) return false;
        while (q < self.src.len and isHorizontalSpace(self.src[q])) q += 1;
        self.pos = q;
        const ids = try self.parseIdList();
        if (ids.len == 0) return error.InvalidSyntax;
        const line_end = self.lineEnd(self.pos);
        const class_name = mem.trim(u8, self.src[self.pos..line_end], " \t\r");
        self.pos = line_end;
        if (class_name.len == 0) return error.InvalidSyntax;
        for (ids) |id| {
            try self.pending_classes.append(self.arena, .{
                .id = id,
                .class_name = class_name,
            });
        }
        return true;
    }

    fn tryParseStyleStmt(self: *Parser) !bool {
        if (!self.startsWith("style")) return false;
        var q = self.pos + "style".len;
        if (q >= self.src.len or !isHorizontalSpace(self.src[q])) return false;
        while (q < self.src.len and isHorizontalSpace(self.src[q])) q += 1;
        self.pos = q;
        const ids = try self.parseIdList();
        if (ids.len == 0) return error.InvalidSyntax;
        const line_end = self.lineEnd(self.pos);
        const raw = mem.trim(u8, self.src[self.pos..line_end], " \t\r");
        self.pos = line_end;
        const style = try parseStyleDecls(self.arena, raw);
        for (ids) |id| {
            try self.pending_styles.append(self.arena, .{ .id = id, .style = style });
        }
        return true;
    }

    fn parseIdList(self: *Parser) ![]const []const u8 {
        var ids: std.ArrayList([]const u8) = .empty;
        while (self.pos < self.src.len) {
            const start = self.pos;
            while (self.pos < self.src.len and isWordChar(self.src[self.pos])) self.pos += 1;
            if (self.pos == start) break;
            try ids.append(self.arena, self.src[start..self.pos]);
            if (self.pos < self.src.len and self.src[self.pos] == ',') {
                self.pos += 1;
                self.skipHorizontal();
                continue;
            }
            break;
        }
        return ids.items;
    }

    fn parseNodeStatement(self: *Parser) !void {
        const first = try self.parseNode();
        var prev = try self.ensureLeaf(first);
        while (try self.tryParseLink()) |link| {
            var label: []const u8 = "";
            var resolved = link;
            if (link.start_link) {
                self.skipTrivia();
                if (self.byteAt(self.pos) != '"') return error.InvalidSyntax;
                label = try self.parseQuoted();
                self.skipTrivia();
                resolved = self.matchFullLink() orelse return error.InvalidSyntax;
            }
            const target = try self.parseNode();
            const target_index = try self.ensureLeaf(target);
            try self.addEdge(prev, target_index, label, resolved);
            prev = target_index;
        }
    }

    fn parseNode(self: *Parser) !ParsedNode {
        self.skipTrivia();
        const start = self.pos;
        while (self.pos < self.src.len and !isIdStop(self.src[self.pos])) self.pos += 1;
        if (self.pos == start) return error.InvalidSyntax;
        var out: ParsedNode = .{ .id = self.src[start..self.pos] };
        while (true) {
            self.skipTrivia();
            const c = self.byteAt(self.pos) orelse break;
            if (isShapeStart(self.src, self.pos)) {
                if (out.has_shape) break;
                const info = try self.parseShape();
                out.label = info.label;
                out.shape = info.shape;
                out.arrow_mask = info.arrow_mask;
                out.has_shape = true;
                continue;
            }
            if (c == ':' and !out.has_span) {
                const digit = self.byteAt(self.pos + 1) orelse break;
                if (!std.ascii.isDigit(digit)) break;
                self.pos += 1;
                const num_start = self.pos;
                while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) {
                    self.pos += 1;
                }
                const value = std.fmt.parseInt(u32, self.src[num_start..self.pos], 10) catch
                    max_span;
                out.span = @max(1, @min(value, max_span));
                out.has_span = true;
                continue;
            }
            break;
        }
        return out;
    }

    fn parseShape(self: *Parser) !ShapeInfo {
        if (self.startsWith("<[")) return self.parseArrowShape();
        const open = matchTokenAt(self.src, self.pos, &open_shapes) orelse
            return error.InvalidSyntax;
        self.pos += open.len;
        if (self.byteAt(self.pos) != '"') return error.InvalidSyntax;
        const label = try self.parseQuoted();
        const close = matchTokenAt(self.src, self.pos, &close_shapes) orelse
            return error.InvalidSyntax;
        self.pos += close.len;
        return .{
            .label = label,
            .shape = shapeFromPair(open, close),
            .arrow_mask = 0,
        };
    }

    fn parseArrowShape(self: *Parser) !ShapeInfo {
        self.pos += "<[".len;
        if (self.byteAt(self.pos) != '"') return error.InvalidSyntax;
        const label = try self.parseQuoted();
        if (!self.startsWith("]>")) return error.InvalidSyntax;
        self.pos += "]>".len;
        self.skipHorizontal();
        if (self.byteAt(self.pos) != '(') return error.InvalidSyntax;
        self.pos += 1;
        const mask = try self.parseDirections();
        return .{ .label = label, .shape = .block_arrow, .arrow_mask = mask };
    }

    fn parseDirections(self: *Parser) !u8 {
        var mask: u8 = 0;
        var count: u32 = 0;
        while (true) {
            self.skipTrivia();
            if (self.byteAt(self.pos)) |c| {
                if (c == ',') {
                    self.pos += 1;
                    continue;
                }
                if (c == ')') {
                    self.pos += 1;
                    break;
                }
            }
            const start = self.pos;
            while (self.pos < self.src.len and std.ascii.isAlphabetic(self.src[self.pos])) {
                self.pos += 1;
            }
            if (self.pos == start) return error.InvalidSyntax;
            mask |= directionBit(self.src[start..self.pos]) orelse
                return error.InvalidDirection;
            count += 1;
        }
        if (count == 0) return error.InvalidSyntax;
        return mask;
    }

    fn parseQuoted(self: *Parser) ![]const u8 {
        if (self.byteAt(self.pos) != '"') return error.InvalidSyntax;
        var q = self.pos + 1;
        if (q < self.src.len and self.src[q] == '`') {
            // Markdown label: `"` + backtick opens, backtick + `"` closes.
            const start = q + 1;
            var i = start;
            while (i + 1 < self.src.len) : (i += 1) {
                if (self.src[i] == '`' and self.src[i + 1] == '"') {
                    self.pos = i + 2;
                    return self.src[start..i];
                }
            }
            return error.InvalidSyntax;
        }
        const start = q;
        while (q < self.src.len and self.src[q] != '"') q += 1;
        if (q >= self.src.len) return error.InvalidSyntax;
        self.pos = q + 1;
        return self.src[start..q];
    }

    fn ensureLeaf(self: *Parser, node: ParsedNode) !u32 {
        if (self.by_id.get(node.id)) |index| {
            const block = &self.blocks.items[index];
            if (node.label) |label| block.label = label;
            if (node.shape != .none) block.shape = node.shape;
            if (node.arrow_mask != 0) block.arrow_mask = node.arrow_mask;
            if (node.has_span) block.span = node.span;
            return index;
        }
        const index: u32 = @intCast(self.blocks.items.len);
        if (index >= max_blocks) return error.TooManyBlocks;
        try self.blocks.append(self.arena, .{
            .id = node.id,
            .label = node.label orelse node.id,
            .kind = .leaf,
            .shape = node.shape,
            .span = node.span,
            .arrow_mask = node.arrow_mask,
        });
        try self.by_id.put(self.arena, node.id, index);
        try self.attach(index);
        return index;
    }

    fn addEdge(self: *Parser, start: u32, end: u32, label: []const u8, info: LinkInfo) !void {
        if (self.edges.items.len >= self.max_edges) return error.TooManyEdges;
        try self.edges.append(self.arena, .{
            .start = start,
            .end = end,
            .label = label,
            .start_arrow = info.start_arrow,
            .end_arrow = info.end_arrow,
            .thick = info.thick,
            .dotted = info.dotted,
        });
    }

    fn tryParseLink(self: *Parser) !?LinkInfo {
        const save = self.pos;
        self.skipTrivia();
        const found = matchLinkAt(self.src, self.pos, true) orelse {
            self.pos = save;
            return null;
        };
        self.pos = found.end;
        return found.info;
    }

    fn matchFullLink(self: *Parser) ?LinkInfo {
        const found = matchLinkAt(self.src, self.pos, false) orelse return null;
        self.pos = found.end;
        return found.info;
    }

    fn attach(self: *Parser, index: u32) !void {
        const container = self.current();
        try self.blocks.items[container].children.append(self.arena, index);
    }

    fn current(self: *const Parser) u32 {
        return self.open.items[self.open.items.len - 1];
    }

    fn nextAnon(self: *Parser) u32 {
        const value = self.next_anon;
        self.next_anon += 1;
        return value;
    }

    fn finish(self: *Parser) !Model {
        for (self.pending_classes.items) |pending| {
            if (self.by_id.get(pending.id)) |index| {
                try self.blocks.items[index].classes.append(self.arena, pending.class_name);
            }
        }
        for (self.pending_styles.items) |pending| {
            if (self.by_id.get(pending.id)) |index| {
                const block = &self.blocks.items[index];
                block.style = mergeStyle(block.style, pending.style);
            }
        }
        const blocks = try self.arena.alloc(Block, self.blocks.items.len);
        for (self.blocks.items, 0..) |*builder, i| {
            blocks[i] = .{
                .id = builder.id,
                .label = builder.label,
                .kind = builder.kind,
                .shape = builder.shape,
                .span = builder.span,
                .columns = builder.columns,
                .arrow_mask = builder.arrow_mask,
                .children = try self.arena.dupe(u32, builder.children.items),
                .classes = try self.arena.dupe([]const u8, builder.classes.items),
                .style = builder.style,
            };
        }
        return .{
            .blocks = blocks,
            .edges = try self.arena.dupe(Edge, self.edges.items),
            .class_defs = try self.arena.dupe(ClassDef, self.class_defs.items),
        };
    }

    // Lexer helpers -------------------------------------------------------------

    fn isWordChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    fn isHorizontalSpace(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\r';
    }

    fn isIdStop(c: u8) bool {
        return switch (c) {
            '(', '[', ')', '{', '}', '-', '>', '<', ':', '=' => true,
            else => std.ascii.isWhitespace(c),
        };
    }

    fn isShapeStart(src: []const u8, pos: usize) bool {
        const c = src[pos];
        if (c == '[' or c == '(' or c == '{' or c == '>') return true;
        return c == '<' and pos + 1 < src.len and src[pos + 1] == '[';
    }

    fn isLinkMarker(c: u8) bool {
        return c == 'x' or c == 'o' or c == '<';
    }

    fn directionBit(word: []const u8) ?u8 {
        if (mem.eql(u8, word, "right")) return arrow_right;
        if (mem.eql(u8, word, "left")) return arrow_left;
        if (mem.eql(u8, word, "up")) return arrow_up;
        if (mem.eql(u8, word, "down")) return arrow_down;
        if (mem.eql(u8, word, "x")) return arrow_right | arrow_left;
        if (mem.eql(u8, word, "y")) return arrow_up | arrow_down;
        return null;
    }

    fn matchTokenAt(src: []const u8, pos: usize, tokens: []const []const u8) ?[]const u8 {
        for (tokens) |token| {
            if (pos + token.len <= src.len and
                mem.eql(u8, src[pos .. pos + token.len], token))
            {
                return token;
            }
        }
        return null;
    }

    const open_shapes = [_][]const u8{
        "(((", "([", "[[", "[(", "[|", "[\\", "[/", "((", "{{", "(-", "[", "(", "{", ">",
    };

    const close_shapes = [_][]const u8{
        "(((", ")))", "]]", "}}", "])", ")]",
        "\\]", "/]",  "]>", "))", "((", "(-",
        "-)",  "(",   ")",  "}",  "]",
    };

    fn shapeFromPair(open: []const u8, close: []const u8) Shape {
        if (pairEq(open, close, "[", "]")) return .square;
        if (pairEq(open, close, "(", ")")) return .round;
        if (pairEq(open, close, "((", "))")) return .circle;
        if (pairEq(open, close, "(((", ")))")) return .double_circle;
        if (pairEq(open, close, "([", "])")) return .stadium;
        if (pairEq(open, close, "[[", "]]")) return .subroutine;
        if (pairEq(open, close, "[(", ")]")) return .cylinder;
        if (pairEq(open, close, "{", "}")) return .diamond;
        if (pairEq(open, close, "{{", "}}")) return .hexagon;
        if (pairEq(open, close, ">", "]")) return .rect_left_inv_arrow;
        if (pairEq(open, close, "[/", "/]")) return .lean_right;
        if (pairEq(open, close, "[\\", "\\]")) return .lean_left;
        if (pairEq(open, close, "[/", "\\]")) return .trapezoid;
        if (pairEq(open, close, "[\\", "/]")) return .inv_trapezoid;
        return .none;
    }

    fn pairEq(open: []const u8, close: []const u8, o: []const u8, c: []const u8) bool {
        return mem.eql(u8, open, o) and mem.eql(u8, close, c);
    }

    fn matchLinkAt(src: []const u8, start: usize, allow_start: bool) ?LinkMatch {
        const cand = linkCandidates(src, start);
        if (cand.full_end > 0) {
            return .{
                .end = cand.full_end,
                .info = makeLinkInfo(src[start..cand.full_end]),
            };
        }
        if (allow_start and cand.start_end > 0) {
            return .{ .end = cand.start_end, .info = .{ .start_link = true } };
        }
        return null;
    }

    fn linkCandidates(src: []const u8, start: usize) LinkCandidates {
        var q = start;
        var marker: u8 = 0;
        if (q < src.len and isLinkMarker(src[q])) {
            marker = src[q];
            q += 1;
        }
        var out: LinkCandidates = .{};
        if (q >= src.len) return out;
        const c = src[q];
        if (c == '-' or c == '.') {
            out.full_end = @max(dashLinkEnd(src, q), dotLinkEnd(src, q));
            if (q + 1 < src.len and src[q] == '-' and
                (src[q + 1] == '-' or src[q + 1] == '.'))
            {
                out.start_end = q + 2;
            }
        } else if (c == '=') {
            const eq = equalsLinkEnd(src, q);
            out.full_end = eq.full;
            out.start_end = eq.partial;
        } else if (c == '~' and marker == 0) {
            var r = q;
            while (r < src.len and src[r] == '~') r += 1;
            if (r - q >= 3) out.full_end = r;
        }
        return out;
    }

    fn dashLinkEnd(src: []const u8, q: usize) usize {
        var r = q;
        while (r < src.len and src[r] == '-') r += 1;
        const dashes = r - q;
        if (dashes < 2) return 0;
        if (r < src.len and (src[r] == 'x' or src[r] == 'o' or src[r] == '>')) return r + 1;
        if (dashes >= 3) return r;
        return 0;
    }

    fn dotLinkEnd(src: []const u8, q: usize) usize {
        var i = q;
        if (src[i] == '-') {
            if (i + 1 >= src.len or src[i + 1] != '.') return 0;
            i += 1;
        }
        if (i >= src.len or src[i] != '.') return 0;
        while (i < src.len and src[i] == '.') i += 1;
        if (i >= src.len or src[i] != '-') return 0;
        i += 1;
        if (i < src.len and (src[i] == 'x' or src[i] == 'o' or src[i] == '>')) i += 1;
        return i;
    }

    const EqualsEnd = struct { full: usize = 0, partial: usize = 0 };

    fn equalsLinkEnd(src: []const u8, q: usize) EqualsEnd {
        var r = q;
        while (r < src.len and src[r] == '=') r += 1;
        const equals = r - q;
        if (equals < 2) return .{};
        if (r < src.len and (src[r] == 'x' or src[r] == 'o' or src[r] == '>')) {
            return .{ .full = r + 1 };
        }
        if (equals >= 3) return .{ .full = r };
        return .{ .partial = q + 2 };
    }

    fn makeLinkInfo(link: []const u8) LinkInfo {
        const trimmed = mem.trim(u8, link, " \t\r\n");
        if (trimmed.len == 0) return .{};
        return .{
            .start_arrow = startArrowKind(trimmed[0]),
            .end_arrow = endArrowKind(trimmed[trimmed.len - 1]),
            .thick = mem.find(u8, trimmed, "==") != null,
            .dotted = mem.find(u8, trimmed, ".-") != null,
        };
    }

    fn startArrowKind(c: u8) ArrowKind {
        return switch (c) {
            'x' => .cross,
            'o' => .circle,
            '<' => .point,
            else => .none,
        };
    }

    fn endArrowKind(c: u8) ArrowKind {
        return switch (c) {
            'x' => .cross,
            'o' => .circle,
            '>' => .point,
            else => .none,
        };
    }

    // Style parsing -------------------------------------------------------------

    fn mergeStyle(base: Style, over: Style) Style {
        var out = base;
        if (over.fill != .unset) out.fill = over.fill;
        if (over.stroke != .unset) out.stroke = over.stroke;
        if (over.text_color != .unset) out.text_color = over.text_color;
        if (over.stroke_width) |width| out.stroke_width = width;
        if (over.dash) |dash| out.dash = dash;
        return out;
    }

    fn parseStyleDecls(arena: Allocator, raw: []const u8) !Style {
        var style: Style = .empty;
        var rest = raw;
        while (rest.len > 0) {
            const end = mem.findAny(u8, rest, ",;") orelse rest.len;
            const chunk = mem.trim(u8, rest[0..end], " \t\r\n");
            rest = if (end < rest.len) rest[end + 1 ..] else "";
            if (chunk.len == 0) continue;
            const colon = mem.findScalar(u8, chunk, ':') orelse continue;
            const key = mem.trim(u8, chunk[0..colon], " \t");
            const value = mem.trim(u8, chunk[colon + 1 ..], " \t");
            if (key.len == 0 or value.len == 0) continue;
            if (std.ascii.eqlIgnoreCase(key, "fill")) {
                if (parseStyleValue(value)) |parsed| style.fill = parsed;
            } else if (std.ascii.eqlIgnoreCase(key, "stroke")) {
                if (parseStyleValue(value)) |parsed| style.stroke = parsed;
            } else if (std.ascii.eqlIgnoreCase(key, "color")) {
                if (parseStyleValue(value)) |parsed| style.text_color = parsed;
            } else if (std.ascii.eqlIgnoreCase(key, "stroke-width")) {
                if (parseLength(value)) |width| style.stroke_width = width;
            } else if (std.ascii.eqlIgnoreCase(key, "stroke-dasharray")) {
                if (try parseDash(arena, value)) |dash| style.dash = dash;
            }
        }
        return style;
    }

    fn parseStyleValue(value: []const u8) ?StyleValue {
        if (std.ascii.eqlIgnoreCase(value, "none")) return .none;
        if (parseColor(value)) |color| return .{ .color = color };
        return null;
    }

    fn parseColor(raw: []const u8) ?scene.Color {
        const value = mem.trim(u8, raw, " \t\r\n");
        if (value.len == 0 or value[0] != '#') return null;
        if (value.len == 4) {
            const r = hexDigit(value[1]) orelse return null;
            const g = hexDigit(value[2]) orelse return null;
            const b = hexDigit(value[3]) orelse return null;
            return .{ .r = r * 17, .g = g * 17, .b = b * 17, .a = 1.0 };
        }
        if (value.len == 7) {
            const r = hexPair(value[1], value[2]) orelse return null;
            const g = hexPair(value[3], value[4]) orelse return null;
            const b = hexPair(value[5], value[6]) orelse return null;
            return .{ .r = r, .g = g, .b = b, .a = 1.0 };
        }
        return null;
    }

    fn hexDigit(c: u8) ?u8 {
        return switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => null,
        };
    }

    fn hexPair(high: u8, low: u8) ?u8 {
        const h = hexDigit(high) orelse return null;
        const l = hexDigit(low) orelse return null;
        return h * 16 + l;
    }

    fn parseLength(raw: []const u8) ?f32 {
        var value = mem.trim(u8, raw, " \t\r\n");
        if (value.len >= 2 and std.ascii.eqlIgnoreCase(value[value.len - 2 ..], "px")) {
            value = mem.trim(u8, value[0 .. value.len - 2], " \t");
        }
        const number = std.fmt.parseFloat(f32, value) catch return null;
        if (!math.isFinite(number) or number < 0) return null;
        return number;
    }

    fn parseDash(arena: Allocator, raw: []const u8) !?[]const f32 {
        if (std.ascii.eqlIgnoreCase(mem.trim(u8, raw, " \t"), "none")) return &.{};
        var values: std.ArrayList(f32) = .empty;
        var rest = raw;
        while (rest.len > 0) {
            const end = mem.findAny(u8, rest, " ,\t") orelse rest.len;
            const token = rest[0..end];
            rest = if (end < rest.len) rest[end + 1 ..] else "";
            if (token.len == 0) continue;
            const number = std.fmt.parseFloat(f32, token) catch continue;
            if (!math.isFinite(number) or number < 0) continue;
            try values.append(arena, number);
        }
        if (values.items.len == 0) return null;
        return values.items;
    }

    fn startsWith(self: *const Parser, prefix: []const u8) bool {
        return self.startsWithAt(self.pos, prefix);
    }

    fn startsWithAt(self: *const Parser, pos: usize, prefix: []const u8) bool {
        return pos + prefix.len <= self.src.len and
            mem.eql(u8, self.src[pos .. pos + prefix.len], prefix);
    }

    fn byteAt(self: *const Parser, pos: usize) ?u8 {
        return if (pos < self.src.len) self.src[pos] else null;
    }

    fn boundaryAt(self: *const Parser, pos: usize) bool {
        return pos >= self.src.len or !isWordChar(self.src[pos]);
    }

    fn consumeKeyword(self: *Parser, word: []const u8) bool {
        if (!self.startsWith(word)) return false;
        if (!self.boundaryAt(self.pos + word.len)) return false;
        self.pos += word.len;
        return true;
    }

    fn lineEnd(self: *const Parser, from: usize) usize {
        return mem.findScalarPos(u8, self.src, from, '\n') orelse self.src.len;
    }

    fn skipHorizontal(self: *Parser) void {
        while (self.pos < self.src.len and isHorizontalSpace(self.src[self.pos])) self.pos += 1;
    }

    fn skipTrivia(self: *Parser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (std.ascii.isWhitespace(c)) {
                self.pos += 1;
                continue;
            }
            if (c == '%' and self.pos + 1 < self.src.len and
                self.src[self.pos + 1] == '%' and self.atLineStart())
            {
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
                continue;
            }
            break;
        }
    }

    fn atLineStart(self: *const Parser) bool {
        var i = self.pos;
        while (i > 0 and self.src[i - 1] != '\n') : (i -= 1) {
            const c = self.src[i - 1];
            if (c != ' ' and c != '\t' and c != '\r') return false;
        }
        return true;
    }
}; // end Parser

/// Parses preprocessed block text into an arena-owned `Model`.
pub fn parse(arena: Allocator, text: []const u8) !Model {
    return Parser.run(arena, text, default_max_edges);
}

fn parseWithLimit(arena: Allocator, text: []const u8, max_edges: usize) !Model {
    return Parser.run(arena, text, max_edges);
}

// Layout --------------------------------------------------------------------

const Size = struct {
    w: f32,
    h: f32,
    dy: f32 = 0,
};

const ResolvedStyle = struct {
    fill: ?scene.Color,
    stroke: ?scene.Color,
    text_color: scene.Color,
    stroke_width: f32,
    dash: []const f32,
};

const View = struct {
    kind: Kind = .leaf,
    shape: Shape = .none,
    arrow_mask: u8 = 0,
    span: u32 = 1,
    cols: u32 = 0,
    rows: u32 = 0,
    col: u32 = 0,
    row: u32 = 0,
    nw: f32 = 0,
    nh: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    bw: f32 = 0,
    bh: f32 = 0,
    inset: f32 = 0,
    head: f32 = 0,
    lines: []const []const u8 = &.{},
    line_w: f32 = 0,
    line_h: f32 = 0,
    line_height: f32 = 0,
    text_dy: f32 = 0,
    style: ResolvedStyle = .{
        .fill = null,
        .stroke = null,
        .text_color = .{ .r = 0, .g = 0, .b = 0, .a = 1.0 },
        .stroke_width = 1,
        .dash = &.{},
    },
    heights: []const f32 = &.{},
};

const Grid = struct {
    cols: u32 = 0,
    rows: u32 = 0,
};

const LabelLayout = struct {
    lines: []const []const u8 = &.{},
    width: f32 = 0,
    height: f32 = 0,
};

/// Parses and lays out a block diagram: `parse` then `layout`.
pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parseWithLimit(arena, text, opts.limits.max_edges);
    return layout(arena, model, opts);
}

/// Lays out a parsed block model into an allocator-free `scene.Scene`.
pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    if (model.blocks.len == 0) return error.InvalidModel;
    if (model.edges.len > opts.limits.max_edges) return error.TooManyEdges;
    const th = opts.theme;
    const views = try buildViews(arena, model, opts);
    try measureViews(arena, views, model.blocks);
    arrangeViews(views, model.blocks);
    const obstacle_check = model.edges.len <= obstacle_budget / views.len;
    const routes = try buildRoutes(arena, model, views, opts, obstacle_check);
    const pad = @max(th.diagram_padding, 8);
    const bounds = computeBounds(views, routes);
    const origin_x = if (bounds.empty) pad else pad - bounds.min_x;
    const origin_y = if (bounds.empty) pad else pad - bounds.min_y;
    const content_w: f32 = if (bounds.empty) 0 else bounds.max_x - bounds.min_x;
    const content_h: f32 = if (bounds.empty) 0 else bounds.max_y - bounds.min_y;
    const width = @max(content_w + 2 * pad, 1);
    const height = @max(content_h + 2 * pad, 1);
    if (!math.isFinite(width) or !math.isFinite(height)) return error.InvalidGeometry;
    return emitScene(arena, views, routes, opts, origin_x, origin_y, width, height);
}

fn clampSpan(span: u32) u32 {
    return @max(1, @min(span, max_span));
}

fn resolveStyle(
    block: *const Block,
    class_defs: []const ClassDef,
    th: theme_mod.Theme,
) ResolvedStyle {
    var style: Style = .empty;
    for (block.classes) |name| {
        for (class_defs) |def| {
            if (mem.eql(u8, def.name, name)) {
                style = Parser.mergeStyle(style, def.style);
                break;
            }
        }
    }
    style = Parser.mergeStyle(style, block.style);
    const default_fill: ?scene.Color = switch (block.kind) {
        .leaf => th.primary_color,
        .composite => th.secondary_color,
        .space => null,
    };
    const default_stroke: ?scene.Color = switch (block.kind) {
        .leaf => th.primary_border,
        .composite => th.secondary_border,
        .space => null,
    };
    return .{
        .fill = applyStyleValue(style.fill, default_fill),
        .stroke = applyStyleValue(style.stroke, default_stroke),
        .text_color = switch (style.text_color) {
            .color => |c| c,
            else => th.primary_text,
        },
        .stroke_width = style.stroke_width orelse th.stroke_width,
        .dash = style.dash orelse &.{},
    };
}

fn applyStyleValue(value: StyleValue, default: ?scene.Color) ?scene.Color {
    return switch (value) {
        .unset => default,
        .none => null,
        .color => |c| c,
    };
}

fn buildViews(arena: Allocator, model: Model, opts: Options) ![]View {
    const th = opts.theme;
    const font_size = th.font_size;
    const line_height = font_size * th.label_line_height;
    const views = try arena.alloc(View, model.blocks.len);
    for (model.blocks, 0..) |*block, i| {
        var view: View = .{
            .kind = block.kind,
            .shape = block.shape,
            .arrow_mask = block.arrow_mask,
            .span = clampSpan(block.span),
            .style = resolveStyle(block, model.class_defs, th),
        };
        if (block.kind != .space and block.label.len > 0) {
            const measured = try measureLabel(
                arena,
                opts.measurer,
                block.label,
                font_size,
                line_height,
            );
            view.lines = measured.lines;
            view.line_w = measured.width;
            view.line_h = measured.height;
            view.line_height = line_height;
        }
        views[i] = view;
    }
    return views;
}

/// Bottom-up pass: parents always precede their children in the flat model, so
/// walking the views backwards measures every child before its container.
fn measureViews(arena: Allocator, views: []View, blocks: []const Block) !void {
    var i = views.len;
    while (i > 0) {
        i -= 1;
        if (views[i].kind == .composite) {
            try measureComposite(arena, views, blocks, i);
        } else if (views[i].kind == .leaf) {
            measureLeaf(&views[i]);
        }
    }
}

fn measureLeaf(view: *View) void {
    if (view.shape == .block_arrow) {
        const size = arrowSize(view.arrow_mask, view.line_w, view.line_h);
        view.nw = size.w;
        view.nh = size.h;
        return;
    }
    const size = shapeSize(view.shape, view.line_w, view.line_h);
    view.nw = size.w;
    view.nh = size.h;
    view.text_dy = size.dy;
}

fn measureComposite(
    arena: Allocator,
    views: []View,
    blocks: []const Block,
    index: usize,
) !void {
    const view = &views[index];
    const children = blocks[index].children;
    const is_root = index == 0;
    view.inset = if (is_root) 0 else container_inset;
    view.head = if (!is_root and view.lines.len > 0)
        view.line_h + composite_title_gap
    else
        0;
    if (children.len == 0) {
        view.cols = 0;
        view.rows = 0;
        view.nw = if (is_root) 0 else @max(2 * view.inset, view.line_w + 2 * view.inset);
        view.nh = if (is_root) 0 else 2 * view.inset + view.head;
        return;
    }
    const grid = placeChildren(views, &blocks[index], children);
    view.cols = grid.cols;
    view.rows = grid.rows;
    const heights = try arena.alloc(f32, grid.rows);
    @memset(heights, 0);
    var col_w: f32 = 0;
    for (children) |child_index| {
        const child = &views[child_index];
        const span_f: f32 = @floatFromInt(child.span);
        const per_col = (child.nw - cell_gap * (span_f - 1)) / span_f;
        if (per_col > col_w) col_w = per_col;
        if (child.nh > heights[child.row]) heights[child.row] = child.nh;
    }
    if (col_w < 0) col_w = 0;
    const cols_f: f32 = @floatFromInt(grid.cols);
    const rows_f: f32 = @floatFromInt(grid.rows);
    const content_w = if (grid.cols > 0)
        cols_f * col_w + (cols_f - 1) * cell_gap
    else
        0;
    const content_h = if (grid.rows > 0)
        sumF32(heights) + (rows_f - 1) * cell_gap
    else
        0;
    view.heights = heights;
    if (is_root) {
        view.nw = content_w;
        view.nh = content_h;
    } else {
        view.nw = @max(content_w, view.line_w) + 2 * view.inset;
        view.nh = content_h + 2 * view.inset + view.head;
    }
}

fn sumF32(values: []const f32) f32 {
    var total: f32 = 0;
    for (values) |value| total += value;
    return total;
}

fn placeChildren(views: []View, block: *const Block, children: []const u32) Grid {
    var grid: Grid = .{};
    if (children.len == 0) return grid;
    var position: u32 = 0;
    if (block.columns == 0) {
        for (children) |child_index| {
            const child = &views[child_index];
            const span = clampSpan(child.span);
            child.span = span;
            child.col = position;
            child.row = 0;
            position += span;
            if (position > grid.cols) grid.cols = position;
        }
        grid.rows = 1;
        return grid;
    }
    for (children) |child_index| {
        const child = &views[child_index];
        child.col = position % block.columns;
        child.row = position / block.columns;
        const remaining = block.columns - child.col;
        const span = @min(clampSpan(child.span), remaining);
        child.span = span;
        position += span;
        if (child.col + span > grid.cols) grid.cols = child.col + span;
        if (child.row + 1 > grid.rows) grid.rows = child.row + 1;
    }
    return grid;
}

fn shapeSize(shape: Shape, tw: f32, th: f32) Size {
    const inner_w = tw + 2 * node_pad_x;
    const inner_h = th + 2 * node_pad_y;
    const box: Size = .{
        .w = @max(inner_w, min_node_width),
        .h = @max(inner_h, min_node_height),
    };
    return switch (shape) {
        .circle => blk: {
            const d = @max(@sqrt(tw * tw + th * th) + 16, 44);
            break :blk .{ .w = d, .h = d };
        },
        .double_circle => blk: {
            const d = @max(@sqrt(tw * tw + th * th) + 26, 54);
            break :blk .{ .w = d, .h = d };
        },
        .diamond => blk: {
            const a = tw + 16;
            const b = th + 8;
            break :blk .{ .w = a + 1.6 * b, .h = a / 1.6 + b };
        },
        .hexagon => blk: {
            const h = box.h;
            break :blk .{ .w = @max(inner_w + h / 2, min_node_width), .h = h };
        },
        .stadium => .{
            .w = @max(tw + box.h * 0.5 + 2 * node_pad_x - 8, 56),
            .h = box.h,
        },
        .subroutine => .{ .w = @max(inner_w + 16, min_node_width), .h = box.h },
        .cylinder => blk: {
            const w = @max(inner_w, 56);
            const ry = math.clamp(w / 14, 6, 12);
            break :blk .{
                .w = w,
                .h = th + 2 * node_pad_y + 2 * ry,
                .dy = ry / 2,
            };
        },
        .rect_left_inv_arrow => .{
            .w = @max(inner_w + box.h / 4, min_node_width),
            .h = box.h,
        },
        .lean_right, .lean_left, .trapezoid, .inv_trapezoid => .{
            .w = @max(inner_w + box.h / 2, min_node_width),
            .h = box.h,
        },
        else => box,
    };
}

const ArrowAxis = enum { x, y, both };

fn arrowAxis(mask: u8) ArrowAxis {
    if (mask != 0 and (mask & (arrow_up | arrow_down)) == 0) return .x;
    if (mask != 0 and (mask & (arrow_right | arrow_left)) == 0) return .y;
    return .both;
}

fn arrowSize(mask: u8, tw: f32, th: f32) Size {
    switch (arrowAxis(mask)) {
        .x => {
            const h = @max(th + 10, 14) + 2 * arrow_overhang;
            const depth = @min(h / 2, arrow_max_depth);
            const heads: f32 = if ((mask & arrow_right) != 0 and
                (mask & arrow_left) != 0) 2 else 1;
            return .{ .w = @max(tw + 16, 16) + depth * heads, .h = h };
        },
        .y => {
            const w = @max(tw + 16, 14) + 2 * arrow_overhang;
            const depth = @min(w / 2, arrow_max_depth);
            const heads: f32 = if ((mask & arrow_up) != 0 and
                (mask & arrow_down) != 0) 2 else 1;
            return .{ .w = w, .h = @max(th + 10, 16) + depth * heads };
        },
        .both => {
            const left: f32 = if ((mask & arrow_left) != 0) 1 else 0;
            const right: f32 = if ((mask & arrow_right) != 0) 1 else 0;
            const up: f32 = if ((mask & arrow_up) != 0) 1 else 0;
            const down: f32 = if ((mask & arrow_down) != 0) 1 else 0;
            return .{
                .w = @max(tw + 16, 24) + arrow_nub * (left + right),
                .h = @max(th + 10, 24) + arrow_nub * (up + down),
            };
        },
    }
}

fn isFixedShape(shape: Shape) bool {
    return shape == .circle or shape == .double_circle or shape == .diamond;
}

/// Top-down pass: assign every child its cell inside the parent's content box.
fn arrangeViews(views: []View, blocks: []const Block) void {
    if (views.len == 0) return;
    const root = &views[0];
    root.w = root.nw;
    root.h = root.nh;
    root.x = root.w / 2;
    root.y = root.h / 2;
    applyDrawnSize(root);
    for (views, 0..) |*view, index| {
        if (view.kind != .composite or view.cols == 0) continue;
        arrangeChildren(views, view, blocks[index].children);
    }
}

fn arrangeChildren(views: []View, parent: *const View, children: []const u32) void {
    const content_w = parent.w - 2 * parent.inset;
    const content_h = parent.h - 2 * parent.inset - parent.head;
    const cols_f: f32 = @floatFromInt(parent.cols);
    const rows_f: f32 = @floatFromInt(parent.rows);
    const col_w = if (parent.cols > 0)
        @max((content_w - (cols_f - 1) * cell_gap) / cols_f, 0)
    else
        0;
    var needed: f32 = 0;
    for (parent.heights) |height| needed += height;
    if (parent.rows > 0) needed += (rows_f - 1) * cell_gap;
    const scale: f32 = if (needed > 0) content_h / needed else 0;
    const share: f32 = if (needed <= 0 and parent.rows > 0) content_h / rows_f else 0;
    const left = parent.x - parent.w / 2 + parent.inset;
    const top = parent.y - parent.h / 2 + parent.inset + parent.head;
    var row_top = top;
    var current_row: u32 = 0;
    for (children) |child_index| {
        const child = &views[child_index];
        while (current_row < child.row) : (current_row += 1) {
            row_top += parent.heights[current_row] * scale + share + cell_gap;
        }
        const span_f: f32 = @floatFromInt(child.span);
        child.w = @max(col_w * span_f + (span_f - 1) * cell_gap, 0);
        child.h = @max(parent.heights[child.row] * scale + share, 0);
        child.x = left + @as(f32, @floatFromInt(child.col)) * (col_w + cell_gap) + child.w / 2;
        child.y = row_top + child.h / 2;
        applyDrawnSize(child);
    }
}

fn applyDrawnSize(view: *View) void {
    switch (view.kind) {
        .space => {
            view.bw = 0;
            view.bh = 0;
        },
        .composite => {
            view.bw = view.w;
            view.bh = view.h;
        },
        .leaf => {
            if (view.shape == .block_arrow) {
                view.bw = if (view.span > 1) view.w else view.nw;
                view.bh = view.nh;
            } else if (isFixedShape(view.shape)) {
                view.bw = view.nw;
                view.bh = view.nh;
            } else {
                view.bw = view.w;
                view.bh = view.h;
            }
        },
    }
}

// Labels --------------------------------------------------------------------

/// Decodes the HTML-ish bits Mermaid labels may carry (`<br>`, `&nbsp;` and
/// the five XML entities, plus numeric references). Plain labels borrow `raw`.
fn decodeLabel(arena: Allocator, raw: []const u8) ![]const u8 {
    if (mem.findAny(u8, raw, "&<") == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '<') {
            if (matchBrTag(raw, i)) |end| {
                try out.append(arena, '\n');
                i = end;
                continue;
            }
        } else if (raw[i] == '&') {
            if (try appendEntity(arena, &out, raw, i)) |end| {
                i = end;
                continue;
            }
        }
        try out.append(arena, raw[i]);
        i += 1;
    }
    return out.items;
}

fn matchBrTag(raw: []const u8, start: usize) ?usize {
    if (start + 3 > raw.len) return null;
    if (!std.ascii.eqlIgnoreCase(raw[start .. start + 3], "<br")) return null;
    var q = start + 3;
    const limit = @min(raw.len, start + 8);
    while (q < limit and (raw[q] == ' ' or raw[q] == '/')) q += 1;
    if (q < raw.len and raw[q] == '>') return q + 1;
    return null;
}

fn appendEntity(
    arena: Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
    start: usize,
) !?usize {
    const semi = mem.findScalarPos(u8, raw, start + 1, ';') orelse return null;
    if (semi == start + 1 or semi - start > 12) return null;
    const name = raw[start + 1 .. semi];
    if (mem.eql(u8, name, "nbsp")) {
        try out.append(arena, ' ');
        return semi + 1;
    }
    if (mem.eql(u8, name, "amp")) {
        try out.append(arena, '&');
        return semi + 1;
    }
    if (mem.eql(u8, name, "lt")) {
        try out.append(arena, '<');
        return semi + 1;
    }
    if (mem.eql(u8, name, "gt")) {
        try out.append(arena, '>');
        return semi + 1;
    }
    if (mem.eql(u8, name, "quot")) {
        try out.append(arena, '"');
        return semi + 1;
    }
    if (mem.eql(u8, name, "apos")) {
        try out.append(arena, '\'');
        return semi + 1;
    }
    if (name[0] != '#') return null;
    const cp = decodeNumericEntity(name[1..]) orelse return null;
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &buf) catch return null;
    try out.appendSlice(arena, buf[0..len]);
    return semi + 1;
}

fn decodeNumericEntity(raw: []const u8) ?u21 {
    if (raw.len == 0) return null;
    if (raw[0] == 'x' or raw[0] == 'X') {
        if (raw.len < 2 or raw.len > 7) return null;
        const value = std.fmt.parseInt(u21, raw[1..], 16) catch return null;
        return if (std.unicode.utf8ValidCodepoint(value)) value else null;
    }
    if (raw.len > 8) return null;
    const value = std.fmt.parseInt(u21, raw, 10) catch return null;
    return if (std.unicode.utf8ValidCodepoint(value)) value else null;
}

fn measureLabel(
    arena: Allocator,
    measurer: TextMeasurer,
    raw: []const u8,
    font_size: f32,
    line_height: f32,
) !LabelLayout {
    const decoded = try decodeLabel(arena, raw);
    const trimmed = mem.trim(u8, decoded, " \t\r\n");
    if (trimmed.len == 0) return .{};
    var count: usize = 1;
    for (trimmed) |c| {
        if (c == '\n') count += 1;
    }
    const lines = try arena.alloc([]const u8, count);
    var index: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= trimmed.len) : (i += 1) {
        if (i == trimmed.len or trimmed[i] == '\n') {
            lines[index] = mem.trim(u8, trimmed[start..i], " \t\r");
            index += 1;
            start = i + 1;
        }
    }
    var width: f32 = 0;
    for (lines) |line| {
        if (line.len == 0) continue;
        const measured = measurer.width(line, font_size, .{});
        const safe: f32 = if (math.isFinite(measured) and measured > 0) measured else 0;
        if (safe > width) width = safe;
    }
    return .{
        .lines = lines,
        .width = width,
        .height = @as(f32, @floatFromInt(count)) * line_height,
    };
}

// Edge routing --------------------------------------------------------------

const CandRoute = struct {
    points: [4]scene.Point = undefined,
    n: u8 = 0,
};

const Route = struct {
    valid: bool = false,
    loop: bool = false,
    points: [4]scene.Point = undefined,
    n_points: u8 = 0,
    loop_c1: scene.Point = .{ .x = 0, .y = 0 },
    loop_c2: scene.Point = .{ .x = 0, .y = 0 },
    label_lines: []const []const u8 = &.{},
    label_w: f32 = 0,
    label_h: f32 = 0,
    label_line_height: f32 = 0,
    label_pos: scene.Point = .{ .x = 0, .y = 0 },
    start_arrow: ArrowKind = .none,
    end_arrow: ArrowKind = .none,
    thick: bool = false,
    dotted: bool = false,
};

fn buildRoutes(
    arena: Allocator,
    model: Model,
    views: []const View,
    opts: Options,
    obstacles: bool,
) ![]Route {
    const routes = try arena.alloc(Route, model.edges.len);
    for (model.edges, 0..) |edge, i| {
        routes[i] = try buildRoute(arena, edge, views, opts, obstacles);
    }
    return routes;
}

fn buildRoute(
    arena: Allocator,
    edge: Edge,
    views: []const View,
    opts: Options,
    obstacles: bool,
) !Route {
    var route: Route = .{
        .start_arrow = edge.start_arrow,
        .end_arrow = edge.end_arrow,
        .thick = edge.thick,
        .dotted = edge.dotted,
    };
    const start = &views[edge.start];
    const end = &views[edge.end];
    if (start.kind == .space or end.kind == .space) return route;
    route.valid = true;
    const th = opts.theme;
    const edge_font = @max(th.font_size * edge_font_scale, edge_font_min);
    const line_height = edge_font * edge_line_factor;
    const measured = try measureLabel(
        arena,
        opts.measurer,
        edge.label,
        edge_font,
        line_height,
    );
    route.label_lines = measured.lines;
    route.label_w = measured.width;
    route.label_h = measured.height;
    route.label_line_height = line_height;
    if (edge.start == edge.end) {
        buildLoop(start, &route);
        return route;
    }
    const chosen = chooseRoute(views, edge.start, edge.end, start, end, obstacles);
    route.points = chosen.points;
    route.n_points = chosen.n;
    route.label_pos = polyLabelPos(chosen);
    return route;
}

fn chooseRoute(
    views: []const View,
    start_index: u32,
    end_index: u32,
    start: *const View,
    end: *const View,
    obstacles: bool,
) CandRoute {
    const direct = directRoute(start, end);
    const cand_h = candidateRoute(start, end, true);
    const cand_v = candidateRoute(start, end, false);
    var elbow = if (preferHorizontal(start, end)) cand_h else cand_v;
    if (!obstacles) return direct orelse elbow;
    var elbow_hits = routeHits(views, start_index, end_index, elbow);
    const hits_h = routeHits(views, start_index, end_index, cand_h);
    const hits_v = routeHits(views, start_index, end_index, cand_v);
    if (hits_h < elbow_hits) {
        elbow = cand_h;
        elbow_hits = hits_h;
    }
    if (hits_v < elbow_hits) {
        elbow = cand_v;
        elbow_hits = hits_v;
    }
    if (direct) |route| {
        if (routeHits(views, start_index, end_index, route) <= elbow_hits) return route;
    }
    return elbow;
}

/// A straight vertical line when the blocks are stacked with overlapping
/// horizontal extent, or a straight horizontal line when side by side with
/// overlapping vertical extent. Returns null when an elbow is needed.
fn directRoute(start: *const View, end: *const View) ?CandRoute {
    const x1 = @max(start.x - start.bw / 2, end.x - end.bw / 2);
    const x2 = @min(start.x + start.bw / 2, end.x + end.bw / 2);
    const y1 = @max(start.y - start.bh / 2, end.y - end.bh / 2);
    const y2 = @min(start.y + start.bh / 2, end.y + end.bh / 2);
    const overlap_x = x2 - x1 > 0.5;
    const overlap_y = y2 - y1 > 0.5;
    var out: CandRoute = .{};
    if (overlap_x and !overlap_y) {
        const x = (x1 + x2) / 2;
        const dir: f32 = if (end.y >= start.y) 1 else -1;
        out.points[0] = .{ .x = x, .y = start.y + dir * start.bh / 2 };
        out.points[1] = .{ .x = x, .y = end.y - dir * end.bh / 2 };
        out.n = 2;
        return out;
    }
    if (overlap_y and !overlap_x) {
        const y = (y1 + y2) / 2;
        const dir: f32 = if (end.x >= start.x) 1 else -1;
        out.points[0] = .{ .x = start.x + dir * start.bw / 2, .y = y };
        out.points[1] = .{ .x = end.x - dir * end.bw / 2, .y = y };
        out.n = 2;
        return out;
    }
    return null;
}

/// Two blocks stacked in the same column read best joined top-to-bottom; two
/// side by side read best joined across. Only when neither projection overlaps
/// does the dominant axis between centers decide.
fn preferHorizontal(start: *const View, end: *const View) bool {
    const overlap_x = rangesOverlap(
        start.x - start.bw / 2,
        start.x + start.bw / 2,
        end.x - end.bw / 2,
        end.x + end.bw / 2,
    );
    const overlap_y = rangesOverlap(
        start.y - start.bh / 2,
        start.y + start.bh / 2,
        end.y - end.bh / 2,
        end.y + end.bh / 2,
    );
    if (overlap_x and !overlap_y) return false;
    if (overlap_y and !overlap_x) return true;
    return @abs(end.x - start.x) >= @abs(end.y - start.y);
}

fn rangesOverlap(a0: f32, a1: f32, b0: f32, b1: f32) bool {
    return a1 > b0 and b1 > a0;
}

fn buildLoop(view: *const View, route: *Route) void {
    route.loop = true;
    const half_w = view.bw / 2;
    const half_h = view.bh / 2;
    const p0: scene.Point = .{ .x = view.x + half_w * 0.5, .y = view.y - half_h };
    const p1: scene.Point = .{ .x = view.x + half_w, .y = view.y - half_h * 0.5 };
    route.points[0] = p0;
    route.points[1] = p1;
    route.loop_c1 = .{ .x = p0.x, .y = p0.y - 28 };
    route.loop_c2 = .{ .x = p1.x + 28, .y = p1.y };
    route.label_pos = .{
        .x = p1.x + 16 + route.label_w / 2,
        .y = p1.y - 12 - route.label_h / 2,
    };
}

fn candidateRoute(start: *const View, end: *const View, horizontal: bool) CandRoute {
    var out: CandRoute = .{};
    if (horizontal) {
        const dir: f32 = if (end.x >= start.x) 1 else -1;
        const p0: scene.Point = .{ .x = start.x + dir * start.bw / 2, .y = start.y };
        const p1: scene.Point = .{ .x = end.x - dir * end.bw / 2, .y = end.y };
        out.points[0] = p0;
        if (@abs(p1.y - p0.y) < 0.5) {
            out.points[1] = p1;
            out.n = 2;
            return out;
        }
        const mid_x = (p0.x + p1.x) / 2;
        out.points[1] = .{ .x = mid_x, .y = p0.y };
        out.points[2] = .{ .x = mid_x, .y = p1.y };
        out.points[3] = p1;
        out.n = 4;
        return out;
    }
    const dir: f32 = if (end.y >= start.y) 1 else -1;
    const p0: scene.Point = .{ .x = start.x, .y = start.y + dir * start.bh / 2 };
    const p1: scene.Point = .{ .x = end.x, .y = end.y - dir * end.bh / 2 };
    out.points[0] = p0;
    if (@abs(p1.x - p0.x) < 0.5) {
        out.points[1] = p1;
        out.n = 2;
        return out;
    }
    const mid_y = (p0.y + p1.y) / 2;
    out.points[1] = .{ .x = p0.x, .y = mid_y };
    out.points[2] = .{ .x = p1.x, .y = mid_y };
    out.points[3] = p1;
    out.n = 4;
    return out;
}

fn routeHits(views: []const View, start_index: u32, end_index: u32, cand: CandRoute) u32 {
    var count: u32 = 0;
    for (views[1..], 1..) |view, index| {
        if (index == start_index or index == end_index) continue;
        if (view.kind != .leaf or view.bw <= 0 or view.bh <= 0) continue;
        var i: usize = 0;
        while (i + 1 < cand.n) : (i += 1) {
            if (segmentHitsBox(cand.points[i], cand.points[i + 1], view)) {
                count += 1;
                break;
            }
        }
    }
    return count;
}

fn segmentHitsBox(a: scene.Point, b: scene.Point, view: View) bool {
    const left = view.x - view.bw / 2 + 1;
    const right = view.x + view.bw / 2 - 1;
    const top = view.y - view.bh / 2 + 1;
    const bottom = view.y + view.bh / 2 - 1;
    const min_x = @min(a.x, b.x);
    const max_x = @max(a.x, b.x);
    const min_y = @min(a.y, b.y);
    const max_y = @max(a.y, b.y);
    return max_x > left and min_x < right and max_y > top and min_y < bottom;
}

fn polyLabelPos(cand: CandRoute) scene.Point {
    if (cand.n == 2) {
        return .{
            .x = (cand.points[0].x + cand.points[1].x) / 2,
            .y = (cand.points[0].y + cand.points[1].y) / 2,
        };
    }
    const p1 = cand.points[1];
    const p2 = cand.points[2];
    if (@abs(p1.x - p2.x) + @abs(p1.y - p2.y) > 0.5) {
        return .{ .x = (p1.x + p2.x) / 2, .y = (p1.y + p2.y) / 2 };
    }
    return .{
        .x = (cand.points[0].x + cand.points[3].x) / 2,
        .y = (cand.points[0].y + cand.points[3].y) / 2,
    };
}

// Bounds and scene emission -------------------------------------------------

const Bounds = struct {
    min_x: f32 = math.inf(f32),
    min_y: f32 = math.inf(f32),
    max_x: f32 = -math.inf(f32),
    max_y: f32 = -math.inf(f32),
    empty: bool = true,

    fn includePoint(self: *Bounds, point: scene.Point, margin: f32) void {
        self.includeRect(
            point.x - margin,
            point.y - margin,
            point.x + margin,
            point.y + margin,
        );
    }

    fn includeRect(self: *Bounds, x0: f32, y0: f32, x1: f32, y1: f32) void {
        if (x0 < self.min_x) self.min_x = x0;
        if (y0 < self.min_y) self.min_y = y0;
        if (x1 > self.max_x) self.max_x = x1;
        if (y1 > self.max_y) self.max_y = y1;
        self.empty = false;
    }
};

fn computeBounds(views: []const View, routes: []const Route) Bounds {
    var bounds: Bounds = .{};
    for (views[1..]) |view| {
        if (view.kind == .space or view.bw <= 0 or view.bh <= 0) continue;
        bounds.includeRect(
            view.x - view.bw / 2,
            view.y - view.bh / 2,
            view.x + view.bw / 2,
            view.y + view.bh / 2,
        );
    }
    for (routes) |*route| {
        if (!route.valid) continue;
        if (route.loop) {
            bounds.includePoint(route.points[0], 4);
            bounds.includePoint(route.points[1], 4);
            bounds.includePoint(route.loop_c1, 4);
            bounds.includePoint(route.loop_c2, 4);
        } else {
            for (0..route.n_points) |i| bounds.includePoint(route.points[i], 4);
        }
        if (route.label_lines.len > 0) {
            bounds.includeRect(
                route.label_pos.x - route.label_w / 2 - 4,
                route.label_pos.y - route.label_h / 2 - 2,
                route.label_pos.x + route.label_w / 2 + 4,
                route.label_pos.y + route.label_h / 2 + 2,
            );
        }
    }
    return bounds;
}

fn centeredRect(cx: f32, cy: f32, w: f32, h: f32) scene.Rect {
    return .{ .x = cx - w / 2, .y = cy - h / 2, .w = w, .h = h };
}

fn emitScene(
    arena: Allocator,
    views: []const View,
    routes: []const Route,
    opts: Options,
    origin_x: f32,
    origin_y: f32,
    width: f32,
    height: f32,
) !scene.Scene {
    const th = opts.theme;
    var items: std.ArrayList(scene.Item) = .empty;
    try emitContainers(arena, &items, views, th, origin_x, origin_y);
    try emitShapes(arena, &items, views, origin_x, origin_y);
    try emitRoutes(arena, &items, routes, th, origin_x, origin_y);
    try emitNodeTexts(arena, &items, views, th, origin_x, origin_y);
    try emitEdgeLabels(arena, &items, routes, th, origin_x, origin_y);
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = width, .h = height },
        .items = items.items,
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = null,
        .desc = null,
    };
}

fn emitContainers(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    views: []const View,
    th: theme_mod.Theme,
    origin_x: f32,
    origin_y: f32,
) !void {
    for (views[1..]) |view| {
        if (view.kind != .composite) continue;
        try items.append(arena, .{ .rect = .{
            .rect = centeredRect(view.x + origin_x, view.y + origin_y, view.bw, view.bh),
            .radius = th.radius,
            .paint = .{
                .fill = view.style.fill,
                .stroke = view.style.stroke,
                .stroke_width = view.style.stroke_width,
                .dash = view.style.dash,
            },
        } });
    }
}

fn emitShapes(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    views: []const View,
    origin_x: f32,
    origin_y: f32,
) !void {
    for (views[1..]) |view| {
        if (view.kind != .leaf) continue;
        const cx = view.x + origin_x;
        const cy = view.y + origin_y;
        const paint = shapePaint(view.style);
        switch (view.shape) {
            .block_arrow => try emitArrowPolygon(
                arena,
                items,
                cx,
                cy,
                view.bw,
                view.bh,
                view.arrow_mask,
                paint,
            ),
            .circle => try items.append(arena, .{ .ellipse = .{
                .rect = centeredRect(cx, cy, view.bw, view.bh),
                .paint = paint,
            } }),
            .double_circle => try emitDoubleCircle(
                arena,
                items,
                cx,
                cy,
                view.bw,
                view.bh,
                view.style,
            ),
            .cylinder => try emitCylinder(arena, items, cx, cy, view.bw, view.bh, view.style),
            .subroutine => try emitSubroutine(arena, items, cx, cy, view.bw, view.bh, view.style),
            .diamond,
            .hexagon,
            .rect_left_inv_arrow,
            .lean_right,
            .lean_left,
            .trapezoid,
            .inv_trapezoid,
            => try emitPolygonShape(arena, items, view.shape, cx, cy, view.bw, view.bh, paint),
            else => try items.append(arena, .{ .rect = .{
                .rect = centeredRect(cx, cy, view.bw, view.bh),
                .radius = if (view.shape == .round)
                    @min(12, view.bh / 2)
                else if (view.shape == .stadium)
                    view.bh / 2
                else
                    0,
                .paint = paint,
            } }),
        }
    }
}

fn shapePaint(style: ResolvedStyle) scene.Paint {
    return .{
        .fill = style.fill,
        .stroke = style.stroke,
        .stroke_width = style.stroke_width,
        .dash = style.dash,
        .line_join = .round,
    };
}

fn strokePaint(style: ResolvedStyle) scene.Paint {
    return .{
        .fill = null,
        .stroke = style.stroke,
        .stroke_width = style.stroke_width,
        .dash = style.dash,
        .line_join = .round,
    };
}

fn emitDoubleCircle(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    cx: f32,
    cy: f32,
    w: f32,
    h: f32,
    style: ResolvedStyle,
) !void {
    try items.append(arena, .{ .ellipse = .{
        .rect = centeredRect(cx, cy, w, h),
        .paint = shapePaint(style),
    } });
    const inset_w = w - 10;
    const inset_h = h - 10;
    if (inset_w > 0 and inset_h > 0) {
        try items.append(arena, .{ .ellipse = .{
            .rect = centeredRect(cx, cy, inset_w, inset_h),
            .paint = strokePaint(style),
        } });
    }
}

fn emitSubroutine(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    cx: f32,
    cy: f32,
    w: f32,
    h: f32,
    style: ResolvedStyle,
) !void {
    try items.append(arena, .{ .rect = .{
        .rect = centeredRect(cx, cy, w, h),
        .paint = shapePaint(style),
    } });
    const off = @max(w / 2 - 8, 0);
    const top = cy - h / 2;
    const bottom = cy + h / 2;
    const ops = try arena.alloc(scene.PathOp, 4);
    ops[0] = .{ .move_to = .{ .x = cx - off, .y = top } };
    ops[1] = .{ .line_to = .{ .x = cx - off, .y = bottom } };
    ops[2] = .{ .move_to = .{ .x = cx + off, .y = top } };
    ops[3] = .{ .line_to = .{ .x = cx + off, .y = bottom } };
    try items.append(arena, .{ .path = .{ .ops = ops, .paint = strokePaint(style) } });
}

fn emitCylinder(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    cx: f32,
    cy: f32,
    w: f32,
    h: f32,
    style: ResolvedStyle,
) !void {
    const ry = math.clamp(w / 14, 6, 12);
    const left = cx - w / 2;
    const right = cx + w / 2;
    const top = cy - h / 2 + ry;
    const bottom = cy + h / 2 - ry;
    const body = try arena.alloc(scene.PathOp, 5);
    body[0] = .{ .move_to = .{ .x = left, .y = top } };
    body[1] = .{ .arc_to = .{
        .rx = w / 2,
        .ry = ry,
        .x_rotation = 0,
        .large_arc = false,
        .sweep = true,
        .to = .{ .x = right, .y = top },
    } };
    body[2] = .{ .line_to = .{ .x = right, .y = bottom } };
    body[3] = .{ .arc_to = .{
        .rx = w / 2,
        .ry = ry,
        .x_rotation = 0,
        .large_arc = false,
        .sweep = true,
        .to = .{ .x = left, .y = bottom },
    } };
    body[4] = .close;
    try items.append(arena, .{ .path = .{ .ops = body, .paint = shapePaint(style) } });
    const cap = try arena.alloc(scene.PathOp, 2);
    cap[0] = .{ .move_to = .{ .x = left, .y = top } };
    cap[1] = .{ .arc_to = .{
        .rx = w / 2,
        .ry = ry,
        .x_rotation = 0,
        .large_arc = false,
        .sweep = false,
        .to = .{ .x = right, .y = top },
    } };
    try items.append(arena, .{ .path = .{ .ops = cap, .paint = strokePaint(style) } });
}

fn emitPolygonShape(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    shape: Shape,
    cx: f32,
    cy: f32,
    w: f32,
    h: f32,
    paint: scene.Paint,
) !void {
    var points: [8]scene.Point = undefined;
    const count = polygonShapePoints(shape, cx, cy, w, h, &points);
    try appendPolygon(arena, items, points[0..count], paint);
}

fn polygonShapePoints(
    shape: Shape,
    cx: f32,
    cy: f32,
    w: f32,
    h: f32,
    out: *[8]scene.Point,
) usize {
    const hw = w / 2;
    const hh = h / 2;
    const s = h / 4;
    const offsets: []const [2]f32 = switch (shape) {
        .diamond => &.{ .{ 0, -hh }, .{ hw, 0 }, .{ 0, hh }, .{ -hw, 0 } },
        .hexagon => &.{
            .{ -hw + s, -hh }, .{ hw - s, -hh }, .{ hw, 0 },
            .{ hw - s, hh },   .{ -hw + s, hh }, .{ -hw, 0 },
        },
        .rect_left_inv_arrow => &.{
            .{ -hw, -hh }, .{ hw, -hh },    .{ hw, hh },
            .{ -hw, hh },  .{ -hw + s, 0 },
        },
        .lean_right => &.{
            .{ -hw + s, -hh }, .{ hw, -hh }, .{ hw - s, hh }, .{ -hw, hh },
        },
        .lean_left => &.{
            .{ -hw, -hh }, .{ hw - s, -hh }, .{ hw, hh }, .{ -hw + s, hh },
        },
        .trapezoid => &.{
            .{ -hw + s, -hh }, .{ hw - s, -hh }, .{ hw, hh }, .{ -hw, hh },
        },
        .inv_trapezoid => &.{
            .{ -hw, -hh }, .{ hw, -hh }, .{ hw - s, hh }, .{ -hw + s, hh },
        },
        else => &.{},
    };
    var count: usize = 0;
    for (offsets) |offset| {
        out[count] = .{ .x = cx + offset[0], .y = cy + offset[1] };
        count += 1;
    }
    return count;
}

fn emitArrowPolygon(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    cx: f32,
    cy: f32,
    w: f32,
    h: f32,
    mask: u8,
    paint: scene.Paint,
) !void {
    var raw: [20][2]f32 = undefined;
    const count = arrowOffsets(w / 2, h / 2, mask, &raw);
    var points: [20]scene.Point = undefined;
    for (0..count) |i| {
        points[i] = .{ .x = cx + raw[i][0], .y = cy + raw[i][1] };
    }
    try appendPolygon(arena, items, points[0..count], paint);
}

fn arrowOffsets(x: f32, y: f32, mask: u8, out: *[20][2]f32) usize {
    var count: usize = 0;
    switch (arrowAxis(mask)) {
        .x => {
            const depth = @min(y, arrow_max_depth);
            const shaft = y - arrow_overhang;
            const x0: f32 = if ((mask & arrow_left) != 0) -x + depth else -x;
            const x1: f32 = if ((mask & arrow_right) != 0) x - depth else x;
            count = pushPoint(out, count, x0, -shaft);
            count = pushPoint(out, count, x1, -shaft);
            if ((mask & arrow_right) != 0) {
                count = pushPoint(out, count, x1, -y);
                count = pushPoint(out, count, x, 0);
                count = pushPoint(out, count, x1, y);
            }
            count = pushPoint(out, count, x1, shaft);
            count = pushPoint(out, count, x0, shaft);
            if ((mask & arrow_left) != 0) {
                count = pushPoint(out, count, x0, y);
                count = pushPoint(out, count, -x, 0);
                count = pushPoint(out, count, x0, -y);
            }
        },
        .y => {
            const depth = @min(x, arrow_max_depth);
            const shaft = x - arrow_overhang;
            const y0: f32 = if ((mask & arrow_up) != 0) -y + depth else -y;
            const y1: f32 = if ((mask & arrow_down) != 0) y - depth else y;
            count = pushPoint(out, count, shaft, y0);
            count = pushPoint(out, count, shaft, y1);
            if ((mask & arrow_down) != 0) {
                count = pushPoint(out, count, x, y1);
                count = pushPoint(out, count, 0, y);
                count = pushPoint(out, count, -x, y1);
            }
            count = pushPoint(out, count, -shaft, y1);
            count = pushPoint(out, count, -shaft, y0);
            if ((mask & arrow_up) != 0) {
                count = pushPoint(out, count, -x, y0);
                count = pushPoint(out, count, 0, -y);
                count = pushPoint(out, count, x, y0);
            }
        },
        .both => count = arrowBothOffsets(x, y, mask, out),
    }
    return count;
}

fn arrowBothOffsets(x: f32, y: f32, mask: u8, out: *[20][2]f32) usize {
    const x0: f32 = if ((mask & arrow_left) != 0) -x + arrow_nub else -x;
    const x1: f32 = if ((mask & arrow_right) != 0) x - arrow_nub else x;
    const y0: f32 = if ((mask & arrow_up) != 0) -y + arrow_nub else -y;
    const y1: f32 = if ((mask & arrow_down) != 0) y - arrow_nub else y;
    const mid_x = (x0 + x1) / 2;
    const mid_y = (y0 + y1) / 2;
    const kx = @min(10, (x1 - x0) / 2);
    const ky = @min(10, (y1 - y0) / 2);
    var count: usize = 0;
    count = pushPoint(out, count, x0, y0);
    if ((mask & arrow_up) != 0) {
        count = pushPoint(out, count, mid_x - kx, y0);
        count = pushPoint(out, count, mid_x, -y);
        count = pushPoint(out, count, mid_x + kx, y0);
    }
    count = pushPoint(out, count, x1, y0);
    if ((mask & arrow_right) != 0) {
        count = pushPoint(out, count, x1, mid_y - ky);
        count = pushPoint(out, count, x, mid_y);
        count = pushPoint(out, count, x1, mid_y + ky);
    }
    count = pushPoint(out, count, x1, y1);
    if ((mask & arrow_down) != 0) {
        count = pushPoint(out, count, mid_x + kx, y1);
        count = pushPoint(out, count, mid_x, y);
        count = pushPoint(out, count, mid_x - kx, y1);
    }
    count = pushPoint(out, count, x0, y1);
    if ((mask & arrow_left) != 0) {
        count = pushPoint(out, count, x0, mid_y + ky);
        count = pushPoint(out, count, -x, mid_y);
        count = pushPoint(out, count, x0, mid_y - ky);
    }
    return count;
}

fn pushPoint(out: *[20][2]f32, count: usize, x: f32, y: f32) usize {
    out[count] = .{ x, y };
    return count + 1;
}

fn appendPolygon(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    points: []const scene.Point,
    paint: scene.Paint,
) !void {
    if (points.len == 0) return;
    const ops = try arena.alloc(scene.PathOp, points.len + 1);
    ops[0] = .{ .move_to = points[0] };
    for (points[1..], 1..) |point, i| ops[i] = .{ .line_to = point };
    ops[points.len] = .close;
    try items.append(arena, .{ .path = .{ .ops = ops, .paint = paint } });
}

fn emitRoutes(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    routes: []const Route,
    th: theme_mod.Theme,
    origin_x: f32,
    origin_y: f32,
) !void {
    for (routes) |*route| {
        if (!route.valid) continue;
        const line_width: f32 = if (route.thick) edge_thick_width else edge_width;
        const line_paint: scene.Paint = .{
            .stroke = th.line_color,
            .stroke_width = line_width,
            .dash = if (route.dotted) &dotted_dash else &.{},
            .line_cap = .round,
            .line_join = .round,
        };
        var start_tip: scene.Point = undefined;
        var start_toward: scene.Point = undefined;
        var end_tip: scene.Point = undefined;
        var end_toward: scene.Point = undefined;
        if (route.loop) {
            const p0 = shiftPoint(route.points[0], origin_x, origin_y);
            const p1 = shiftPoint(route.points[1], origin_x, origin_y);
            const c1 = shiftPoint(route.loop_c1, origin_x, origin_y);
            const c2 = shiftPoint(route.loop_c2, origin_x, origin_y);
            const ops = try arena.alloc(scene.PathOp, 2);
            ops[0] = .{ .move_to = p0 };
            ops[1] = .{ .cubic_to = .{ .c1 = c1, .c2 = c2, .to = p1 } };
            try items.append(arena, .{ .path = .{ .ops = ops, .paint = line_paint } });
            start_tip = p0;
            start_toward = unitVector(p0, c1);
            end_tip = p1;
            end_toward = unitVector(p1, c2);
        } else {
            var shifted: [4]scene.Point = undefined;
            for (0..route.n_points) |k| {
                shifted[k] = shiftPoint(route.points[k], origin_x, origin_y);
            }
            const pts = shifted[0..route.n_points];
            try items.append(arena, .{ .path = .{
                .ops = try buildPolyPath(arena, pts, corner_radius),
                .paint = line_paint,
            } });
            start_tip = pts[0];
            start_toward = unitVector(pts[0], pts[1]);
            end_tip = pts[pts.len - 1];
            end_toward = unitVector(pts[pts.len - 1], pts[pts.len - 2]);
        }
        if (route.start_arrow != .none) {
            try emitMarker(
                arena,
                items,
                start_tip,
                start_toward,
                route.start_arrow,
                th,
                line_width,
            );
        }
        if (route.end_arrow != .none) {
            try emitMarker(arena, items, end_tip, end_toward, route.end_arrow, th, line_width);
        }
    }
}

fn buildPolyPath(
    arena: Allocator,
    raw: []const scene.Point,
    radius: f32,
) ![]scene.PathOp {
    var pts: [4]scene.Point = undefined;
    var n: usize = 0;
    for (raw) |point| {
        if (n > 0 and pointsNear(pts[n - 1], point)) continue;
        pts[n] = point;
        n += 1;
    }
    var ops: std.ArrayList(scene.PathOp) = .empty;
    if (n == 0) return ops.items;
    try ops.append(arena, .{ .move_to = pts[0] });
    if (n == 1) return ops.items;
    if (n == 2) {
        try ops.append(arena, .{ .line_to = pts[1] });
        return ops.items;
    }
    var radii: [4]f32 = @splat(0);
    for (1..n - 1) |i| {
        const len_in = pointDistance(pts[i - 1], pts[i]);
        const len_out = pointDistance(pts[i], pts[i + 1]);
        radii[i] = @min(radius, @min(len_in, len_out) / 2);
    }
    if (n == 4) {
        const seg = pointDistance(pts[1], pts[2]);
        const total = radii[1] + radii[2];
        if (total > seg and total > 0) {
            const scale = seg / total;
            radii[1] *= scale;
            radii[2] *= scale;
        }
    }
    const unit_first = unitVector(pts[0], pts[1]);
    try ops.append(arena, .{ .line_to = .{
        .x = pts[1].x - unit_first.x * radii[1],
        .y = pts[1].y - unit_first.y * radii[1],
    } });
    for (1..n - 1) |i| {
        const unit_out = unitVector(pts[i], pts[i + 1]);
        try ops.append(arena, .{ .quad_to = .{
            .ctrl = pts[i],
            .to = .{
                .x = pts[i].x + unit_out.x * radii[i],
                .y = pts[i].y + unit_out.y * radii[i],
            },
        } });
        if (i + 1 < n - 1) {
            const unit_in = unitVector(pts[i], pts[i + 1]);
            try ops.append(arena, .{ .line_to = .{
                .x = pts[i + 1].x - unit_in.x * radii[i + 1],
                .y = pts[i + 1].y - unit_in.y * radii[i + 1],
            } });
        }
    }
    try ops.append(arena, .{ .line_to = pts[n - 1] });
    return ops.items;
}

fn pointsNear(a: scene.Point, b: scene.Point) bool {
    return @abs(a.x - b.x) + @abs(a.y - b.y) < 0.01;
}

fn pointDistance(a: scene.Point, b: scene.Point) f32 {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    return @sqrt(dx * dx + dy * dy);
}

fn unitVector(from: scene.Point, to: scene.Point) scene.Point {
    const dx = to.x - from.x;
    const dy = to.y - from.y;
    const len = @sqrt(dx * dx + dy * dy);
    if (len < 1e-6) return .{ .x = 1, .y = 0 };
    return .{ .x = dx / len, .y = dy / len };
}

fn shiftPoint(point: scene.Point, dx: f32, dy: f32) scene.Point {
    return .{ .x = point.x + dx, .y = point.y + dy };
}

fn emitMarker(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    tip: scene.Point,
    toward: scene.Point,
    kind: ArrowKind,
    th: theme_mod.Theme,
    line_width: f32,
) !void {
    const perp: scene.Point = .{ .x = -toward.y, .y = toward.x };
    switch (kind) {
        .none => return,
        .point => {
            const base = scene.Point{
                .x = tip.x + toward.x * arrow_head_length,
                .y = tip.y + toward.y * arrow_head_length,
            };
            const pts = [3]scene.Point{
                tip,
                .{ .x = base.x + perp.x * arrow_head_half, .y = base.y + perp.y * arrow_head_half },
                .{ .x = base.x - perp.x * arrow_head_half, .y = base.y - perp.y * arrow_head_half },
            };
            try appendPolygon(arena, items, &pts, .{
                .fill = th.line_color,
                .stroke = th.line_color,
                .stroke_width = 1,
                .line_join = .round,
            });
        },
        .cross => {
            const ops = try arena.alloc(scene.PathOp, 4);
            ops[0] = .{ .move_to = .{
                .x = tip.x - toward.x * 3 - perp.x * 3,
                .y = tip.y - toward.y * 3 - perp.y * 3,
            } };
            ops[1] = .{ .line_to = .{
                .x = tip.x + toward.x * 3 + perp.x * 3,
                .y = tip.y + toward.y * 3 + perp.y * 3,
            } };
            ops[2] = .{ .move_to = .{
                .x = tip.x - toward.x * 3 + perp.x * 3,
                .y = tip.y - toward.y * 3 + perp.y * 3,
            } };
            ops[3] = .{ .line_to = .{
                .x = tip.x + toward.x * 3 - perp.x * 3,
                .y = tip.y + toward.y * 3 - perp.y * 3,
            } };
            try items.append(arena, .{ .path = .{ .ops = ops, .paint = .{
                .stroke = th.line_color,
                .stroke_width = 2,
                .line_cap = .round,
            } } });
        },
        .circle => {
            const size = marker_radius * 2;
            try items.append(arena, .{ .ellipse = .{
                .rect = centeredRect(tip.x, tip.y, size, size),
                .paint = .{
                    .fill = th.background,
                    .stroke = th.line_color,
                    .stroke_width = @max(2, line_width),
                },
            } });
        },
    }
}

fn emitNodeTexts(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    views: []const View,
    th: theme_mod.Theme,
    origin_x: f32,
    origin_y: f32,
) !void {
    for (views[1..]) |view| {
        if (view.kind == .space or view.lines.len == 0) continue;
        const cx = view.x + origin_x;
        var cy = view.y + origin_y + view.text_dy;
        if (view.kind == .composite) {
            cy = view.y + origin_y - view.h / 2 + (view.head + view.inset) / 2;
        }
        const count: f32 = @floatFromInt(view.lines.len);
        for (view.lines, 0..) |line, k| {
            if (line.len == 0) continue;
            const offset = @as(f32, @floatFromInt(k)) - (count - 1) / 2;
            try items.append(arena, .{ .text = .{
                .pos = .{ .x = cx, .y = cy + offset * view.line_height },
                .text = line,
                .size = th.font_size,
                .anchor = .middle,
                .baseline = .middle,
                .color = view.style.text_color,
            } });
        }
    }
}

fn emitEdgeLabels(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    routes: []const Route,
    th: theme_mod.Theme,
    origin_x: f32,
    origin_y: f32,
) !void {
    const edge_font = @max(th.font_size * edge_font_scale, edge_font_min);
    for (routes) |*route| {
        if (!route.valid or route.label_lines.len == 0) continue;
        const cx = route.label_pos.x + origin_x;
        const cy = route.label_pos.y + origin_y;
        const w = route.label_w + 8;
        const h = route.label_h + 4;
        try items.append(arena, .{ .rect = .{
            .rect = centeredRect(cx, cy, w, h),
            .radius = 2,
            .paint = .{ .fill = th.background },
        } });
        const count: f32 = @floatFromInt(route.label_lines.len);
        for (route.label_lines, 0..) |line, k| {
            if (line.len == 0) continue;
            const offset = @as(f32, @floatFromInt(k)) - (count - 1) / 2;
            try items.append(arena, .{ .text = .{
                .pos = .{ .x = cx, .y = cy + offset * route.label_line_height },
                .text = line,
                .size = edge_font,
                .anchor = .middle,
                .baseline = .middle,
                .color = th.text_color,
            } });
        }
    }
}

// Tests ---------------------------------------------------------------------

fn readDocs(arena: Allocator) ![]const std.json.Value {
    const bytes = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/block-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    return parsed.array.items;
}

fn renderSvg(arena: Allocator, source: []const u8, opts: Options, buffer: []u8) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var writer: Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    return writer.buffered();
}

fn expectPointInside(point: scene.Point, box: scene.Rect) !void {
    try testing.expect(point.isFinite());
    try testing.expect(point.x >= box.x - 0.01 and point.x <= box.x + box.w + 0.01);
    try testing.expect(point.y >= box.y - 0.01 and point.y <= box.y + box.h + 0.01);
}

fn expectRectInside(rect: scene.Rect, box: scene.Rect) !void {
    try testing.expect(rect.isFinite());
    try testing.expect(rect.x >= box.x - 0.01 and rect.y >= box.y - 0.01);
    try testing.expect(rect.x + rect.w <= box.x + box.w + 0.01);
    try testing.expect(rect.y + rect.h <= box.y + box.h + 0.01);
}

fn expectSceneInsideBox(sc: scene.Scene) !void {
    const box = sc.view_box;
    try testing.expect(box.isFinite());
    try testing.expect(box.w > 0 and box.h > 0);
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| try expectRectInside(r.rect, box),
            .ellipse => |e| try expectRectInside(e.rect, box),
            .text => |t| try expectPointInside(t.pos, box),
            .path => |p| {
                for (p.ops) |op| {
                    switch (op) {
                        .move_to => |pt| try expectPointInside(pt, box),
                        .line_to => |pt| try expectPointInside(pt, box),
                        .quad_to => |q| {
                            try expectPointInside(q.ctrl, box);
                            try expectPointInside(q.to, box);
                        },
                        .cubic_to => |c| {
                            try expectPointInside(c.c1, box);
                            try expectPointInside(c.c2, box);
                            try expectPointInside(c.to, box);
                        },
                        .arc_to => |a| {
                            try testing.expect(math.isFinite(a.rx) and math.isFinite(a.ry));
                            try expectPointInside(a.to, box);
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
    try testing.expect(mem.find(u8, bytes, "Infinity") == null);
    try testing.expect(mem.find(u8, bytes, "-0\"") == null);
    try testing.expect(mem.find(u8, bytes, "-0 ") == null);
}

fn findBlock(model: Model, id: []const u8) ?*const Block {
    for (model.blocks) |*block| {
        if (mem.eql(u8, block.id, id)) return block;
    }
    return null;
}

test "block: all 30 docs examples parse and render deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const items = try readDocs(arena);
    try testing.expectEqual(@as(usize, 30), items.len);
    const first_buf = try arena.alloc(u8, 1 << 17);
    const second_buf = try arena.alloc(u8, 1 << 17);
    for (items, 0..) |item, index| {
        const source = item.string;
        const first = renderSvg(arena, source, .{}, first_buf) catch |err| {
            print("block docs[{d}] render failed: {s}\n", .{ index, @errorName(err) });
            return err;
        };
        const sc = renderScene(arena, source, .{}) catch |err| {
            print("block docs[{d}] scene failed: {s}\n", .{ index, @errorName(err) });
            return err;
        };
        expectCleanSvg(first) catch |err| {
            print("block docs[{d}] invalid svg\n", .{index});
            return err;
        };
        expectSceneInsideBox(sc) catch |err| {
            print("block docs[{d}] outside view box\n", .{index});
            return err;
        };
        try testing.expect(sc.items.len > 0);
        try testing.expect(mem.find(u8, first, "<text ") != null);
        const second = try renderSvg(arena, source, .{}, second_buf);
        try testing.expectEqualStrings(first, second);
    }
}

test "block: parse structure for nested blocks, spans, arrows and styles" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const items = try readDocs(arena);

    const first = try parse(arena, items[0].string);
    try testing.expectEqual(@as(u32, 1), first.blocks[0].columns);
    try testing.expectEqual(@as(u32, 5), first.blocks[0].children.len);
    const id_block = findBlock(first, "ID") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(Kind.composite, id_block.kind);
    try testing.expectEqual(@as(usize, 3), id_block.children.len);
    const b_block = findBlock(first, "B") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("A wide one in the middle", b_block.label);
    try testing.expectEqual(Shape.square, b_block.shape);
    const expected_b_fill: scene.Color = .{ .r = 0x99, .g = 0x66, .b = 0x99, .a = 1.0 };
    try testing.expectEqual(expected_b_fill, b_block.style.fill.color);
    try testing.expectEqual(@as(f32, 4), b_block.style.stroke_width.?);
    try testing.expectEqual(@as(usize, 2), first.edges.len);
    try testing.expectEqualStrings("ID", first.blocks[first.edges[0].start].id);
    try testing.expectEqualStrings("D", first.blocks[first.edges[0].end].id);
    try testing.expectEqual(ArrowKind.point, first.edges[0].end_arrow);

    const spans = try parse(arena, items[3].string);
    try testing.expectEqual(@as(u32, 3), spans.blocks[0].columns);
    try testing.expectEqual(@as(u32, 1), (findBlock(spans, "a") orelse unreachable).span);
    try testing.expectEqual(@as(u32, 2), (findBlock(spans, "b") orelse unreachable).span);
    try testing.expectEqual(@as(u32, 2), (findBlock(spans, "c") orelse unreachable).span);
    try testing.expectEqual(@as(u32, 1), (findBlock(spans, "d") orelse unreachable).span);

    const groups = try parse(arena, items[5].string);
    try testing.expectEqual(@as(usize, 4), groups.blocks[0].children.len);
    const group1 = findBlock(groups, "group1") orelse return error.TestUnexpectedResult;
    const group2 = findBlock(groups, "group2") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 2), group1.span);
    try testing.expectEqual(@as(u32, 2), group1.columns);
    try testing.expectEqual(@as(usize, 4), group1.children.len);
    try testing.expectEqual(@as(u32, 3), group2.span);
    try testing.expectEqual(@as(u32, 0), group2.columns);
    try testing.expectEqual(@as(usize, 7), group2.children.len);

    const arrows = try parse(arena, items[17].string);
    try testing.expectEqual(@as(usize, 8), arrows.blocks.len);
    const expected_masks = [_]u8{ 1, 2, 4, 8, 3, 12, 11 };
    for (expected_masks, 0..) |mask, i| {
        const block = &arrows.blocks[i + 1];
        try testing.expectEqual(Shape.block_arrow, block.shape);
        try testing.expectEqual(mask, block.arrow_mask);
        try testing.expectEqualStrings("Label", block.label);
    }

    const styles = try parse(arena, items[24].string);
    const a_block = findBlock(styles, "A") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("blue", a_block.classes[0]);
    const b_style = findBlock(styles, "B") orelse return error.TestUnexpectedResult;
    const expected_style_fill: scene.Color = .{ .r = 0xBB, .g = 0xBB, .b = 0xFF, .a = 1.0 };
    try testing.expectEqual(expected_style_fill, b_style.style.fill.color);
    try testing.expectEqual(@as(f32, 2), b_style.style.stroke_width.?);
    try testing.expectEqual(@as(usize, 2), b_style.style.dash.?.len);
    try testing.expectEqual(@as(f32, 5), b_style.style.dash.?[0]);

    const shapes = try parse(arena, items[15].string);
    try testing.expectEqual(Shape.lean_right, (findBlock(shapes, "id1") orelse unreachable).shape);
    try testing.expectEqual(Shape.lean_left, (findBlock(shapes, "id2") orelse unreachable).shape);
    try testing.expectEqual(Shape.trapezoid, (findBlock(shapes, "A") orelse unreachable).shape);
    try testing.expectEqual(Shape.inv_trapezoid, (findBlock(shapes, "B") orelse unreachable).shape);

    const compound = try parse(
        arena,
        "block\n  block:compoundBlock[\"Compound block\"]\n" ++
            "    columns 1\n    block2[\"Block 2\"]\n  end\n",
    );
    const compound_block = findBlock(compound, "compoundBlock") orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(Kind.composite, compound_block.kind);
    try testing.expectEqualStrings("Compound block", compound_block.label);
    try testing.expectEqual(@as(usize, 1), compound_block.children.len);

    const auto_cols = try parse(arena, "block\n  columns auto\n  a\n");
    try testing.expectEqual(@as(u32, 0), auto_cols.blocks[0].columns);
}

test "block: shape vocabulary, edges, labels and styles render" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const buffer = try arena.alloc(u8, 1 << 16);

    const shape_sources = [_][]const u8{
        "block\n a[\"x\"]\n",          "block\n a(\"x\")\n",
        "block\n a([\"x\"])\n",        "block\n a[[\"x\"]]\n",
        "block\n a[(\"x\")]\n",        "block\n a((\"x\"))\n",
        "block\n a(((\"x\")))\n",      "block\n a>\"x\"]\n",
        "block\n a{\"x\"}\n",          "block\n a{{\"x\"}}\n",
        "block\n a[/\"x\"/]\n",        "block\n a[\\\"x\"\\]\n",
        "block\n a[/\"x\"\\]\n",       "block\n a[\\\"x\"/]\n",
        "block\n a<[\"x\"]>(right)\n",
    };
    for (shape_sources) |source| {
        const svg = try renderSvg(arena, source, .{}, buffer);
        try expectCleanSvg(svg);
        try testing.expect(mem.find(u8, svg, ">x</text>") != null);
        const sc = try renderScene(arena, source, .{});
        try expectSceneInsideBox(sc);
    }

    const edge_svg = try renderSvg(
        arena,
        "block\n  A space:2 B\n  A-- \"X\" --> B\n",
        .{},
        buffer,
    );
    try expectCleanSvg(edge_svg);
    try testing.expect(mem.find(u8, edge_svg, ">X</text>") != null);
    try testing.expect(mem.find(u8, edge_svg, "<path ") != null);

    const style_svg = try renderSvg(
        arena,
        "block\n  A space B\n  A-->B\n" ++
            "  classDef blue fill:#6e6ce6,stroke:#333,stroke-width:4px;\n" ++
            "  class A blue\n" ++
            "  style B fill:#bbf,stroke:#f66,stroke-width:2px,color:#fff,stroke-dasharray: 5 5\n",
        .{},
        buffer,
    );
    try expectCleanSvg(style_svg);
    try testing.expect(mem.find(u8, style_svg, "fill=\"#6e6ce6\"") != null);
    try testing.expect(mem.find(u8, style_svg, "fill=\"#bbbbff\"") != null);
    try testing.expect(mem.find(u8, style_svg, "stroke-dasharray=\"5 5\"") != null);

    const svg_right = try renderSvg(arena, "block\n a<[\"x\"]>(right)\n", .{}, buffer);
    const svg_left = try renderSvg(arena, "block\n a<[\"x\"]>(left)\n", .{}, buffer);
    try testing.expect(!mem.eql(u8, svg_right, svg_left));
}

test "block: layout gives spans more width and nested blocks stay contained" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sc = try renderScene(arena, "block\n  columns 3\n  a[\"A label\"] b:2 c:2 d\n", .{});
    try expectSceneInsideBox(sc);
    var rects: [4]scene.Rect = undefined;
    var rect_count: usize = 0;
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                if (rect_count < rects.len) {
                    rects[rect_count] = r.rect;
                    rect_count += 1;
                }
            },
            else => {},
        }
    }
    try testing.expectEqual(@as(usize, 4), rect_count);
    try testing.expect(rects[1].w > rects[0].w);
    try testing.expect(rects[2].w > rects[3].w);
    try testing.expectApproxEqAbs(rects[1].w, 2 * rects[0].w + cell_gap, 0.01);
}

test "block: empty and malformed input" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const buffer = try arena.alloc(u8, 1 << 14);

    const empty_svg = try renderSvg(arena, "block\n", .{}, buffer);
    try expectCleanSvg(empty_svg);
    const empty_scene = try renderScene(arena, "block\n", .{});
    try expectSceneInsideBox(empty_scene);

    try testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "block\nend\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "block\nblock\nA\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "block\nA[\"open\n"));
    try testing.expectError(error.InvalidDirection, parse(arena, "block\nA<[\"x\"]>(nope)\n"));
    try testing.expectError(error.InvalidColumns, parse(arena, "block\ncolumns 0\nA\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "block\nA -- B\n"));
}

test "block: generated 100-cell diagram renders deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "block\ncolumns 10\n");
    for (0..100) |i| {
        const label = try arena.print("n{d}", .{i});
        try source.appendSlice(arena, label);
        try source.append(arena, ' ');
    }
    try source.appendSlice(arena, "\nn0 --> n99\n");
    const first_buf = try arena.alloc(u8, 1 << 19);
    const second_buf = try arena.alloc(u8, 1 << 19);
    const first = try renderSvg(arena, source.items, .{}, first_buf);
    const second = try renderSvg(arena, source.items, .{}, second_buf);
    try expectCleanSvg(first);
    try testing.expectEqualStrings(first, second);
    const sc = try renderScene(arena, source.items, .{});
    try expectSceneInsideBox(sc);
    try testing.expect(sc.items.len > 100);
    try testing.expect(mem.find(u8, first, ">n0</text>") != null);
    try testing.expect(mem.find(u8, first, ">n99</text>") != null);
}

test "block: arrows, composite titles and containment" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const arrow_cases = [_]struct { src: []const u8, ops: usize }{
        .{ .src = "block\n a<[\"\"]>(right)\n", .ops = 8 },
        .{ .src = "block\n a<[\"\"]>(left)\n", .ops = 8 },
        .{ .src = "block\n a<[\"\"]>(up)\n", .ops = 8 },
        .{ .src = "block\n a<[\"\"]>(down)\n", .ops = 8 },
        .{ .src = "block\n a<[\"\"]>(x)\n", .ops = 11 },
        .{ .src = "block\n a<[\"\"]>(y)\n", .ops = 11 },
        .{ .src = "block\n a<[\"\"]>(x, down)\n", .ops = 14 },
    };
    for (arrow_cases) |case| {
        const sc = try renderScene(arena, case.src, .{});
        try expectSceneInsideBox(sc);
        try testing.expectEqual(@as(usize, 1), sc.items.len);
        switch (sc.items[0]) {
            .path => |path| try testing.expectEqual(case.ops, path.ops.len),
            else => return error.TestUnexpectedResult,
        }
    }

    const sc = try renderScene(
        arena,
        "block\n  columns 2\n  block:g[\"Group title\"]\n    a b\n  end\n  c\n",
        .{},
    );
    try expectSceneInsideBox(sc);
    const container = sc.items[0].rect.rect;
    const child_a = sc.items[1].rect.rect;
    const child_b = sc.items[2].rect.rect;
    try expectRectInside(child_a, container);
    try expectRectInside(child_b, container);
    var title_pos: ?scene.Point = null;
    for (sc.items) |item| {
        switch (item) {
            .text => |t| {
                if (mem.eql(u8, t.text, "Group title")) title_pos = t.pos;
            },
            else => {},
        }
    }
    const title = title_pos orelse return error.TestUnexpectedResult;
    try testing.expect(title.y < child_a.y);
}

test "block: entities, line breaks, style order and unknown ids" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const buffer = try arena.alloc(u8, 1 << 15);

    const broken = try renderSvg(arena, "block\n A[\"line1<br/>line2\"]\n", .{}, buffer);
    try expectCleanSvg(broken);
    try testing.expect(mem.find(u8, broken, ">line1</text>") != null);
    try testing.expect(mem.find(u8, broken, ">line2</text>") != null);
    const broken_scene = try renderScene(arena, "block\n A[\"line1<br/>line2\"]\n", .{});
    var first_y: f32 = 0;
    var second_y: f32 = 0;
    for (broken_scene.items) |item| {
        switch (item) {
            .text => |t| {
                if (mem.eql(u8, t.text, "line1")) first_y = t.pos.y;
                if (mem.eql(u8, t.text, "line2")) second_y = t.pos.y;
            },
            else => {},
        }
    }
    try testing.expect(second_y > first_y);

    const blank = try renderScene(arena, "block\n A[\"&nbsp;&nbsp;\"]\n", .{});
    try testing.expectEqual(@as(usize, 1), blank.items.len);

    const ordered = try parse(
        arena,
        "block\n  style A fill:#123456\n  style unknown fill:#abcdef\n  A\n",
    );
    const a_block = findBlock(ordered, "A") orelse return error.TestUnexpectedResult;
    const expected: scene.Color = .{ .r = 0x12, .g = 0x34, .b = 0x56, .a = 1.0 };
    try testing.expectEqual(expected, a_block.style.fill.color);
    const ordered_svg = try renderSvg(
        arena,
        "block\n  style A fill:#123456\n  style unknown fill:#abcdef\n  A\n",
        .{},
        buffer,
    );
    try testing.expect(mem.find(u8, ordered_svg, "fill=\"#123456\"") != null);
    try testing.expect(mem.find(u8, ordered_svg, "#abcdef") == null);
}

test "block: spec-compatible edge syntax and identifier quirks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const labelled = try parse(
        arena,
        "block\n  id1[\"first\"] -- \"a label\" --> id2[\"second\"]\n",
    );
    try testing.expectEqual(@as(usize, 1), labelled.edges.len);
    try testing.expectEqualStrings("a label", labelled.edges[0].label);
    try testing.expectEqual(ArrowKind.point, labelled.edges[0].end_arrow);
    try testing.expectEqual(ArrowKind.none, labelled.edges[0].start_arrow);

    const both = try parse(arena, "block\n  A <--> B\n");
    try testing.expectEqual(ArrowKind.point, both.edges[0].start_arrow);
    try testing.expectEqual(ArrowKind.point, both.edges[0].end_arrow);

    const cross = try parse(arena, "block\n  A --x B\n  B --o A\n  A --- B\n");
    try testing.expectEqual(ArrowKind.cross, cross.edges[0].end_arrow);
    try testing.expectEqual(ArrowKind.circle, cross.edges[1].end_arrow);
    try testing.expectEqual(ArrowKind.none, cross.edges[2].end_arrow);
    try testing.expectEqual(ArrowKind.none, cross.edges[2].start_arrow);

    const thick = try parse(arena, "block\n  A == \"thick\" ==> B\n  B -. \"dotted\" .-> A\n");
    try testing.expect(thick.edges[0].thick);
    try testing.expect(!thick.edges[0].dotted);
    try testing.expectEqualStrings("thick", thick.edges[0].label);
    try testing.expect(thick.edges[1].dotted);
    try testing.expect(!thick.edges[1].thick);
    try testing.expectEqualStrings("dotted", thick.edges[1].label);

    const spacing = try parse(arena, "block\n  A<[\"x\"]>( up , down )\n");
    try testing.expectEqual(@as(u8, 12), spacing.blocks[1].arrow_mask);

    const mismatched = try parse(arena, "block\n  a(\"x\"]\n");
    try testing.expectEqual(Shape.none, mismatched.blocks[1].shape);

    const beta = try parse(arena, "block-beta\n  a b c\n");
    const plain = try parse(arena, "block\n  a b c\n");
    try testing.expectEqual(@as(usize, plain.blocks.len), beta.blocks.len);
    try testing.expectEqual(@as(usize, 3), beta.blocks[0].children.len);

    const proto = try parse(arena, "block\n__proto__\n");
    try testing.expectEqualStrings("__proto__", proto.blocks[1].id);
    const proto_stmt = try parse(
        arena,
        "block\nA; classDef __proto__ color:#ffffff,fill:#000000; class A __proto__\n",
    );
    try testing.expect(proto_stmt.blocks.len >= 1);
}
