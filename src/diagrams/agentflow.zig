//! Agentflow diagram: parse, lay out, and emit a scene.
//!
//! `agentflow-beta` reuses flowchart's surface syntax (labels, shapes, edge
//! operators, `classDef`/`class`/`style`/`:::`, `click`, `linkStyle`) and adds
//! `flow ... end` containers, `global ... end` scopes, `connector` declarations
//! and flat `@{ ... }` metadata. The parser here is hand-written and
//! line-oriented; layout is a layered graph (`src/layout/graph.zig`) with
//! `flow` containers drawn as cluster boxes around their members.
//!
//! Semantics ported from the `mermaid@12.1.0` grammar and specs:
//! - `flow` membership is textual: any id referenced inside a flow joins it
//!   unless already claimed by an earlier-closed flow, declared in a `global`
//!   block, or the flow itself (self-references are dropped).
//! - `flow` blocks close into `subgraphs` in completion order (nested before
//!   parent). Mutual containment keeps the first parent assignment and emits a
//!   `CONTAINMENT_VIOLATION` warning for the dropped one.
//! - Edge operators map to semantics: `-->` sequence (arrow point), `-.-`
//!   reference (dotted, open), `--x` failure (cross). Labelled
//!   `-- label -->` and long `---->` forms keep the semantics.
//! - Node metadata `shape` uses the six domain aliases (`task`, `tool`,
//!   `input`, `decision`, `refdoc`, `action`) plus flowchart shape names.
//!   Removed v0.7 shapes report `SHAPE_REMOVED` errors; other valid Mermaid
//!   shapes report `SHAPE_UNSUPPORTED` warnings and fall back to `roundedRect`.
//! - `view: collapsed` hides a flow's descendants, draws the flow as a
//!   `collapsedGroup` node, redirects crossing edges to it and drops internal
//!   edges.
//! - `connector` declarations are drawn as connector nodes (rounded box) and
//!   listed in `Model.connectors`; metadata attaches without shape validation.
//!
//! Reuse: label decoding/wrapping, CSS-ish style parsing and shape geometry
//! come from the flowchart module's pure helpers (`labels`, `style`, `shapes`)
//! so nodes look the same in both diagrams. Layout, containment, edge routing
//! and scene assembly live here and are free of SVG syntax.
//!
//! Divergences from Mermaid / Pele, recorded in the worker report:
//! - `@{ ... }` metadata is a flat key/value reader (quoted or bare scalars);
//!   nested YAML mappings/sequences, anchors, aliases and block scalars are not
//!   parsed (a nested key is read as its own flat entry, prototype-shaped keys
//!   are still stripped everywhere).
//! - Element mappings/source positions (`getElementMappings`, `getElementAtPosition`)
//!   are not modelled; diagnostics carry the statement's start line.
//! - `direction` statements inside a flow are accepted but the whole diagram
//!   uses the header direction; `linkStyle interpolate` curves are stored but
//!   routes are drawn as polylines.
//! - Flow cluster boxes wrap member boxes rather than participating in
//!   compound ranking; sibling clusters are kept disjoint by extra spacing.
//!
//! Lifetime: parse results borrow `text` or the caller's arena; layout allocates
//! every scene slice in the same arena. Keep the arena and `text` alive while
//! the model, scene, or SVG bytes are in use.

const std = @import("std");
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const StringMap = std.StringHashMapUnmanaged;

const graph = @import("../layout/graph.zig");
const Options = @import("../options.zig").Options;
const scene = @import("../scene.zig");
const Color = scene.Color;
const Paint = scene.Paint;
const PathOp = scene.PathOp;
const Point = scene.Point;
const Rect = scene.Rect;
const svg = @import("../svg.zig");
const text_mod = @import("../text.zig");
const theme_mod = @import("../theme.zig");
const labels = @import("flowchart/labels.zig");
const flowchart_model = @import("flowchart/model.zig");
const LabelType = flowchart_model.LabelType;
const shapes = @import("flowchart/shapes.zig");
const fstyle = @import("flowchart/style.zig");

pub const Direction = enum {
    TB,
    BT,
    LR,
    RL,

    pub fn fromRaw(raw: []const u8) ?Direction {
        const t = mem.trim(u8, raw, " \t\r\n");
        if (mem.eql(u8, t, "TB") or mem.eql(u8, t, "TD") or mem.eql(u8, t, "v")) return .TB;
        if (mem.eql(u8, t, "BT") or mem.eql(u8, t, "^")) return .BT;
        if (mem.eql(u8, t, "LR") or mem.eql(u8, t, ">") or mem.eql(u8, t, "BR")) return .LR;
        if (mem.eql(u8, t, "RL") or mem.eql(u8, t, "<")) return .RL;
        return null;
    }
};

pub const MetaEntry = struct {
    key: []const u8,
    value: []const u8,
};

pub fn metaValue(entries: []const MetaEntry, key: []const u8) ?[]const u8 {
    for (entries) |entry| {
        if (mem.eql(u8, entry.key, key)) return entry.value;
    }
    return null;
}

pub const VertexKind = enum {
    task,
    tool,
    input,
    decision,
    refdoc,
    action,
    connector,
    collapsed,

    pub fn name(self: VertexKind) []const u8 {
        return switch (self) {
            .task => "task",
            .tool => "tool",
            .input => "input",
            .decision => "decision",
            .refdoc => "refdoc",
            .action => "action",
            .connector => "connector",
            .collapsed => "collapsed",
        };
    }
};

pub const Vertex = struct {
    id: []const u8,
    label: []const u8,
    label_type: LabelType,
    /// Canonical shape name after aliasing and normalization: `roundedRect`,
    /// `subroutine`, `lean-right`, `diamond`, `lin-doc`, `hexagon`, `hex`,
    /// `connector`, `collapsedGroup` (or an allowed flowchart fallback).
    shape: []const u8,
    kind: VertexKind,
    is_connector: bool,
    /// Raw authored `shape` metadata value, before aliasing/normalizing.
    authored_shape: ?[]const u8,
    /// Shape selected by bracket syntax (`["..."]`, `{...}`, ...).
    syntax_shape: ?[]const u8,
    metadata: std.ArrayList(MetaEntry),
    classes: std.ArrayList([]const u8),
    styles: std.ArrayList([]const u8),
    line: u32,
    placeholder: bool,

    pub fn init(id: []const u8) Vertex {
        return .{
            .id = id,
            .label = "",
            .label_type = .text,
            .shape = "roundedRect",
            .kind = .task,
            .is_connector = false,
            .authored_shape = null,
            .syntax_shape = null,
            .metadata = .empty,
            .classes = .empty,
            .styles = .empty,
            .line = 0,
            .placeholder = false,
        };
    }

    pub fn meta(self: *const Vertex, key: []const u8) ?[]const u8 {
        return metaValue(self.metadata.items, key);
    }

    pub fn isToolDefinition(self: *const Vertex) bool {
        return !self.is_connector and self.kind == .tool;
    }
};

pub const Subgraph = struct {
    id: []const u8,
    title: []const u8,
    metadata: std.ArrayList(MetaEntry),
    classes: std.ArrayList([]const u8),
    styles: std.ArrayList([]const u8),
    /// Direct members in first-reference order: leaf ids and/or nested flow
    /// ids. Leaf ids appear in at most one flow.
    nodes: []const []const u8,
    /// Dense source-order slot of the flow declaration (parents before
    /// children; collapsed flows keep their slot).
    declaration_index: u32,
    line: u32,

    pub fn init(id: []const u8) Subgraph {
        return .{
            .id = id,
            .title = "",
            .metadata = .empty,
            .classes = .empty,
            .styles = .empty,
            .nodes = &.{},
            .declaration_index = 0,
            .line = 0,
        };
    }

    pub fn meta(self: *const Subgraph, key: []const u8) ?[]const u8 {
        return metaValue(self.metadata.items, key);
    }

    pub fn isCollapsed(self: *const Subgraph) bool {
        const view = self.meta("view") orelse return false;
        return mem.eql(u8, view, "collapsed");
    }
};

pub const EdgeKind = enum {
    sequence,
    reference,
    failure,

    pub fn name(self: EdgeKind) []const u8 {
        return switch (self) {
            .sequence => "sequence",
            .reference => "reference",
            .failure => "failure",
        };
    }
};

pub const Arrow = enum { open, point, cross };

pub const Edge = struct {
    id: []const u8,
    is_user_defined_id: bool,
    start: []const u8,
    end: []const u8,
    kind: EdgeKind,
    arrow: Arrow,
    dotted: bool,
    length: u8,
    label: []const u8,
    label_type: LabelType,
    metadata: std.ArrayList(MetaEntry),
    classes: std.ArrayList([]const u8),
    styles: std.ArrayList([]const u8),
    interpolate: ?[]const u8,
    line: u32,

    pub fn init(id: []const u8, start: []const u8, end: []const u8) Edge {
        return .{
            .id = id,
            .start = start,
            .end = end,
            .is_user_defined_id = false,
            .kind = .sequence,
            .arrow = .point,
            .dotted = false,
            .length = 1,
            .label = "",
            .label_type = .text,
            .metadata = .empty,
            .classes = .empty,
            .styles = .empty,
            .interpolate = null,
            .line = 0,
        };
    }

    pub fn meta(self: *const Edge, key: []const u8) ?[]const u8 {
        return metaValue(self.metadata.items, key);
    }
};

pub const ClassDef = struct {
    id: []const u8,
    styles: std.ArrayList([]const u8),

    pub fn init(id: []const u8) ClassDef {
        return .{
            .id = id,
            .styles = .empty,
        };
    }
};

pub const DiagnosticId = enum {
    shape_unsupported,
    shape_removed,
    containment_violation,

    pub fn name(self: DiagnosticId) []const u8 {
        return switch (self) {
            .shape_unsupported => "SHAPE_UNSUPPORTED",
            .shape_removed => "SHAPE_REMOVED",
            .containment_violation => "CONTAINMENT_VIOLATION",
        };
    }
};

pub const Severity = enum { warning, @"error" };

pub const Diagnostic = struct {
    id: DiagnosticId,
    severity: Severity,
    message: []const u8,
    node_id: ?[]const u8,
    edge_id: ?[]const u8,
    line: u32,

    pub fn init(id: DiagnosticId, severity: Severity, message: []const u8) Diagnostic {
        return .{
            .id = id,
            .severity = severity,
            .message = message,
            .node_id = null,
            .edge_id = null,
            .line = 0,
        };
    }
};

pub const Model = struct {
    direction: Direction,
    vertices: []Vertex,
    edges: []Edge,
    /// Flows in completion order: nested flows close before their parent.
    subgraphs: []Subgraph,
    classes: []ClassDef,
    /// Connector ids in declaration order (also present in `vertices` with
    /// `is_connector = true`).
    connectors: []const []const u8,
    diagnostics: []const Diagnostic,
    acc_title: ?[]const u8,
    acc_description: ?[]const u8,
    default_link_style: ?[]const u8,
    default_interpolate: ?[]const u8,

    // Lookup-only indexes; never iterated for output.
    vertex_index: StringMap(u32),
    edge_index: StringMap(u32),
    subgraph_index: StringMap(u32),
    class_index: StringMap(u32),
    /// Parent flow of every member id (leaf or nested flow), derived with the
    /// containment-cycle guard. Lookup only.
    parent_of: StringMap([]const u8),

    pub const empty: Model = .{
        .direction = .TB,
        .vertices = &.{},
        .edges = &.{},
        .subgraphs = &.{},
        .classes = &.{},
        .connectors = &.{},
        .diagnostics = &.{},
        .acc_title = null,
        .acc_description = null,
        .default_link_style = null,
        .default_interpolate = null,
        .vertex_index = .empty,
        .edge_index = .empty,
        .subgraph_index = .empty,
        .class_index = .empty,
        .parent_of = .empty,
    };

    pub fn findVertex(self: *const Model, id: []const u8) ?*const Vertex {
        const index = self.vertex_index.get(id) orelse return null;
        return &self.vertices[index];
    }

    pub fn findVertexMut(self: *Model, id: []const u8) ?*Vertex {
        const index = self.vertex_index.get(id) orelse return null;
        return &self.vertices[index];
    }

    pub fn findSubgraph(self: *const Model, id: []const u8) ?*const Subgraph {
        const index = self.subgraph_index.get(id) orelse return null;
        return &self.subgraphs[index];
    }

    pub fn findEdge(self: *const Model, id: []const u8) ?*const Edge {
        const index = self.edge_index.get(id) orelse return null;
        return &self.edges[index];
    }

    pub fn findClassDef(self: *const Model, id: []const u8) ?*const ClassDef {
        const index = self.class_index.get(id) orelse return null;
        return &self.classes[index];
    }

    pub fn findConnector(self: *const Model, id: []const u8) ?*const Vertex {
        const v = self.findVertex(id) orelse return null;
        if (!v.is_connector) return null;
        return v;
    }

    pub fn parentOf(self: *const Model, id: []const u8) ?[]const u8 {
        return self.parent_of.get(id);
    }

    pub fn hasDiagnostic(self: *const Model, id: DiagnosticId) bool {
        for (self.diagnostics) |diag| {
            if (diag.id == id) return true;
        }
        return false;
    }
};

pub const allowed_shapes = [_][]const u8{
    "roundedRect",
    "subroutine",
    "subprocess",
    "subproc",
    "framed-rectangle",
    "lean-right",
    "diamond",
    "lin-doc",
    "lined-document",
    "hexagon",
    "hex",
    "connector",
    "collapsedGroup",
};

const removed_shapes = [_][]const u8{
    "doc",
    "stadium",
    "terminal",
    "circle",
    "trapezoid",
    "inv_trapezoid",
    "inv-trapezoid",
    "doublecircle",
    "double-circle",
    "typeDeclaration",
    "procs",
    "lean_left",
    "lean-left",
    "in-out",
    "cylinder",
    "ellipse",
    "odd",
    "tag-rect",
    "tagged-rectangle",
    "delay",
    "half-rounded-rectangle",
    "lin-rect",
    "lined-rectangle",
    "win-pane",
    "window-pane",
    "curv-trap",
    "curved-trapezoid",
};

fn inList(list: []const []const u8, value: []const u8) bool {
    for (list) |item| {
        if (mem.eql(u8, item, value)) return true;
    }
    return false;
}

fn isPrototypeKey(key: []const u8) bool {
    return mem.eql(u8, key, "__proto__") or
        mem.eql(u8, key, "constructor") or
        mem.eql(u8, key, "prototype");
}

fn resolveShapeAlias(name: []const u8) []const u8 {
    if (mem.eql(u8, name, "task")) return "roundedRect";
    if (mem.eql(u8, name, "tool")) return "subroutine";
    if (mem.eql(u8, name, "input")) return "lean-right";
    if (mem.eql(u8, name, "decision")) return "diamond";
    if (mem.eql(u8, name, "refdoc")) return "lin-doc";
    if (mem.eql(u8, name, "action")) return "hexagon";
    if (mem.eql(u8, name, "round")) return "rect";
    if (mem.eql(u8, name, "square")) return "rect";
    return name;
}

fn isKnownShapeName(name: []const u8) bool {
    if (flowchart_model.shapeFromName(name) != null) return true;
    const extra = [_][]const u8{
        "task",           "tool",        "input",      "decision",
        "refdoc",         "action",      "round",      "square",
        "diamond",        "hexagon",     "subroutine", "circle",
        "ellipse",        "stadium",     "cylinder",   "trapezoid",
        "inv_trapezoid",  "lean_right",  "lean_left",  "constructor",
        "collapsedGroup", "roundedRect",
    };
    return inList(&extra, name);
}

fn lowerShapeNameOk(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c == '_') return false;
        if (std.ascii.isUpper(c)) return false;
    }
    return true;
}

fn kindForShape(shape: []const u8) VertexKind {
    if (mem.eql(u8, shape, "subroutine") or mem.eql(u8, shape, "subprocess") or
        mem.eql(u8, shape, "subproc") or mem.eql(u8, shape, "framed-rectangle"))
    {
        return .tool;
    }
    if (mem.eql(u8, shape, "hexagon") or mem.eql(u8, shape, "hex")) return .action;
    if (mem.eql(u8, shape, "lean-right")) return .input;
    if (mem.eql(u8, shape, "lin-doc") or mem.eql(u8, shape, "lined-document")) return .refdoc;
    if (mem.eql(u8, shape, "diamond")) return .decision;
    if (mem.eql(u8, shape, "collapsedGroup")) return .collapsed;
    return .task;
}

fn flowchartShape(shape: []const u8) flowchart_model.Shape {
    if (mem.eql(u8, shape, "subroutine") or mem.eql(u8, shape, "subprocess") or
        mem.eql(u8, shape, "subproc") or mem.eql(u8, shape, "framed-rectangle"))
    {
        return .fr_rect;
    }
    if (mem.eql(u8, shape, "lean-right")) return .lean_r;
    if (mem.eql(u8, shape, "diamond")) return .diam;
    if (mem.eql(u8, shape, "lin-doc") or mem.eql(u8, shape, "lined-document")) return .lin_doc;
    if (mem.eql(u8, shape, "hexagon") or mem.eql(u8, shape, "hex")) return .hex;
    if (mem.eql(u8, shape, "collapsedGroup")) return .collapsed_group;
    if (mem.eql(u8, shape, "connector")) return .rounded;
    return .rounded;
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

const ScopeKind = enum { root, flow, global };

const Scope = struct {
    kind: ScopeKind,
    flow_id: []const u8 = "",
    title: []const u8 = "",
    metadata: std.ArrayList(MetaEntry) = .empty,
    classes: std.ArrayList([]const u8) = .empty,
    styles: std.ArrayList([]const u8) = .empty,
    items: std.ArrayList([]const u8) = .empty,
    line: u32 = 0,
    declaration_index: u32 = 0,
};

const ClassAssign = struct { id: []const u8, class: []const u8 };
const StyleAssign = struct { id: []const u8, style: []const u8 };

const Builder = struct {
    arena: Allocator,
    direction: Direction = .TB,
    vertices: std.ArrayList(Vertex) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    subgraphs: std.ArrayList(Subgraph) = .empty,
    classes: std.ArrayList(ClassDef) = .empty,
    connectors: std.ArrayList([]const u8) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,
    scopes: std.ArrayList(Scope) = .empty,
    class_assigns: std.ArrayList(ClassAssign) = .empty,
    style_assigns: std.ArrayList(StyleAssign) = .empty,
    vertex_index: StringMap(u32) = .empty,
    edge_index: StringMap(u32) = .empty,
    subgraph_index: StringMap(u32) = .empty,
    class_index: StringMap(u32) = .empty,
    parent_of: StringMap([]const u8) = .empty,
    members: StringMap(void) = .empty,
    global_nodes: StringMap(void) = .empty,
    open_flow_ids: StringMap(void) = .empty,
    acc_title: ?[]const u8 = null,
    acc_description: ?[]const u8 = null,
    default_link_style: ?[]const u8 = null,
    default_interpolate: ?[]const u8 = null,
    subgraph_counter: u32 = 0,
    declaration_counter: u32 = 0,

    fn removePlaceholder(self: *Builder, id: []const u8) !void {
        const idx = self.vertex_index.get(id) orelse return;
        if (!self.vertices.items[idx].placeholder) return;
        _ = self.vertices.orderedRemove(idx);
        _ = self.vertex_index.remove(id);
        for (self.vertices.items[idx..], idx..) |_, i| {
            try self.vertex_index.put(self.arena, self.vertices.items[i].id, @intCast(i));
        }
    }

    fn recordId(self: *Builder, id: []const u8) !void {
        if (self.scopes.items.len == 0) return;
        const top = &self.scopes.items[self.scopes.items.len - 1];
        if (top.kind == .root) return;
        try top.items.append(self.arena, id);
    }

    fn mergeMeta(
        arena: Allocator,
        list: *std.ArrayList(MetaEntry),
        entries: []const MetaEntry,
    ) !void {
        for (entries) |entry| {
            var updated = false;
            for (list.items) |*existing| {
                if (mem.eql(u8, existing.key, entry.key)) {
                    existing.value = entry.value;
                    updated = true;
                    break;
                }
            }
            if (!updated) try list.append(arena, entry);
        }
    }
};

const Link = struct {
    id: ?[]const u8 = null,
    kind: EdgeKind = .sequence,
    arrow: Arrow = .point,
    dotted: bool = false,
    length: u8 = 1,
    label: []const u8 = "",
    label_type: LabelType = .text,
};

const NodeSpec = struct {
    id: []const u8,
    label: []const u8 = "",
    has_label_syntax: bool = false,
    syntax_shape: ?[]const u8 = null,
    metadata: std.ArrayList(MetaEntry) = .empty,
    has_metadata: bool = false,
    classes: std.ArrayList([]const u8) = .empty,
    line: u32 = 0,
};

const Stmt = struct { text: []const u8, line: u32 };

const Parser = struct {
    arena: Allocator,
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    b: Builder,

    fn advanceTo(self: *Parser, new_pos: usize) void {
        const end = @min(@max(new_pos, self.pos), self.src.len);
        var i = self.pos;
        while (i < end) : (i += 1) {
            if (self.src[i] == '\n') self.line += 1;
        }
        self.pos = end;
    }

    fn advance(self: *Parser, n: usize) void {
        self.advanceTo(self.pos + n);
    }

    fn skipTrivia(self: *Parser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == ';') {
                self.advance(1);
                continue;
            }
            if (c == '%' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '%') {
                if (self.pos + 2 < self.src.len and self.src[self.pos + 2] == '{') {
                    // Directive block `%%{ ... }%%`: skip to the closing marker.
                    if (mem.find(u8, self.src[self.pos + 3 ..], "}%%")) |rel| {
                        self.advanceTo(self.pos + 3 + rel + 3);
                    } else {
                        self.advanceTo(self.src.len);
                    }
                    continue;
                }
                // Comment to end of line; keep the newline for line tracking.
                var end = self.pos;
                while (end < self.src.len and self.src[end] != '\n') end += 1;
                self.advanceTo(end);
                continue;
            }
            break;
        }
    }

    fn nextStatement(self: *Parser) !?Stmt {
        self.skipTrivia();
        if (self.pos >= self.src.len) return null;
        const start = self.pos;
        const line = self.line;
        var i = self.pos;
        var depth: u32 = 0;
        var quote: u8 = 0;
        while (i < self.src.len) {
            const c = self.src[i];
            if (quote != 0) {
                if (c == '\\' and i + 1 < self.src.len) {
                    i += 2;
                    continue;
                }
                if (c == quote) quote = 0;
                i += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                quote = c;
                i += 1;
                continue;
            }
            if (c == '%' and i + 1 < self.src.len and self.src[i + 1] == '%' and depth == 0) {
                // Inline comment ends the statement; the rest of the line is trivia.
                const end = i;
                while (i < self.src.len and self.src[i] != '\n') i += 1;
                if (i < self.src.len) i += 1;
                self.advanceTo(i);
                return .{ .text = mem.trim(u8, self.src[start..end], " \t\r"), .line = line };
            }
            if (c == '[' or c == '(' or c == '{') {
                depth += 1;
                i += 1;
                continue;
            }
            if (c == ']' or c == ')' or c == '}') {
                if (depth > 0) depth -= 1;
                i += 1;
                continue;
            }
            if (depth == 0 and (c == ';' or c == '\n')) {
                const end = i;
                self.advanceTo(i + 1);
                return .{ .text = mem.trim(u8, self.src[start..end], " \t\r"), .line = line };
            }
            i += 1;
        }
        if (depth != 0 or quote != 0) return error.SyntaxError;
        self.advanceTo(self.src.len);
        return .{ .text = mem.trim(u8, self.src[start..], " \t\r"), .line = line };
    }

    fn parseHeader(self: *Parser) !void {
        self.skipTrivia();
        const keyword = "agentflow-beta";
        if (!mem.startsWith(u8, self.src[self.pos..], keyword)) return error.SyntaxError;
        self.advance(keyword.len);
        while (self.pos < self.src.len and
            (self.src[self.pos] == ' ' or self.src[self.pos] == '\t'))
        {
            self.advance(1);
        }
        var dir_text: []const u8 = "";
        if (self.pos < self.src.len and self.src[self.pos] != '\n' and
            self.src[self.pos] != '\r' and self.src[self.pos] != ';')
        {
            const start = self.pos;
            while (self.pos < self.src.len and !isWs(self.src[self.pos]) and
                self.src[self.pos] != ';')
            {
                self.advance(1);
            }
            dir_text = self.src[start..self.pos];
        }
        // Consume the rest of the header line/semicolon.
        while (self.pos < self.src.len and self.src[self.pos] != '\n' and
            self.src[self.pos] != ';')
        {
            self.advance(1);
        }
        if (dir_text.len > 0) {
            self.b.direction = Direction.fromRaw(dir_text) orelse return error.SyntaxError;
        }
    }

    fn parseStatement(self: *Parser, raw: []const u8, line: u32) !void {
        const s = mem.trim(u8, raw, " \t\r");
        if (s.len == 0) return;
        if (prefixKeyword(s, "accTitle")) {
            var p: usize = "accTitle".len;
            skipWsSlice(s, &p);
            if (p >= s.len or s[p] != ':') return error.SyntaxError;
            self.b.acc_title = mem.trim(u8, s[p + 1 ..], " \t");
            return;
        }
        if (prefixKeyword(s, "accDescr")) {
            var p: usize = "accDescr".len;
            skipWsSlice(s, &p);
            if (p < s.len and s[p] == ':') {
                self.b.acc_description = mem.trim(u8, s[p + 1 ..], " \t");
                return;
            }
            if (p < s.len and s[p] == '{') {
                const close = findClosing(s, p, '{', '}') orelse return error.SyntaxError;
                self.b.acc_description = mem.trim(u8, s[p + 1 .. close], " \t\r\n");
                return;
            }
            return error.SyntaxError;
        }
        if (wordIs(s, "end")) {
            if (mem.trim(u8, s[3..], " \t").len != 0) return error.SyntaxError;
            try self.closeScope(line);
            return;
        }
        if (wordIs(s, "flow")) {
            try self.parseFlowHeader(mem.trim(u8, s[4..], " \t"), line);
            return;
        }
        if (wordIs(s, "global")) {
            if (mem.trim(u8, s[6..], " \t").len != 0) return error.SyntaxError;
            try self.b.scopes.append(self.arena, .{ .kind = .global, .line = line });
            return;
        }
        if (wordIs(s, "connector")) {
            try self.parseConnector(mem.trim(u8, s[9..], " \t"), line);
            return;
        }
        if (wordIs(s, "direction")) {
            const rest = mem.trim(u8, s[9..], " \t");
            var end: usize = 0;
            while (end < rest.len and !isWs(rest[end])) end += 1;
            const dir = Direction.fromRaw(rest[0..end]) orelse return error.SyntaxError;
            if (self.b.scopes.items.len <= 1) self.b.direction = dir;
            return;
        }
        if (wordIs(s, "classDef")) {
            try self.parseClassDef(mem.trim(u8, s[8..], " \t"));
            return;
        }
        if (wordIs(s, "class")) {
            try self.parseClassAssign(mem.trim(u8, s[5..], " \t"));
            return;
        }
        if (wordIs(s, "style")) {
            try self.parseStyleAssign(mem.trim(u8, s[5..], " \t"));
            return;
        }
        if (wordIs(s, "linkStyle")) {
            try self.parseLinkStyle(mem.trim(u8, s[9..], " \t"), line);
            return;
        }
        if (wordIs(s, "click")) {
            return;
        }
        try self.parseVertexStatement(s, line);
    }

    fn parseClassDef(self: *Parser, rest: []const u8) !void {
        var p: usize = 0;
        skipWsSlice(rest, &p);
        const start = p;
        while (p < rest.len and !isWs(rest[p])) p += 1;
        if (p == start) return error.SyntaxError;
        const id = rest[start..p];
        skipWsSlice(rest, &p);
        const style_raw = mem.trim(u8, rest[p..], " \t");
        if (style_raw.len == 0) return error.SyntaxError;
        if (self.b.class_index.get(id)) |idx| {
            try self.b.classes.items[idx].styles.append(self.arena, style_raw);
            return;
        }
        var def: ClassDef = .{ .id = id };
        try def.styles.append(self.arena, style_raw);
        try self.b.classes.append(self.arena, def);
        try self.b.class_index.put(self.arena, id, @intCast(self.b.classes.items.len - 1));
    }

    fn parseClassAssign(self: *Parser, rest: []const u8) !void {
        var p: usize = 0;
        skipWsSlice(rest, &p);
        const id_start = p;
        while (p < rest.len and !isWs(rest[p])) p += 1;
        if (p == id_start) return error.SyntaxError;
        const ids = rest[id_start..p];
        skipWsSlice(rest, &p);
        const class_start = p;
        while (p < rest.len and !isWs(rest[p])) p += 1;
        if (p == class_start) return error.SyntaxError;
        const class = rest[class_start..p];
        skipWsSlice(rest, &p);
        if (p < rest.len) return error.SyntaxError;
        var it = mem.splitScalar(u8, ids, ',');
        while (it.next()) |raw_id| {
            const id = mem.trim(u8, raw_id, " \t");
            if (id.len == 0) continue;
            try self.b.class_assigns.append(self.arena, .{ .id = id, .class = class });
        }
    }

    fn parseStyleAssign(self: *Parser, rest: []const u8) !void {
        var p: usize = 0;
        skipWsSlice(rest, &p);
        const id_start = p;
        while (p < rest.len and !isWs(rest[p])) p += 1;
        if (p == id_start) return error.SyntaxError;
        const id = rest[id_start..p];
        skipWsSlice(rest, &p);
        const style_raw = mem.trim(u8, rest[p..], " \t");
        if (style_raw.len == 0) return error.SyntaxError;
        try self.b.style_assigns.append(self.arena, .{ .id = id, .style = style_raw });
    }

    fn parseLinkStyle(self: *Parser, rest: []const u8, line: u32) !void {
        var p: usize = 0;
        skipWsSlice(rest, &p);
        if (p >= rest.len) return error.SyntaxError;
        const token_start = p;
        while (p < rest.len and !isWs(rest[p])) p += 1;
        const target = rest[token_start..p];
        const is_default = mem.eql(u8, target, "default");
        if (!is_default) {
            // Validate the numeric list syntax; bounds are checked below.
            var nums = mem.splitScalar(u8, target, ',');
            while (nums.next()) |num_raw| {
                const num = mem.trim(u8, num_raw, " \t");
                if (num.len == 0) return error.SyntaxError;
                for (num) |c| if (!std.ascii.isDigit(c)) return error.SyntaxError;
            }
        }
        skipWsSlice(rest, &p);
        var curve: ?[]const u8 = null;
        if (p < rest.len and wordAt(rest, p, "interpolate")) {
            p += "interpolate".len;
            skipWsSlice(rest, &p);
            const curve_start = p;
            while (p < rest.len and !isWs(rest[p])) p += 1;
            if (p == curve_start) return error.SyntaxError;
            curve = rest[curve_start..p];
            skipWsSlice(rest, &p);
        }
        const style_raw = mem.trim(u8, rest[p..], " \t");
        if (is_default) {
            if (curve) |c| self.b.default_interpolate = c;
            if (style_raw.len > 0) self.b.default_link_style = style_raw;
            return;
        }
        var nums = mem.splitScalar(u8, target, ',');
        while (nums.next()) |num_raw| {
            const num = mem.trim(u8, num_raw, " \t");
            const idx = std.fmt.parseInt(usize, num, 10) catch return error.SyntaxError;
            if (idx >= self.b.edges.items.len) return error.SyntaxError;
            const edge = &self.b.edges.items[idx];
            if (curve) |c| edge.interpolate = c;
            if (style_raw.len > 0) try edge.styles.append(self.arena, style_raw);
        }
        _ = line;
    }

    fn parseFlowHeader(self: *Parser, rest: []const u8, line: u32) !void {
        var p: usize = 0;
        skipWsSlice(rest, &p);
        var id: []const u8 = "";
        var title: []const u8 = "";
        var entries: []MetaEntry = &.{};
        if (p < rest.len and rest[p] != '@') {
            const id_start = p;
            while (p < rest.len and !isWs(rest[p]) and rest[p] != '[' and rest[p] != '@') p += 1;
            id = rest[id_start..p];
            if (id.len == 0) return error.SyntaxError;
        }
        skipWsSlice(rest, &p);
        if (p < rest.len and rest[p] == '[') {
            title = try parseBracketLabel(rest, &p);
            skipWsSlice(rest, &p);
        }
        if (p < rest.len and rest[p] == '@' and p + 1 < rest.len and rest[p + 1] == '{') {
            entries = try self.parseMetaBlock(rest, &p, line);
            skipWsSlice(rest, &p);
        }
        if (p < rest.len) return error.SyntaxError;
        if (id.len == 0) {
            id = try self.arena.print("subGraph{d}", .{self.b.subgraph_counter});
            self.b.subgraph_counter += 1;
        }
        try self.b.removePlaceholder(id);
        try self.b.open_flow_ids.put(self.arena, id, {});
        var scope: Scope = .{
            .kind = .flow,
            .flow_id = id,
            .title = title,
            .line = line,
            .declaration_index = self.b.declaration_counter,
        };
        self.b.declaration_counter += 1;
        try Builder.mergeMeta(self.arena, &scope.metadata, entries);
        try self.b.scopes.append(self.arena, scope);
    }

    fn parseConnector(self: *Parser, rest: []const u8, line: u32) !void {
        var p: usize = 0;
        skipWsSlice(rest, &p);
        const id_start = p;
        while (p < rest.len and !isWs(rest[p]) and rest[p] != '[' and rest[p] != '@') p += 1;
        if (p == id_start) return error.SyntaxError;
        const id = rest[id_start..p];
        skipWsSlice(rest, &p);
        var title: ?[]const u8 = null;
        if (p < rest.len and rest[p] == '[') {
            title = try parseBracketLabel(rest, &p);
            skipWsSlice(rest, &p);
        }
        var entries: []MetaEntry = &.{};
        if (p < rest.len and rest[p] == '@' and p + 1 < rest.len and rest[p + 1] == '{') {
            entries = try self.parseMetaBlock(rest, &p, line);
            skipWsSlice(rest, &p);
        }
        if (p < rest.len) return error.SyntaxError;

        if (self.b.vertex_index.get(id)) |idx| {
            const v = &self.b.vertices.items[idx];
            v.is_connector = true;
            v.placeholder = false;
            if (title) |t| {
                if (t.len > 0) v.label = t;
            }
            if (v.label.len == 0) v.label = id;
            try Builder.mergeMeta(self.arena, &v.metadata, entries);
            if (!inList(self.b.connectors.items, id)) try self.b.connectors.append(self.arena, id);
        } else {
            var v: Vertex = .{
                .id = id,
                .label = if (title) |t| (if (t.len > 0) t else id) else id,
                .is_connector = true,
                .line = line,
            };
            try Builder.mergeMeta(self.arena, &v.metadata, entries);
            try self.b.vertices.append(self.arena, v);
            try self.b.vertex_index.put(self.arena, id, @intCast(self.b.vertices.items.len - 1));
            try self.b.connectors.append(self.arena, id);
        }
        try self.b.recordId(id);
    }

    fn closeScope(self: *Parser, line: u32) !void {
        if (self.b.scopes.items.len <= 1) return error.SyntaxError;
        const scope = self.b.scopes.pop() orelse return error.SyntaxError;
        switch (scope.kind) {
            .root => return error.SyntaxError,
            .flow => try self.closeFlow(scope, line),
            .global => try self.closeGlobal(scope),
        }
    }

    fn closeFlow(self: *Parser, scope: Scope, line: u32) !void {
        _ = line;
        var seen: StringMap(void) = .empty;
        var kept: std.ArrayList([]const u8) = .empty;
        for (scope.items.items) |id| {
            if (id.len == 0) continue;
            if (mem.eql(u8, id, scope.flow_id)) continue;
            if (self.b.global_nodes.contains(id)) continue;
            if (self.b.members.contains(id)) continue;
            if (seen.contains(id)) continue;
            try seen.put(self.arena, id, {});
            try kept.append(self.arena, id);
        }
        for (kept.items) |id| try self.b.members.put(self.arena, id, {});
        _ = self.b.open_flow_ids.remove(scope.flow_id);

        if (self.b.subgraph_index.get(scope.flow_id)) |idx| {
            const sg = &self.b.subgraphs.items[idx];
            var existing: StringMap(void) = .empty;
            for (sg.nodes) |id| try existing.put(self.arena, id, {});
            var merged: std.ArrayList([]const u8) = .empty;
            try merged.appendSlice(self.arena, sg.nodes);
            for (kept.items) |id| {
                if (existing.contains(id)) continue;
                try merged.append(self.arena, id);
            }
            sg.nodes = try merged.toOwnedSlice(self.arena);
            if (scope.title.len > 0) sg.title = scope.title;
            try Builder.mergeMeta(self.arena, &sg.metadata, scope.metadata.items);
            for (scope.classes.items) |c| try sg.classes.append(self.arena, c);
            for (scope.styles.items) |st| try sg.styles.append(self.arena, st);
        } else {
            const sg: Subgraph = .{
                .id = scope.flow_id,
                .title = scope.title,
                .metadata = scope.metadata,
                .classes = scope.classes,
                .styles = scope.styles,
                .nodes = try kept.toOwnedSlice(self.arena),
                .declaration_index = scope.declaration_index,
                .line = scope.line,
            };
            try self.b.subgraphs.append(self.arena, sg);
            try self.b.subgraph_index.put(
                self.arena,
                scope.flow_id,
                @intCast(self.b.subgraphs.items.len - 1),
            );
        }
        if (self.b.scopes.items.len > 1) {
            const parent = &self.b.scopes.items[self.b.scopes.items.len - 1];
            if (parent.kind != .root) try parent.items.append(self.arena, scope.flow_id);
        }
    }

    fn closeGlobal(self: *Parser, scope: Scope) !void {
        for (scope.items.items) |raw_id| {
            const id = mem.trim(u8, raw_id, " \t");
            if (id.len == 0) continue;
            try self.b.global_nodes.put(self.arena, id, {});
            _ = self.b.members.remove(id);
            for (self.b.subgraphs.items) |*sg| {
                var present = false;
                for (sg.nodes) |member| {
                    if (mem.eql(u8, member, id)) {
                        present = true;
                        break;
                    }
                }
                if (!present) continue;
                var filtered: std.ArrayList([]const u8) = .empty;
                for (sg.nodes) |member| {
                    if (!mem.eql(u8, member, id)) try filtered.append(self.arena, member);
                }
                sg.nodes = try filtered.toOwnedSlice(self.arena);
            }
        }
    }

    fn parseMetaBlock(self: *Parser, s: []const u8, p: *usize, line: u32) ![]MetaEntry {
        _ = line;
        if (p.* + 1 >= s.len or s[p.*] != '@' or s[p.* + 1] != '{') return error.SyntaxError;
        const start = p.* + 2;
        var i = start;
        var depth: u32 = 1;
        var quote: u8 = 0;
        while (i < s.len) {
            const c = s[i];
            if (quote != 0) {
                if (c == '\\' and i + 1 < s.len) {
                    i += 2;
                    continue;
                }
                if (c == quote) quote = 0;
                i += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                quote = c;
                i += 1;
                continue;
            }
            if (c == '{') {
                depth += 1;
            } else if (c == '}') {
                depth -= 1;
                if (depth == 0) break;
            }
            i += 1;
        }
        if (i >= s.len or depth != 0) return error.SyntaxError;
        const body = s[start..i];
        p.* = i + 1;
        return self.parseMetadata(body);
    }

    fn parseMetadata(self: *Parser, body: []const u8) ![]MetaEntry {
        var out: std.ArrayList(MetaEntry) = .empty;
        var i: usize = 0;
        while (i < body.len) {
            while (i < body.len and (isWs(body[i]) or body[i] == ',')) i += 1;
            if (i >= body.len) break;
            const seg_start = i;
            var j = i;
            var quote: u8 = 0;
            var depth: u32 = 0;
            while (j < body.len) : (j += 1) {
                const c = body[j];
                if (quote != 0) {
                    if (c == '\\' and j + 1 < body.len) {
                        j += 1;
                        continue;
                    }
                    if (c == quote) quote = 0;
                    continue;
                }
                if (c == '"' or c == '\'') {
                    quote = c;
                    continue;
                }
                if (c == '[' or c == '{' or c == '(') {
                    depth += 1;
                    continue;
                }
                if (c == ']' or c == '}' or c == ')') {
                    if (depth > 0) depth -= 1;
                    continue;
                }
                if (c == '^') return error.SyntaxError;
                if (depth == 0 and (c == ',' or c == '\n' or c == '\r')) break;
            }
            const segment = mem.trim(u8, body[seg_start..j], " \t\r\n");
            i = if (j < body.len) j + 1 else j;
            if (segment.len == 0) continue;
            const colon = findKeyColon(segment) orelse {
                if (segment[0] == '-') continue;
                return error.SyntaxError;
            };
            var key = mem.trim(u8, segment[0..colon], " \t");
            if (key.len == 0) return error.SyntaxError;
            if (key[0] == '-') continue;
            key = stripQuotes(key);
            if (isPrototypeKey(key)) continue;
            const raw_value = mem.trim(u8, segment[colon + 1 ..], " \t");
            const value = try self.metadataValue(raw_value);
            var updated = false;
            for (out.items) |*existing| {
                if (mem.eql(u8, existing.key, key)) {
                    existing.value = value;
                    updated = true;
                    break;
                }
            }
            if (!updated) try out.append(self.arena, .{ .key = key, .value = value });
        }
        return out.toOwnedSlice(self.arena);
    }

    fn metadataValue(self: *Parser, raw: []const u8) ![]const u8 {
        if (raw.len == 0) return "";
        if (raw[0] == '"') {
            var out: std.ArrayList(u8) = .empty;
            var i: usize = 1;
            var closed = false;
            while (i < raw.len) {
                if (raw[i] == '\\' and i + 1 < raw.len) {
                    i += 1;
                    try out.append(self.arena, raw[i]);
                    i += 1;
                    continue;
                }
                if (raw[i] == '"') {
                    closed = true;
                    i += 1;
                    break;
                }
                try out.append(self.arena, raw[i]);
                i += 1;
            }
            if (!closed) return error.SyntaxError;
            return out.items;
        }
        if (raw[0] == '\'') {
            const close = mem.findScalar(u8, raw[1..], '\'') orelse return error.SyntaxError;
            return raw[1 .. 1 + close];
        }
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] == '^') return error.SyntaxError;
        }
        return raw;
    }

    fn parseNodeSpec(self: *Parser, s: []const u8, p: *usize, line: u32) !NodeSpec {
        skipWsSlice(s, p);
        const id_start = p.*;
        while (p.* < s.len and isIdChar(s, p.*)) p.* += 1;
        if (p.* == id_start) return error.SyntaxError;
        var spec: NodeSpec = .{ .id = s[id_start..p.*], .line = line };
        if (p.* < s.len) {
            const c = s[p.*];
            if (c == '[') {
                try self.parseSquareShape(s, p, &spec);
            } else if (c == '(') {
                try self.parseParenShape(s, p, &spec);
            } else if (c == '{') {
                try self.parseBraceShape(s, p, &spec);
            } else if (c == '>') {
                const close = findClosing(s, p.*, '>', ']') orelse return error.SyntaxError;
                spec.label = stripQuotes(mem.trim(u8, s[p.* + 1 .. close], " \t"));
                spec.syntax_shape = "odd";
                spec.has_label_syntax = true;
                p.* = close + 1;
            }
        }
        while (p.* < s.len) {
            if (s[p.*] == '@' and p.* + 1 < s.len and s[p.* + 1] == '{') {
                const entries = try self.parseMetaBlock(s, p, line);
                try spec.metadata.appendSlice(self.arena, entries);
                spec.has_metadata = true;
                continue;
            }
            if (p.* + 3 <= s.len and mem.eql(u8, s[p.* .. p.* + 3], ":::")) {
                p.* += 3;
                const class_start = p.*;
                while (p.* < s.len and isClassChar(s[p.*])) p.* += 1;
                if (p.* == class_start) return error.SyntaxError;
                try spec.classes.append(self.arena, s[class_start..p.*]);
                continue;
            }
            break;
        }
        return spec;
    }

    fn parseSquareShape(self: *Parser, s: []const u8, p: *usize, spec: *NodeSpec) !void {
        _ = self;
        const start = p.*;
        if (start + 1 < s.len) {
            const second = s[start + 1];
            if (second == '[') {
                const close = mem.find(u8, s[start + 2 ..], "]]") orelse return error.SyntaxError;
                spec.label = stripQuotes(mem.trim(u8, s[start + 2 .. start + 2 + close], " \t"));
                spec.syntax_shape = "subroutine";
                spec.has_label_syntax = true;
                p.* = start + 2 + close + 2;
                return;
            }
            if (second == '(') {
                const close = mem.find(u8, s[start + 2 ..], ")]") orelse return error.SyntaxError;
                spec.label = stripQuotes(mem.trim(u8, s[start + 2 .. start + 2 + close], " \t"));
                spec.syntax_shape = "cylinder";
                spec.has_label_syntax = true;
                p.* = start + 2 + close + 2;
                return;
            }
            if (second == '|') {
                const close = findClosing(s, start, '[', ']') orelse return error.SyntaxError;
                const inner = s[start + 2 .. close];
                if (mem.findScalar(u8, inner, '|')) |pipe| {
                    spec.label = stripQuotes(mem.trim(u8, inner[pipe + 1 ..], " \t"));
                } else {
                    spec.label = stripQuotes(mem.trim(u8, inner, " \t"));
                }
                spec.syntax_shape = "rect";
                spec.has_label_syntax = true;
                p.* = close + 1;
                return;
            }
            if (second == '/' or second == '\\') {
                const close = findClosing(s, start, '[', ']') orelse return error.SyntaxError;
                if (close <= start + 2) return error.SyntaxError;
                const term = s[close - 1];
                if (term != '/' and term != '\\') return error.SyntaxError;
                spec.label = stripQuotes(mem.trim(u8, s[start + 2 .. close - 1], " \t"));
                spec.syntax_shape = if (second == '/')
                    (if (term == '/') "lean-right" else "trapezoid")
                else
                    (if (term == '/') "lean_left" else "inv_trapezoid");
                spec.has_label_syntax = true;
                p.* = close + 1;
                return;
            }
        }
        const close = findClosing(s, start, '[', ']') orelse return error.SyntaxError;
        spec.label = stripQuotes(mem.trim(u8, s[start + 1 .. close], " \t"));
        spec.syntax_shape = "square";
        spec.has_label_syntax = true;
        p.* = close + 1;
    }

    fn parseParenShape(self: *Parser, s: []const u8, p: *usize, spec: *NodeSpec) !void {
        _ = self;
        const start = p.*;
        if (mem.startsWith(u8, s[start..], "(((")) {
            const close = mem.find(u8, s[start + 3 ..], ")))") orelse return error.SyntaxError;
            spec.label = stripQuotes(mem.trim(u8, s[start + 3 .. start + 3 + close], " \t"));
            spec.syntax_shape = "doublecircle";
            spec.has_label_syntax = true;
            p.* = start + 3 + close + 3;
            return;
        }
        if (mem.startsWith(u8, s[start..], "((")) {
            const close = mem.find(u8, s[start + 2 ..], "))") orelse return error.SyntaxError;
            spec.label = stripQuotes(mem.trim(u8, s[start + 2 .. start + 2 + close], " \t"));
            spec.syntax_shape = "circle";
            spec.has_label_syntax = true;
            p.* = start + 2 + close + 2;
            return;
        }
        if (mem.startsWith(u8, s[start..], "(-")) {
            const close = mem.find(u8, s[start + 2 ..], "-)") orelse return error.SyntaxError;
            spec.label = stripQuotes(mem.trim(u8, s[start + 2 .. start + 2 + close], " \t"));
            spec.syntax_shape = "ellipse";
            spec.has_label_syntax = true;
            p.* = start + 2 + close + 2;
            return;
        }
        if (mem.startsWith(u8, s[start..], "([")) {
            const close = mem.find(u8, s[start + 2 ..], "])") orelse return error.SyntaxError;
            spec.label = stripQuotes(mem.trim(u8, s[start + 2 .. start + 2 + close], " \t"));
            spec.syntax_shape = "stadium";
            spec.has_label_syntax = true;
            p.* = start + 2 + close + 2;
            return;
        }
        const close = findClosing(s, start, '(', ')') orelse return error.SyntaxError;
        spec.label = stripQuotes(mem.trim(u8, s[start + 1 .. close], " \t"));
        spec.syntax_shape = "round";
        spec.has_label_syntax = true;
        p.* = close + 1;
    }

    fn parseBraceShape(self: *Parser, s: []const u8, p: *usize, spec: *NodeSpec) !void {
        _ = self;
        const start = p.*;
        if (mem.startsWith(u8, s[start..], "{{")) {
            const close = mem.find(u8, s[start + 2 ..], "}}") orelse return error.SyntaxError;
            spec.label = stripQuotes(mem.trim(u8, s[start + 2 .. start + 2 + close], " \t"));
            spec.syntax_shape = "hexagon";
            spec.has_label_syntax = true;
            p.* = start + 2 + close + 2;
            return;
        }
        const close = findClosing(s, start, '{', '}') orelse return error.SyntaxError;
        spec.label = stripQuotes(mem.trim(u8, s[start + 1 .. close], " \t"));
        spec.syntax_shape = "diamond";
        spec.has_label_syntax = true;
        p.* = close + 1;
    }

    fn parseNodeGroup(self: *Parser, s: []const u8, p: *usize, line: u32) ![]NodeSpec {
        var list: std.ArrayList(NodeSpec) = .empty;
        while (true) {
            const spec = try self.parseNodeSpec(s, p, line);
            try list.append(self.arena, spec);
            skipWsSlice(s, p);
            if (p.* < s.len and s[p.*] == '&') {
                p.* += 1;
                skipWsSlice(s, p);
                continue;
            }
            break;
        }
        return list.toOwnedSlice(self.arena);
    }

    fn tryParseLink(self: *Parser, s: []const u8, p: *usize, line: u32) !?Link {
        _ = self;
        _ = line;
        skipWsSlice(s, p);
        if (p.* >= s.len) return null;
        var edge_id: ?[]const u8 = null;
        var q = p.*;
        if (s[q] != '-') {
            var id_end = q;
            while (id_end < s.len and !isWs(s[id_end]) and s[id_end] != '@' and s[id_end] != '&') {
                id_end += 1;
            }
            if (id_end > q and id_end < s.len and s[id_end] == '@') {
                var r = id_end + 1;
                skipWsSlice(s, &r);
                if (r < s.len and (s[r] == '-' or s[r] == '.')) {
                    edge_id = s[q..id_end];
                    q = r;
                } else {
                    return null;
                }
            } else {
                return null;
            }
        }
        if (q >= s.len or s[q] != '-') return null;
        // Dotted reference link: -\.+- (the leading '-' is followed by a dot).
        if (q + 1 < s.len and s[q + 1] == '.') {
            var r = q + 2;
            while (r < s.len and s[r] == '.') r += 1;
            if (r >= s.len or s[r] != '-') return error.SyntaxError;
            const dots = r - q - 1;
            p.* = r + 1;
            skipWsSlice(s, p);
            return .{
                .id = edge_id,
                .kind = .reference,
                .arrow = .open,
                .dotted = true,
                .length = clampLength(dots),
            };
        }
        var r = q;
        while (r < s.len and s[r] == '-') r += 1;
        const dashes = r - q;
        if (dashes < 2) return null;
        if (r < s.len and (s[r] == '>' or s[r] == 'x')) {
            const arrow: Arrow = if (s[r] == '>') .point else .cross;
            p.* = r + 1;
            skipWsSlice(s, p);
            return .{
                .id = edge_id,
                .kind = if (arrow == .cross) .failure else .sequence,
                .arrow = arrow,
                .dotted = false,
                .length = clampLength(dashes - 1),
            };
        }
        // Split form: `-- label -->` / `-- label --x`.
        var k = r;
        var quote: u8 = 0;
        var label_end: ?usize = null;
        var final_arrow: Arrow = .point;
        var final_len: u8 = 1;
        var final_after: usize = 0;
        while (k < s.len) {
            const c = s[k];
            if (quote != 0) {
                if (c == quote) quote = 0;
                k += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                quote = c;
                k += 1;
                continue;
            }
            if (c == '-') {
                var e = k;
                while (e < s.len and s[e] == '-') e += 1;
                if (e - k >= 2 and e < s.len and (s[e] == '>' or s[e] == 'x')) {
                    label_end = k;
                    final_arrow = if (s[e] == '>') .point else .cross;
                    final_len = clampLength(e - k - 1);
                    final_after = e + 1;
                    break;
                }
                k = e;
                continue;
            }
            k += 1;
        }
        const end = label_end orelse return error.SyntaxError;
        const raw_label = mem.trim(u8, s[r..end], " \t");
        const label = stripQuotes(raw_label);
        p.* = final_after;
        skipWsSlice(s, p);
        return .{
            .id = edge_id,
            .kind = if (final_arrow == .cross) .failure else .sequence,
            .arrow = final_arrow,
            .dotted = false,
            .length = final_len,
            .label = label,
            .label_type = .text,
        };
    }

    fn parseVertexStatement(self: *Parser, s: []const u8, line: u32) !void {
        var p: usize = 0;
        var current = try self.parseNodeGroup(s, &p, line);
        var link_opt = try self.tryParseLink(s, &p, line);
        if (link_opt == null) {
            skipWsSlice(s, &p);
            if (p < s.len) return error.SyntaxError;
            for (current) |*spec| {
                try self.b.recordId(spec.id);
                try self.applyNodeSpec(spec, line);
            }
            return;
        }
        while (link_opt) |link| {
            for (current) |*spec| {
                try self.b.recordId(spec.id);
                try self.applyNodeSpec(spec, line);
            }
            skipWsSlice(s, &p);
            if (p >= s.len) return error.SyntaxError;
            const target = try self.parseNodeGroup(s, &p, line);
            for (target) |*spec| {
                try self.b.recordId(spec.id);
                try self.applyNodeSpec(spec, line);
            }
            const last_start = current[current.len - 1].id;
            const first_end = target[0].id;
            for (current) |src| {
                for (target) |dst| {
                    const named = link.id != null and mem.eql(u8, src.id, last_start) and
                        mem.eql(u8, dst.id, first_end);
                    try self.addEdge(src.id, dst.id, link, named, line);
                }
            }
            current = target;
            link_opt = try self.tryParseLink(s, &p, line);
        }
        skipWsSlice(s, &p);
        if (p < s.len) return error.SyntaxError;
    }

    fn applyNodeSpec(self: *Parser, spec: *NodeSpec, line: u32) !void {
        const id = spec.id;
        // Flow / subgraph target (standalone attachment, or an endpoint naming
        // a container).
        if (self.b.open_flow_ids.contains(id) or self.b.subgraph_index.contains(id)) {
            if (spec.has_metadata) {
                for (self.b.scopes.items) |*scope| {
                    if (scope.kind == .flow and mem.eql(u8, scope.flow_id, id)) {
                        try Builder.mergeMeta(self.arena, &scope.metadata, spec.metadata.items);
                    }
                }
                if (self.b.subgraph_index.get(id)) |idx| {
                    try Builder.mergeMeta(
                        self.arena,
                        &self.b.subgraphs.items[idx].metadata,
                        spec.metadata.items,
                    );
                }
            }
            return;
        }
        // Edge metadata attachment (`e1@{ ... }` after `a e1@--> b`).
        if (spec.has_metadata and !spec.has_label_syntax and self.b.edge_index.get(id) != null) {
            const edge = &self.b.edges.items[self.b.edge_index.get(id).?];
            try Builder.mergeMeta(self.arena, &edge.metadata, spec.metadata.items);
            return;
        }
        if (self.b.vertex_index.get(id)) |idx| {
            const v = &self.b.vertices.items[idx];
            if (spec.has_label_syntax) {
                v.label = spec.label;
                v.label_type = .text;
                if (spec.syntax_shape) |sh| v.syntax_shape = sh;
                v.placeholder = false;
            }
            if (spec.has_metadata) {
                try self.applyVertexMetadata(v, spec.metadata.items, !v.is_connector);
                v.placeholder = false;
            }
            for (spec.classes.items) |class| {
                try v.classes.append(self.arena, class);
            }
            return;
        }
        const label = if (spec.has_label_syntax) spec.label else id;
        var v: Vertex = .{
            .id = id,
            .label = label,
            .label_type = .text,
            .syntax_shape = spec.syntax_shape,
            .line = line,
            .placeholder = !spec.has_label_syntax and !spec.has_metadata and
                spec.classes.items.len == 0,
        };
        if (spec.has_metadata) {
            try self.applyVertexMetadata(&v, spec.metadata.items, true);
            v.placeholder = false;
        }
        for (spec.classes.items) |class| {
            try v.classes.append(self.arena, class);
        }
        try self.b.vertices.append(self.arena, v);
        try self.b.vertex_index.put(self.arena, id, @intCast(self.b.vertices.items.len - 1));
    }

    fn applyVertexMetadata(
        self: *Parser,
        v: *Vertex,
        entries: []const MetaEntry,
        validate_shape: bool,
    ) !void {
        try Builder.mergeMeta(self.arena, &v.metadata, entries);
        for (entries) |entry| {
            if (mem.eql(u8, entry.key, "shape")) {
                if (validate_shape) v.authored_shape = entry.value;
            } else if (mem.eql(u8, entry.key, "label")) {
                v.label = entry.value;
            } else if (mem.eql(u8, entry.key, "labelType")) {
                if (mem.eql(u8, entry.value, "markdown")) {
                    v.label_type = .markdown;
                } else if (mem.eql(u8, entry.value, "string")) {
                    v.label_type = .string;
                } else if (mem.eql(u8, entry.value, "text")) {
                    v.label_type = .text;
                }
            }
        }
    }

    fn addEdge(
        self: *Parser,
        start: []const u8,
        end: []const u8,
        link: Link,
        named: bool,
        line: u32,
    ) !void {
        var id: []const u8 = undefined;
        var is_user = false;
        if (named and link.id != null and !self.b.edge_index.contains(link.id.?)) {
            id = link.id.?;
            is_user = true;
        } else {
            id = try self.arena.print("L_{s}_{s}_{d}", .{ start, end, self.b.edges.items.len });
        }
        const edge: Edge = .{
            .id = id,
            .is_user_defined_id = is_user,
            .start = start,
            .end = end,
            .kind = link.kind,
            .arrow = link.arrow,
            .dotted = link.dotted,
            .length = link.length,
            .label = link.label,
            .label_type = link.label_type,
            .line = line,
        };
        try self.b.edges.append(self.arena, edge);
        const idx: u32 = @intCast(self.b.edges.items.len - 1);
        if (!self.b.edge_index.contains(id)) try self.b.edge_index.put(self.arena, id, idx);
    }
};

fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn skipWsSlice(s: []const u8, p: *usize) void {
    while (p.* < s.len and isWs(s[p.*])) p.* += 1;
}

fn isIdChar(s: []const u8, i: usize) bool {
    const c = s[i];
    if (std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80) return true;
    if (c == '.') return true;
    if (c == '-') {
        if (i + 1 >= s.len) return false;
        const next = s[i + 1];
        return !(next == '-' or next == '.' or next == '>');
    }
    return false;
}

fn isClassChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn wordIs(s: []const u8, word: []const u8) bool {
    if (!mem.startsWith(u8, s, word)) return false;
    if (s.len == word.len) return true;
    return isWs(s[word.len]);
}

fn wordAt(s: []const u8, start: usize, word: []const u8) bool {
    if (!mem.startsWith(u8, s[start..], word)) return false;
    const after = start + word.len;
    return after == s.len or isWs(s[after]);
}

fn prefixKeyword(s: []const u8, word: []const u8) bool {
    if (!mem.startsWith(u8, s, word)) return false;
    if (s.len == word.len) return true;
    const c = s[word.len];
    return isWs(c) or c == ':';
}

fn stripQuotes(raw: []const u8) []const u8 {
    const t = mem.trim(u8, raw, " \t");
    if (t.len >= 2 and t[0] == t[t.len - 1] and (t[0] == '"' or t[0] == '\'')) {
        return t[1 .. t.len - 1];
    }
    return t;
}

fn clampLength(n: usize) u8 {
    if (n < 1) return 1;
    if (n > 10) return 10;
    return @intCast(n);
}

/// Find the matching close delimiter starting at `start` (`s[start]` is the
/// opening character), respecting single/double quotes. Returns the index of
/// the closing character or null.
fn findClosing(s: []const u8, start: usize, open: u8, close: u8) ?usize {
    var i = start;
    var depth: u32 = 0;
    var quote: u8 = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (quote != 0) {
            if (c == '\\' and i + 1 < s.len) {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            continue;
        }
        if (c == open) {
            depth += 1;
        } else if (c == close) {
            if (depth <= 1) return i;
            depth -= 1;
        }
    }
    return null;
}

fn parseBracketLabel(s: []const u8, p: *usize) ![]const u8 {
    if (p.* >= s.len or s[p.*] != '[') return error.SyntaxError;
    const close = findClosing(s, p.*, '[', ']') orelse return error.SyntaxError;
    const inner = stripQuotes(mem.trim(u8, s[p.* + 1 .. close], " \t"));
    p.* = close + 1;
    return inner;
}

fn findKeyColon(segment: []const u8) ?usize {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < segment.len) : (i += 1) {
        const c = segment[i];
        if (quote != 0) {
            if (c == '\\' and i + 1 < segment.len) {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '"' or c == '\'') {
            quote = c;
            continue;
        }
        if (c == ':') return i;
    }
    return null;
}

fn addDiagnostic(b: *Builder, diag: Diagnostic) !void {
    try b.diagnostics.append(b.arena, diag);
}

fn finalizeAssignments(b: *Builder) !void {
    for (b.class_assigns.items) |assign| {
        if (b.vertex_index.get(assign.id)) |idx| {
            try b.vertices.items[idx].classes.append(b.arena, assign.class);
            continue;
        }
        if (b.edge_index.get(assign.id)) |idx| {
            try b.edges.items[idx].classes.append(b.arena, assign.class);
            continue;
        }
        if (b.subgraph_index.get(assign.id)) |idx| {
            try b.subgraphs.items[idx].classes.append(b.arena, assign.class);
        }
    }
    for (b.style_assigns.items) |assign| {
        if (b.vertex_index.get(assign.id)) |idx| {
            try b.vertices.items[idx].styles.append(b.arena, assign.style);
            continue;
        }
        if (b.edge_index.get(assign.id)) |idx| {
            try b.edges.items[idx].styles.append(b.arena, assign.style);
            continue;
        }
        if (b.subgraph_index.get(assign.id)) |idx| {
            try b.subgraphs.items[idx].styles.append(b.arena, assign.style);
        }
    }
}

fn normalizeShapes(b: *Builder) !void {
    for (b.vertices.items) |*v| {
        if (v.is_connector) {
            v.shape = "connector";
            v.kind = .connector;
            continue;
        }
        const authored = v.authored_shape orelse v.syntax_shape;
        if (authored) |raw| {
            if (!lowerShapeNameOk(raw) or !isKnownShapeName(raw)) return error.SyntaxError;
            const resolved = resolveShapeAlias(raw);
            if (mem.eql(u8, resolved, "rect") or mem.eql(u8, resolved, "squareRect")) {
                v.shape = "roundedRect";
            } else if (inList(&removed_shapes, resolved)) {
                const msg = try b.arena.print(
                    "shape \"{s}\" was removed in v0.8.1, using \"roundedRect\"",
                    .{resolved},
                );
                try addDiagnostic(b, .{
                    .id = .shape_removed,
                    .severity = .@"error",
                    .message = msg,
                    .node_id = v.id,
                    .line = v.line,
                });
                v.shape = "roundedRect";
            } else if (!inList(&allowed_shapes, resolved)) {
                const msg = try b.arena.print(
                    "shape \"{s}\" is not supported, using \"roundedRect\"",
                    .{resolved},
                );
                try addDiagnostic(b, .{
                    .id = .shape_unsupported,
                    .severity = .warning,
                    .message = msg,
                    .node_id = v.id,
                    .line = v.line,
                });
                v.shape = "roundedRect";
            } else {
                v.shape = resolved;
            }
        } else {
            v.shape = "roundedRect";
        }
        v.kind = kindForShape(v.shape);
    }
}

fn computeParents(b: *Builder) !void {
    var i: usize = b.subgraphs.items.len;
    while (i > 0) {
        i -= 1;
        const sg = &b.subgraphs.items[i];
        for (sg.nodes) |id| {
            if (b.subgraph_index.get(id)) |child_idx| {
                if (child_idx != i and child_idx >= i) {
                    var current: ?[]const u8 = sg.id;
                    var hops: usize = 0;
                    var closes = false;
                    while (current != null and hops <= b.subgraphs.items.len) : (hops += 1) {
                        if (mem.eql(u8, current.?, id)) {
                            closes = true;
                            break;
                        }
                        current = b.parent_of.get(current.?);
                    }
                    if (closes) {
                        const msg = try b.arena.print(
                            "Container \"{s}\" cannot contain \"{s}\" because " ++
                                "\"{s}\" already contains it. The nesting that would " ++
                                "close the loop is dropped.",
                            .{ sg.id, id, id },
                        );
                        try addDiagnostic(b, .{
                            .id = .containment_violation,
                            .severity = .warning,
                            .message = msg,
                            .node_id = id,
                            .line = sg.line,
                        });
                        continue;
                    }
                }
            }
            try b.parent_of.put(b.arena, id, sg.id);
        }
    }
}

/// Parse preprocessed agentflow text into an arena-owned model.
///
/// All slices and lists in the model point into `arena` or borrow `text`; both
/// must outlive the model. Malformed syntax returns `error.SyntaxError`.
pub fn parse(arena: Allocator, text: []const u8) !Model {
    var b: Builder = .{ .arena = arena };
    try b.scopes.append(arena, .{ .kind = .root });
    var p: Parser = .{ .arena = arena, .src = text, .b = b };
    try p.parseHeader();
    while (try p.nextStatement()) |stmt| {
        try p.parseStatement(stmt.text, stmt.line);
    }
    if (p.b.scopes.items.len != 1) return error.SyntaxError;
    b = p.b;
    try finalizeAssignments(&b);
    try normalizeShapes(&b);
    try computeParents(&b);
    const vertices = try b.vertices.toOwnedSlice(arena);
    const edges = try b.edges.toOwnedSlice(arena);
    const subgraphs = try b.subgraphs.toOwnedSlice(arena);
    const classes = try b.classes.toOwnedSlice(arena);
    const connectors = try b.connectors.toOwnedSlice(arena);
    const diagnostics = try b.diagnostics.toOwnedSlice(arena);
    return .{
        .direction = b.direction,
        .vertices = vertices,
        .edges = edges,
        .subgraphs = subgraphs,
        .classes = classes,
        .connectors = connectors,
        .diagnostics = diagnostics,
        .acc_title = b.acc_title,
        .acc_description = b.acc_description,
        .default_link_style = b.default_link_style,
        .default_interpolate = b.default_interpolate,
        .vertex_index = b.vertex_index,
        .edge_index = b.edge_index,
        .subgraph_index = b.subgraph_index,
        .class_index = b.class_index,
        .parent_of = b.parent_of,
    };
}

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------
//
// Layout is hierarchical: visible `flow` containers become cluster boxes and
// are laid out recursively. Each container lays out its direct children —
// leaf vertices/connectors, collapsed flows, and nested cluster boxes — as
// layered-graph nodes, so sibling boxes never overlap and unrelated nodes
// cannot fall inside a cluster frame. Edges are routed at the lowest common
// ancestor level of their collapsed-resolved endpoints: inside a flow when
// both endpoints belong to it, at root between top-level clusters/leaves,
// and as a short container edge when one endpoint is the flow itself.

const cluster_pad_x: f32 = 20;
const cluster_pad_bottom: f32 = 16;
const title_gap: f32 = 14;
const empty_cluster_min_w: f32 = 80;
const collapsed_dash = [_]f32{ 4, 3 };
const dotted_dash = [_]f32{ 3, 4 };

const Bounds = struct {
    min_x: f32 = math.inf(f32),
    min_y: f32 = math.inf(f32),
    max_x: f32 = -math.inf(f32),
    max_y: f32 = -math.inf(f32),
    any: bool = false,

    fn addPoint(self: *Bounds, p: Point) void {
        if (!p.isFinite()) return;
        self.any = true;
        self.min_x = @min(self.min_x, p.x);
        self.min_y = @min(self.min_y, p.y);
        self.max_x = @max(self.max_x, p.x);
        self.max_y = @max(self.max_y, p.y);
    }

    fn addRect(self: *Bounds, r: Rect) void {
        if (!r.isFinite()) return;
        self.addPoint(.{ .x = r.x, .y = r.y });
        self.addPoint(.{ .x = r.x + r.w, .y = r.y + r.h });
    }

    fn addOps(self: *Bounds, ops: []const PathOp) void {
        for (ops) |op| switch (op) {
            .move_to => |p| self.addPoint(p),
            .line_to => |p| self.addPoint(p),
            .quad_to => |q| {
                self.addPoint(q.ctrl);
                self.addPoint(q.to);
            },
            .cubic_to => |c| {
                self.addPoint(c.c1);
                self.addPoint(c.c2);
                self.addPoint(c.to);
            },
            .arc_to => |a| {
                self.addPoint(.{ .x = a.to.x - a.rx, .y = a.to.y - a.ry });
                self.addPoint(.{ .x = a.to.x + a.rx, .y = a.to.y + a.ry });
            },
            .close => {},
        };
    }

    fn addText(self: *Bounds, t: *const scene.Text, measurer: text_mod.TextMeasurer) void {
        if (!t.pos.isFinite()) return;
        const width = measurer.width(t.text, t.size, .{});
        const x0 = switch (t.anchor) {
            .start => t.pos.x,
            .middle => t.pos.x - width / 2,
            .end => t.pos.x - width,
        };
        const y0 = switch (t.baseline) {
            .middle => t.pos.y - t.size / 2,
            .top => t.pos.y,
            .bottom => t.pos.y - t.size,
            .alphabetic => t.pos.y - t.size * 0.8,
        };
        self.addPoint(.{ .x = x0, .y = y0 });
        self.addPoint(.{ .x = x0 + width, .y = y0 + t.size });
    }

    fn addItem(self: *Bounds, item: *const scene.Item, measurer: text_mod.TextMeasurer) void {
        switch (item.*) {
            .rect => |r| self.addRect(r.rect),
            .ellipse => |e| self.addRect(e.rect),
            .path => |p| self.addOps(p.ops),
            .text => |*t| self.addText(t, measurer),
        }
    }

    fn addItems(self: *Bounds, items: []const scene.Item, measurer: text_mod.TextMeasurer) void {
        for (items) |*item| self.addItem(item, measurer);
    }
};

const EntityKind = enum { vertex, collapsed };

const Entity = struct {
    id: []const u8,
    kind: EntityKind,
    vertex_index: u32 = 0,
    subgraph_index: u32 = 0,
    style: fstyle.Style = .empty,
    font_size: f32 = 16,
    label: labels.Label = .empty,
    shape: []const u8 = "roundedRect",
    size: graph.Size = .{ .w = 0, .h = 0 },
};

const AssignKind = enum { pair, self_loop, container };
const ContainerSide = enum { child_to_container, container_to_child };

const EdgeAssign = struct {
    model_edge: u32,
    kind: AssignKind,
    child_id: []const u8 = "",
    a_id: []const u8 = "",
    b_id: []const u8 = "",
    side: ContainerSide = .child_to_container,
};

const Output = struct {
    clusters: std.ArrayList(scene.Item) = .empty,
    edges: std.ArrayList(scene.Item) = .empty,
    nodes: std.ArrayList(scene.Item) = .empty,
    labels: std.ArrayList(scene.Item) = .empty,
    width: f32 = 0,
    height: f32 = 0,
};

const Child = struct {
    id: []const u8,
    is_cluster: bool,
    entity_index: u32 = 0,
    subgraph_index: u32 = 0,
    out: ?Output = null,
    size: graph.Size = .{ .w = 0, .h = 0 },
    rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
};

const Work = struct {
    arena: Allocator,
    model: *const Model,
    opts: Options,
    theme: theme_mod.Theme,
    measurer: text_mod.TextMeasurer,
    direction: graph.Direction,

    hidden: StringMap(void) = .empty,
    hidden_list: std.ArrayList([]const u8) = .empty,
    owner: StringMap([]const u8) = .empty,
    collapsed_into: StringMap([]const u8) = .empty,
    walked: StringMap(void) = .empty,
    sub_by_id: StringMap(u32) = .empty,

    entities: std.ArrayList(Entity) = .empty,
    entity_index: StringMap(u32) = .empty,
    level_edges: StringMap(std.ArrayList(EdgeAssign)) = .empty,
};

fn styleOf(
    arena: Allocator,
    model: *const Model,
    theme: theme_mod.Theme,
    classes: []const []const u8,
    styles: []const []const u8,
) !fstyle.Style {
    var result: fstyle.Style = .empty;
    for (classes) |class| {
        if (model.findClassDef(class)) |def| {
            try fstyle.apply(arena, &result, def.styles.items, theme.font_size);
        }
    }
    try fstyle.apply(arena, &result, styles, theme.font_size);
    return result;
}

fn graphDirection(d: Direction) graph.Direction {
    return switch (d) {
        .TB => .TB,
        .BT => .BT,
        .LR => .LR,
        .RL => .RL,
    };
}

fn mapCollapse(w: *Work) !void {
    for (w.model.subgraphs, 0..) |sg, si| {
        try w.sub_by_id.put(w.arena, sg.id, @intCast(si));
        if (!sg.isCollapsed()) continue;
        if (w.hidden.contains(sg.id)) continue;
        var pending: std.ArrayList([]const u8) = .empty;
        try pending.append(w.arena, sg.id);
        while (pending.pop()) |container_id| {
            const container = w.model.findSubgraph(container_id) orelse continue;
            for (container.nodes) |child| {
                if (mem.eql(u8, child, sg.id)) continue;
                if (w.hidden.contains(child)) continue;
                try w.hidden.put(w.arena, child, {});
                try w.hidden_list.append(w.arena, child);
                try w.owner.put(w.arena, child, sg.id);
                if (!w.walked.contains(child)) try pending.append(w.arena, child);
            }
        }
        try w.walked.put(w.arena, sg.id, {});
    }
    for (w.hidden_list.items) |id| {
        var path: std.ArrayList([]const u8) = .empty;
        var top = w.owner.get(id) orelse continue;
        while (true) {
            if (w.collapsed_into.get(top)) |known| {
                top = known;
                break;
            }
            const up = w.owner.get(top) orelse break;
            try path.append(w.arena, top);
            top = up;
        }
        for (path.items) |p| try w.collapsed_into.put(w.arena, p, top);
        try w.collapsed_into.put(w.arena, id, top);
    }
}

fn resolvedId(w: *const Work, id: []const u8) []const u8 {
    return w.collapsed_into.get(id) orelse id;
}

fn isVisibleSubgraph(w: *const Work, sg: *const Subgraph) bool {
    return !sg.isCollapsed() and !w.hidden.contains(sg.id);
}

fn isVisibleSubgraphId(w: *const Work, id: []const u8) bool {
    const idx = w.sub_by_id.get(id) orelse return false;
    return isVisibleSubgraph(w, &w.model.subgraphs[idx]);
}

fn prepareEntity(
    w: *Work,
    id: []const u8,
    kind: EntityKind,
    vertex_index: u32,
    subgraph_index: u32,
) !void {
    var ent: Entity = .{
        .id = id,
        .kind = kind,
        .vertex_index = vertex_index,
        .subgraph_index = subgraph_index,
    };
    var label_text: []const u8 = "";
    var label_type: LabelType = .text;
    switch (kind) {
        .vertex => {
            const v = &w.model.vertices[vertex_index];
            ent.style = try styleOf(w.arena, w.model, w.theme, v.classes.items, v.styles.items);
            ent.font_size = fstyle.fontSize(w.theme, ent.style);
            ent.shape = v.shape;
            label_text = v.label;
            label_type = v.label_type;
        },
        .collapsed => {
            const sg = &w.model.subgraphs[subgraph_index];
            ent.style = try styleOf(w.arena, w.model, w.theme, sg.classes.items, sg.styles.items);
            ent.font_size = fstyle.fontSize(w.theme, ent.style);
            ent.shape = "collapsedGroup";
            label_text = if (sg.title.len > 0) sg.title else sg.id;
        },
    }
    const label = try labels.prepare(
        w.arena,
        label_text,
        label_type,
        ent.font_size,
        w.theme.label_line_height,
        w.measurer,
    );
    ent.label = label;
    const fshape = if (kind == .collapsed)
        flowchart_model.Shape.collapsed_group
    else
        flowchartShape(ent.shape);
    const size = shapes.size(fshape, .{
        .max_line_w = label.max_w,
        .line_count = label.lineCount(),
        .line_h = label.line_h,
    });
    ent.size = .{ .w = @max(size.w, 1), .h = @max(size.h, 1) };
    try w.entities.append(w.arena, ent);
    try w.entity_index.put(w.arena, id, @intCast(w.entities.items.len - 1));
}

fn buildEntities(w: *Work) !void {
    // Collapsed visible flows become nodes; hidden ones are represented by
    // their outermost collapsed ancestor.
    for (w.model.subgraphs, 0..) |*sg, si| {
        if (!sg.isCollapsed()) continue;
        if (w.hidden.contains(sg.id)) continue;
        try prepareEntity(w, sg.id, .collapsed, 0, @intCast(si));
    }
    for (w.model.vertices, 0..) |v, vi| {
        if (w.model.subgraph_index.contains(v.id)) continue;
        if (w.hidden.contains(v.id)) continue;
        try prepareEntity(w, v.id, .vertex, @intCast(vi), 0);
    }
}

/// Parent of a visible entity or container in the containment tree; null at
/// root. Hidden links collapse to the nearest visible container.
fn parentOfNode(w: *const Work, id: []const u8) ?[]const u8 {
    var current = w.model.parentOf(id);
    var hops: usize = 0;
    while (current) |parent| : (hops += 1) {
        if (hops > w.model.subgraphs.len + 2) return null;
        if (w.sub_by_id.get(parent)) |idx| {
            const sg = &w.model.subgraphs[idx];
            if (isVisibleSubgraph(w, sg)) return parent;
        }
        current = w.model.parentOf(parent);
    }
    return null;
}

fn isVisibleNodeId(w: *const Work, id: []const u8) bool {
    if (w.entity_index.contains(id)) return true;
    return isVisibleSubgraphId(w, id);
}

fn addAssign(w: *Work, level: ?[]const u8, assign: EdgeAssign) !void {
    const key = level orelse "";
    if (!w.level_edges.contains(key)) {
        const list: std.ArrayList(EdgeAssign) = .empty;
        try w.level_edges.put(w.arena, key, list);
    }
    const list = w.level_edges.getPtr(key).?;
    try list.append(w.arena, assign);
}

fn assignEdge(w: *Work, edge_index: u32) !void {
    const edge = &w.model.edges[edge_index];
    const s = resolvedId(w, edge.start);
    const t = resolvedId(w, edge.end);
    if (mem.eql(u8, s, t) and !mem.eql(u8, edge.start, edge.end)) return;
    if (!isVisibleNodeId(w, s) or !isVisibleNodeId(w, t)) return;

    if (mem.eql(u8, s, t)) {
        const level = parentOfNode(w, s);
        try addAssign(w, level, .{
            .model_edge = edge_index,
            .kind = .self_loop,
            .child_id = s,
        });
        return;
    }

    var up_s: std.ArrayList([]const u8) = .empty;
    var up_t: std.ArrayList([]const u8) = .empty;
    var current: ?[]const u8 = s;
    var hops: usize = 0;
    while (current) |cur| : (hops += 1) {
        try up_s.append(w.arena, cur);
        if (hops > w.model.subgraphs.len + 4) break;
        current = parentOfNode(w, cur);
    }
    current = t;
    hops = 0;
    while (current) |cur| : (hops += 1) {
        try up_t.append(w.arena, cur);
        if (hops > w.model.subgraphs.len + 4) break;
        current = parentOfNode(w, cur);
    }
    const ns = up_s.items.len;
    const nt = up_t.items.len;
    var prefix: usize = 0;
    const min_len = @min(ns, nt);
    while (prefix < min_len and
        mem.eql(u8, up_s.items[ns - 1 - prefix], up_t.items[nt - 1 - prefix])) : (prefix += 1)
    {}
    if (prefix == 0) {
        try addAssign(w, null, .{
            .model_edge = edge_index,
            .kind = .pair,
            .a_id = up_s.items[ns - 1],
            .b_id = up_t.items[nt - 1],
        });
        return;
    }
    const lca = up_s.items[ns - prefix];
    const s_is_lca = prefix == ns;
    const t_is_lca = prefix == nt;
    const child_s: []const u8 = if (s_is_lca) "" else up_s.items[ns - prefix - 1];
    const child_t: []const u8 = if (t_is_lca) "" else up_t.items[nt - prefix - 1];
    if (isVisibleSubgraphId(w, lca)) {
        if (s_is_lca or t_is_lca) {
            try addAssign(w, lca, .{
                .model_edge = edge_index,
                .kind = .container,
                .child_id = if (s_is_lca) child_t else child_s,
                .side = if (s_is_lca) .container_to_child else .child_to_container,
            });
        } else {
            try addAssign(w, lca, .{
                .model_edge = edge_index,
                .kind = .pair,
                .a_id = child_s,
                .b_id = child_t,
            });
        }
    } else {
        try addAssign(w, null, .{
            .model_edge = edge_index,
            .kind = .pair,
            .a_id = up_s.items[ns - 1],
            .b_id = up_t.items[nt - 1],
        });
    }
}

fn collectChildren(w: *const Work, container: ?[]const u8) ![]Child {
    var list: std.ArrayList(Child) = .empty;
    if (container) |cid| {
        const sg = w.model.findSubgraph(cid) orelse return list.toOwnedSlice(w.arena);
        for (sg.nodes) |member| {
            const parent = parentOfNode(w, member) orelse continue;
            if (!mem.eql(u8, parent, cid)) continue;
            if (w.sub_by_id.get(member)) |si| {
                const child_sg = &w.model.subgraphs[si];
                if (w.hidden.contains(member)) continue;
                if (child_sg.isCollapsed()) {
                    if (w.entity_index.get(member)) |ei| {
                        try list.append(w.arena, .{
                            .id = member,
                            .is_cluster = false,
                            .entity_index = ei,
                            .subgraph_index = @intCast(si),
                        });
                    }
                } else {
                    try list.append(w.arena, .{
                        .id = member,
                        .is_cluster = true,
                        .subgraph_index = @intCast(si),
                    });
                }
            } else if (w.entity_index.get(member)) |ei| {
                try list.append(w.arena, .{
                    .id = member,
                    .is_cluster = false,
                    .entity_index = ei,
                });
            }
        }
        return list.toOwnedSlice(w.arena);
    }
    // Root: top-level visible non-collapsed flows (reverse completion order,
    // then entities in declaration order whose owner is root).
    var si: usize = w.model.subgraphs.len;
    while (si > 0) {
        si -= 1;
        const sg = &w.model.subgraphs[si];
        if (!isVisibleSubgraph(w, sg)) continue;
        if (parentOfNode(w, sg.id) != null) continue;
        try list.append(w.arena, .{
            .id = sg.id,
            .is_cluster = true,
            .subgraph_index = @intCast(si),
        });
    }
    for (w.entities.items, 0..) |ent, ei| {
        if (parentOfNode(w, ent.id) != null) continue;
        try list.append(w.arena, .{
            .id = ent.id,
            .is_cluster = false,
            .entity_index = @intCast(ei),
        });
    }
    return list.toOwnedSlice(w.arena);
}

fn rectCenter(r: Rect) Point {
    return .{ .x = r.x + r.w / 2, .y = r.y + r.h / 2 };
}

fn rayBoundary(rect: Rect, from_center: Point, dir: Point) Point {
    if (!(dir.x != 0 or dir.y != 0)) return from_center;
    const hw = rect.w / 2;
    const hh = rect.h / 2;
    var t = math.inf(f32);
    if (dir.x != 0) t = @min(t, hw / @abs(dir.x));
    if (dir.y != 0) t = @min(t, hh / @abs(dir.y));
    if (!math.isFinite(t)) return from_center;
    return .{
        .x = math.clamp(from_center.x + dir.x * t, rect.x, rect.x + rect.w),
        .y = math.clamp(from_center.y + dir.y * t, rect.y, rect.y + rect.h),
    };
}

fn fallbackDir(w: *const Work) Point {
    return switch (w.direction) {
        .TB => .{ .x = 0, .y = 1 },
        .BT => .{ .x = 0, .y = -1 },
        .LR => .{ .x = 1, .y = 0 },
        .RL => .{ .x = -1, .y = 0 },
    };
}

fn normalizeDir(d: Point, fallback: Point) Point {
    const len = @sqrt(d.x * d.x + d.y * d.y);
    if (!(len > 1e-6)) return fallback;
    return .{ .x = d.x / len, .y = d.y / len };
}

fn polylineMidpoint(points: []const Point) Point {
    if (points.len == 0) return .{ .x = 0, .y = 0 };
    if (points.len == 1) return points[0];
    var total: f32 = 0;
    for (points[1..], 1..) |p, i| {
        const q = points[i - 1];
        total += @sqrt((p.x - q.x) * (p.x - q.x) + (p.y - q.y) * (p.y - q.y));
    }
    if (!(total > 1e-6)) return points[points.len / 2];
    var target = total / 2;
    for (points[1..], 1..) |p, i| {
        const q = points[i - 1];
        const len = @sqrt((p.x - q.x) * (p.x - q.x) + (p.y - q.y) * (p.y - q.y));
        if (target <= len and len > 0) {
            const t = target / len;
            return .{ .x = q.x + (p.x - q.x) * t, .y = q.y + (p.y - q.y) * t };
        }
        target -= len;
    }
    return points[points.len - 1];
}

fn edgeStyleOf(w: *Work, edge: *const Edge) !fstyle.Style {
    var result: fstyle.Style = .empty;
    if (w.model.default_link_style) |def| {
        try fstyle.apply(w.arena, &result, &.{def}, w.theme.font_size);
    }
    for (edge.classes.items) |class| {
        if (w.model.findClassDef(class)) |def| {
            try fstyle.apply(w.arena, &result, def.styles.items, w.theme.font_size);
        }
    }
    try fstyle.apply(w.arena, &result, edge.styles.items, w.theme.font_size);
    return result;
}

fn edgePaint(kind: EdgeKind, st: fstyle.Style, theme: theme_mod.Theme) Paint {
    const base_stroke: Color = switch (kind) {
        .failure => theme.@"error",
        else => theme.line_color,
    };
    const base_dash: []const f32 = if (kind == .reference) &dotted_dash else &.{};
    return .{
        .fill = null,
        .stroke = if (st.stroke_none) null else (st.stroke orelse base_stroke),
        .stroke_width = st.stroke_width orelse @max(theme.stroke_width, 1.0),
        .dash = st.dash orelse base_dash,
        .opacity = st.opacity orelse 1.0,
        .line_cap = .round,
        .line_join = .round,
    };
}

fn appendPath(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    ops: []const PathOp,
    paint: Paint,
) !void {
    const owned = try arena.dupe(PathOp, ops);
    try items.append(arena, .{ .path = .{ .ops = owned, .paint = paint } });
}

fn appendArrowhead(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    tip: Point,
    prev: Point,
    color: Color,
) !void {
    const dx = tip.x - prev.x;
    const dy = tip.y - prev.y;
    const len = @sqrt(dx * dx + dy * dy);
    if (!(len > 1e-6)) return;
    const ux = dx / len;
    const uy = dy / len;
    const px = -uy;
    const py = ux;
    const bx = tip.x - ux * 10;
    const by = tip.y - uy * 10;
    const ops = [_]PathOp{
        .{ .move_to = tip },
        .{ .line_to = .{ .x = bx + px * 4.5, .y = by + py * 4.5 } },
        .{ .line_to = .{ .x = bx - px * 4.5, .y = by - py * 4.5 } },
        .close,
    };
    try appendPath(arena, items, &ops, .{
        .fill = color,
        .stroke = color,
        .stroke_width = 1.0,
        .line_join = .round,
    });
}

fn appendCross(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    tip: Point,
    color: Color,
) !void {
    const s: f32 = 5;
    const ops = [_]PathOp{
        .{ .move_to = .{ .x = tip.x - s, .y = tip.y - s } },
        .{ .line_to = .{ .x = tip.x + s, .y = tip.y + s } },
        .{ .move_to = .{ .x = tip.x - s, .y = tip.y + s } },
        .{ .line_to = .{ .x = tip.x + s, .y = tip.y - s } },
    };
    try appendPath(arena, items, &ops, .{
        .fill = null,
        .stroke = color,
        .stroke_width = 2.0,
        .line_cap = .round,
    });
}

fn emitEdgeLabel(
    w: *Work,
    items: *std.ArrayList(scene.Item),
    raw: []const u8,
    label_type: LabelType,
    pos: Point,
    color: Color,
    font_size: f32,
) !void {
    const label = try labels.prepare(
        w.arena,
        raw,
        label_type,
        font_size,
        w.theme.label_line_height,
        w.measurer,
    );
    if (label.lines.len == 0) return;
    const n: f32 = @floatFromInt(label.lines.len);
    const total_h = n * label.line_h;
    const box: Rect = .{
        .x = pos.x - label.max_w / 2 - 4,
        .y = pos.y - total_h / 2 - 2,
        .w = label.max_w + 8,
        .h = total_h + 4,
    };
    const bg = w.theme.label_background;
    try items.append(w.arena, .{ .rect = .{
        .rect = box,
        .radius = 2,
        .paint = .{ .fill = bg, .stroke = null },
    } });
    var y = pos.y - (n - 1) * label.line_h / 2;
    for (label.lines) |line| {
        try items.append(w.arena, .{ .text = .{
            .pos = .{ .x = pos.x, .y = y },
            .text = line,
            .size = font_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = color,
        } });
        y += label.line_h;
    }
}

fn emitSelfLoop(
    w: *Work,
    edge: *const Edge,
    rect: Rect,
    shape: flowchart_model.Shape,
    st: fstyle.Style,
    edge_items: *std.ArrayList(scene.Item),
    label_items: *std.ArrayList(scene.Item),
) !void {
    const paint = edgePaint(edge.kind, st, w.theme);
    const color = paint.stroke orelse w.theme.line_color;
    const cy = rect.y + rect.h / 2;
    const out_x = rect.x + rect.w + 24;
    const start = shapes.boundary(shape, rect, .{ .x = out_x, .y = cy - 10 });
    const end = shapes.boundary(shape, rect, .{ .x = out_x, .y = cy + 10 });
    const c2: Point = .{ .x = out_x, .y = cy + 28 };
    const ops = [_]PathOp{
        .{ .move_to = start },
        .{ .cubic_to = .{
            .c1 = .{ .x = out_x, .y = cy - 28 },
            .c2 = c2,
            .to = end,
        } },
    };
    try appendPath(w.arena, edge_items, &ops, paint);
    if (edge.arrow == .point) {
        try appendArrowhead(w.arena, edge_items, end, c2, color);
    } else if (edge.arrow == .cross) {
        try appendCross(w.arena, edge_items, end, color);
    }
    if (edge.label.len > 0) {
        const label_size = @max(w.theme.font_size * 0.875, 1);
        try emitEdgeLabel(
            w,
            label_items,
            edge.label,
            edge.label_type,
            .{ .x = out_x + 4, .y = cy },
            fstyle.textColor(st, w.theme.primary_text),
            label_size,
        );
    }
}

fn emitEdgePath(
    w: *Work,
    edge: *const Edge,
    points: []const Point,
    st: fstyle.Style,
    edge_items: *std.ArrayList(scene.Item),
    label_items: *std.ArrayList(scene.Item),
    loop_rect: ?Rect,
    loop_shape: ?flowchart_model.Shape,
) !void {
    if (points.len >= 2 and !(points.len == 2 and points[0].x == points[1].x and
        points[0].y == points[1].y))
    {
        const paint = edgePaint(edge.kind, st, w.theme);
        const color = paint.stroke orelse w.theme.line_color;
        var ops: std.ArrayList(PathOp) = .empty;
        try ops.append(w.arena, .{ .move_to = points[0] });
        for (points[1..]) |p| try ops.append(w.arena, .{ .line_to = p });
        try appendPath(w.arena, edge_items, ops.items, paint);
        if (edge.arrow == .point) {
            const tip = points[points.len - 1];
            const prev = points[points.len - 2];
            try appendArrowhead(w.arena, edge_items, tip, prev, color);
        } else if (edge.arrow == .cross) {
            try appendCross(w.arena, edge_items, points[points.len - 1], color);
        }
        if (edge.label.len > 0) {
            const label_size = @max(w.theme.font_size * 0.875, 1);
            try emitEdgeLabel(
                w,
                label_items,
                edge.label,
                edge.label_type,
                polylineMidpoint(points),
                fstyle.textColor(st, w.theme.primary_text),
                label_size,
            );
        }
        return;
    }
    if (loop_rect) |rect| {
        const shape = loop_shape orelse .rounded;
        try emitSelfLoop(w, edge, rect, shape, st, edge_items, label_items);
    }
}

fn drawEntity(
    w: *Work,
    ent: *const Entity,
    rect: Rect,
    node_items: *std.ArrayList(scene.Item),
) !void {
    const fshape = if (ent.kind == .collapsed)
        flowchart_model.Shape.collapsed_group
    else
        flowchartShape(ent.shape);
    var paint: Paint = undefined;
    var text_color: Color = undefined;
    if (ent.kind == .collapsed) {
        paint = fstyle.clusterPaint(w.theme, ent.style);
        if (ent.style.dash == null) paint.dash = &collapsed_dash;
        text_color = fstyle.textColor(ent.style, w.theme.primary_text);
    } else {
        const v = &w.model.vertices[ent.vertex_index];
        paint = fstyle.nodePaint(w.theme, ent.style);
        if (v.is_connector) {
            if (ent.style.fill == null and !ent.style.fill_none) paint.fill = w.theme.tertiary;
            if (ent.style.stroke == null and !ent.style.stroke_none) {
                paint.stroke = w.theme.secondary_border;
            }
        }
        text_color = fstyle.textColor(ent.style, w.theme.primary_text);
    }
    try shapes.emit(w.arena, node_items, fshape, rect, paint, w.theme.radius);
    const n: f32 = @floatFromInt(ent.label.lines.len);
    var y = rect.y + rect.h / 2 - (n - 1) * ent.label.line_h / 2;
    for (ent.label.lines) |line| {
        try node_items.append(w.arena, .{ .text = .{
            .pos = .{ .x = rect.x + rect.w / 2, .y = y },
            .text = line,
            .size = ent.font_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = text_color,
        } });
        y += ent.label.line_h;
    }
}

fn childIndexMap(w: *const Work, children: []const Child) !StringMap(u32) {
    var map: StringMap(u32) = .empty;
    for (children, 0..) |child, i| {
        try map.put(w.arena, child.id, @intCast(i));
    }
    return map;
}

const DeferredContainerEdge = struct {
    model_edge: u32,
    child_index: u32,
    side: ContainerSide,
};

const GraphEdgePlan = struct {
    model_edge: u32,
    from_child: u32,
    to_child: u32,
    self_loop: bool,
};

fn childShape(w: *const Work, child: Child) flowchart_model.Shape {
    if (child.is_cluster) return .rect;
    const ent = w.entities.items[child.entity_index];
    if (ent.kind == .collapsed) return .collapsed_group;
    return flowchartShape(ent.shape);
}

/// Snap a routed polyline's first and last points from the node bounding box
/// to the actual shape outline, so arrowheads touch the drawn boundary.
fn snapRouteEndpoints(
    w: *const Work,
    pts: []Point,
    from_child: Child,
    to_child: Child,
) void {
    if (pts.len < 2) return;
    const last = pts.len - 1;
    pts[0] = shapes.boundary(childShape(w, from_child), from_child.rect, pts[1]);
    pts[last] = shapes.boundary(childShape(w, to_child), to_child.rect, pts[last - 1]);
}

fn containerSegment(
    w: *const Work,
    frame: Rect,
    child: Child,
    side: ContainerSide,
) struct { a: Point, b: Point } {
    const fc = rectCenter(frame);
    const cc = rectCenter(child.rect);
    const fallback = fallbackDir(w);
    const dir = normalizeDir(.{ .x = cc.x - fc.x, .y = cc.y - fc.y }, fallback);
    const border = rayBoundary(frame, fc, dir);
    const child_edge = shapes.boundary(childShape(w, child), child.rect, border);
    return switch (side) {
        .child_to_container => .{ .a = child_edge, .b = border },
        .container_to_child => .{ .a = border, .b = child_edge },
    };
}

fn translateOp(op: *PathOp, dx: f32, dy: f32) void {
    switch (op.*) {
        .move_to => |*p| {
            p.x += dx;
            p.y += dy;
        },
        .line_to => |*p| {
            p.x += dx;
            p.y += dy;
        },
        .quad_to => |*q| {
            q.ctrl.x += dx;
            q.ctrl.y += dy;
            q.to.x += dx;
            q.to.y += dy;
        },
        .cubic_to => |*c| {
            c.c1.x += dx;
            c.c1.y += dy;
            c.c2.x += dx;
            c.c2.y += dy;
            c.to.x += dx;
            c.to.y += dy;
        },
        .arc_to => |*a| {
            a.to.x += dx;
            a.to.y += dy;
        },
        .close => {},
    }
}

fn translateItems(items: []scene.Item, dx: f32, dy: f32) void {
    for (items) |*item| switch (item.*) {
        .rect => {
            item.rect.rect.x += dx;
            item.rect.rect.y += dy;
        },
        .ellipse => {
            item.ellipse.rect.x += dx;
            item.ellipse.rect.y += dy;
        },
        .path => {
            const ops: []PathOp = @constCast(item.path.ops);
            for (ops) |*op| translateOp(op, dx, dy);
        },
        .text => {
            item.text.pos.x += dx;
            item.text.pos.y += dy;
        },
    };
}

fn translateOutput(out: *Output, dx: f32, dy: f32) void {
    translateItems(out.clusters.items, dx, dy);
    translateItems(out.edges.items, dx, dy);
    translateItems(out.nodes.items, dx, dy);
    translateItems(out.labels.items, dx, dy);
}

fn appendOutput(w: *Work, dst: *Output, src: *Output) !void {
    try dst.clusters.appendSlice(w.arena, src.clusters.items);
    try dst.edges.appendSlice(w.arena, src.edges.items);
    try dst.nodes.appendSlice(w.arena, src.nodes.items);
    try dst.labels.appendSlice(w.arena, src.labels.items);
}

const spacing_mode = struct { node: f32, rank: f32 };

fn baseSpacing(w: *const Work) spacing_mode {
    const node = if (math.isFinite(w.theme.node_spacing) and w.theme.node_spacing > 0)
        w.theme.node_spacing
    else
        50;
    const rank = if (math.isFinite(w.theme.rank_spacing) and w.theme.rank_spacing > 0)
        w.theme.rank_spacing
    else
        50;
    return .{ .node = node, .rank = rank };
}

fn layoutLevel(w: *Work, container: ?[]const u8) !Output {
    var out: Output = .{};
    const children = try collectChildren(w, container);
    const spacing = baseSpacing(w);

    // 1. Recursively lay out nested flow clusters and size leaf entities.
    for (children) |*child| {
        if (child.is_cluster) {
            const child_out = try layoutLevel(w, child.id);
            child.out = child_out;
            child.size = .{ .w = @max(child_out.width, 1), .h = @max(child_out.height, 1) };
        } else {
            child.size = w.entities.items[child.entity_index].size;
        }
    }

    const child_map = try childIndexMap(w, children);
    const assigns: []const EdgeAssign = if (w.level_edges.get(container orelse "")) |list|
        list.items
    else
        &.{};

    var node_inputs: std.ArrayList(graph.NodeInput) = .empty;
    try node_inputs.ensureTotalCapacity(w.arena, children.len);
    for (children) |child| {
        try node_inputs.append(w.arena, .{ .size = child.size });
    }

    var graph_inputs: std.ArrayList(graph.EdgeInput) = .empty;
    var graph_plans: std.ArrayList(GraphEdgePlan) = .empty;
    var deferred: std.ArrayList(DeferredContainerEdge) = .empty;
    for (assigns) |assign| {
        switch (assign.kind) {
            .pair => {
                const a_idx = child_map.get(assign.a_id) orelse continue;
                const b_idx = child_map.get(assign.b_id) orelse continue;
                if (a_idx == b_idx) continue;
                const len = w.model.edges[assign.model_edge].length;
                try graph_inputs.append(w.arena, .{
                    .from = a_idx,
                    .to = b_idx,
                    .min_len = @max(@min(len, 10), 1),
                });
                try graph_plans.append(w.arena, .{
                    .model_edge = assign.model_edge,
                    .from_child = a_idx,
                    .to_child = b_idx,
                    .self_loop = false,
                });
            },
            .self_loop => {
                const idx = child_map.get(assign.child_id) orelse continue;
                try graph_inputs.append(w.arena, .{ .from = idx, .to = idx, .min_len = 1 });
                try graph_plans.append(w.arena, .{
                    .model_edge = assign.model_edge,
                    .from_child = idx,
                    .to_child = idx,
                    .self_loop = true,
                });
            },
            .container => {
                const idx = child_map.get(assign.child_id) orelse continue;
                try deferred.append(w.arena, .{
                    .model_edge = assign.model_edge,
                    .child_index = idx,
                    .side = assign.side,
                });
            },
        }
    }

    const result = try graph.layout(
        w.arena,
        node_inputs.items,
        graph_inputs.items,
        .{
            .direction = w.direction,
            .node_spacing = spacing.node,
            .rank_spacing = spacing.rank,
            .max_sweeps = 8,
        },
    );
    for (children, 0..) |*child, i| {
        if (i < result.nodes.len) {
            const place = result.nodes[i];
            child.rect = .{ .x = place.x, .y = place.y, .w = place.w, .h = place.h };
        }
    }

    // 2. Move nested cluster items into this level's coordinate space.
    for (children) |*child| {
        if (child.out) |*child_out| {
            translateOutput(child_out, child.rect.x, child.rect.y);
            try appendOutput(w, &out, child_out);
        }
    }

    // 3. Emit edges routed between direct children.
    for (graph_plans.items, 0..) |plan, gi| {
        const edge = &w.model.edges[plan.model_edge];
        const st = try edgeStyleOf(w, edge);
        var pts: std.ArrayList(Point) = .empty;
        if (gi < result.routes.len) {
            for (result.routes[gi].points) |gp| {
                try pts.append(w.arena, .{ .x = gp.x, .y = gp.y });
            }
        }
        const from_child = children[plan.from_child];
        const to_child = children[plan.to_child];
        if (!plan.self_loop) snapRouteEndpoints(w, pts.items, from_child, to_child);
        const loop_rect: ?Rect = if (plan.self_loop) from_child.rect else null;
        const loop_shape: ?flowchart_model.Shape = if (plan.self_loop)
            childShape(w, from_child)
        else
            null;
        try emitEdgePath(
            w,
            edge,
            pts.items,
            st,
            &out.edges,
            &out.labels,
            loop_rect,
            loop_shape,
        );
    }

    // 4. Draw leaf entities at their placements.
    for (children) |*child| {
        if (child.is_cluster) continue;
        const ent = &w.entities.items[child.entity_index];
        try drawEntity(w, ent, child.rect, &out.nodes);
    }

    // 5. Bounds for this level's content (before the container frame).
    var content: Bounds = .{};
    content.addItems(out.clusters.items, w.measurer);
    content.addItems(out.edges.items, w.measurer);
    content.addItems(out.nodes.items, w.measurer);
    content.addItems(out.labels.items, w.measurer);

    const container_id = container orelse return out;
    const sg = w.model.findSubgraph(container_id) orelse return out;
    const style = try styleOf(w.arena, w.model, w.theme, sg.classes.items, sg.styles.items);
    const font_size = fstyle.fontSize(w.theme, style);
    const title_text = if (sg.title.len > 0) sg.title else sg.id;
    const title = try labels.prepare(
        w.arena,
        title_text,
        .text,
        font_size,
        w.theme.label_line_height,
        w.measurer,
    );
    const title_h = if (title.lines.len > 0)
        @as(f32, @floatFromInt(title.lines.len)) * title.line_h + title_gap
    else
        cluster_pad_bottom;

    var frame: Rect = undefined;
    if (content.any) {
        frame = .{
            .x = content.min_x - cluster_pad_x,
            .y = content.min_y - title_h,
            .w = (content.max_x - content.min_x) + 2 * cluster_pad_x,
            .h = (content.max_y - content.min_y) + title_h + cluster_pad_bottom,
        };
    } else {
        frame = .{
            .x = 0,
            .y = 0,
            .w = @max(title.max_w + 2 * cluster_pad_x, empty_cluster_min_w),
            .h = title_h + cluster_pad_bottom + 12,
        };
    }
    const dx = -frame.x;
    const dy = -frame.y;
    translateOutput(&out, dx, dy);
    for (children) |*child| {
        child.rect.x += dx;
        child.rect.y += dy;
    }
    const local_frame: Rect = .{ .x = 0, .y = 0, .w = frame.w, .h = frame.h };

    // Own frame and title go first in the cluster layer (outer before inner).
    var own_clusters: Output = .{};
    const paint = fstyle.clusterPaint(w.theme, style);
    try own_clusters.clusters.append(w.arena, .{ .rect = .{
        .rect = local_frame,
        .radius = w.theme.radius,
        .paint = paint,
    } });
    if (title.lines.len > 0) {
        const color = fstyle.textColor(style, w.theme.primary_text);
        var ty = 7 + title.line_h / 2;
        for (title.lines) |line| {
            try own_clusters.clusters.append(w.arena, .{ .text = .{
                .pos = .{ .x = frame.w / 2, .y = ty },
                .text = line,
                .size = font_size,
                .anchor = .middle,
                .baseline = .middle,
                .color = color,
            } });
            ty += title.line_h;
        }
    }
    var merged: Output = .{};
    try appendOutput(w, &merged, &own_clusters);
    try appendOutput(w, &merged, &out);
    out = merged;

    // Container edges run between the child box and the frame border.
    for (deferred.items) |item| {
        if (item.child_index >= children.len) continue;
        const child = children[item.child_index];
        const seg = containerSegment(w, local_frame, child, item.side);
        const edge = &w.model.edges[item.model_edge];
        const st = try edgeStyleOf(w, edge);
        const pts = [_]Point{ seg.a, seg.b };
        try emitEdgePath(w, edge, &pts, st, &out.edges, &out.labels, null, null);
    }

    out.width = frame.w;
    out.height = frame.h;
    return out;
}

fn opFinite(op: PathOp) bool {
    return switch (op) {
        .move_to => |p| p.isFinite(),
        .line_to => |p| p.isFinite(),
        .quad_to => |q| q.ctrl.isFinite() and q.to.isFinite(),
        .cubic_to => |c| c.c1.isFinite() and c.c2.isFinite() and c.to.isFinite(),
        .arc_to => |a| a.to.isFinite() and math.isFinite(a.rx) and
            math.isFinite(a.ry) and math.isFinite(a.x_rotation),
        .close => true,
    };
}

fn paintFinite(paint: Paint) bool {
    if (!math.isFinite(paint.stroke_width) or !math.isFinite(paint.opacity)) return false;
    if (paint.fill) |fill| if (!math.isFinite(fill.a)) return false;
    if (paint.stroke) |stroke| if (!math.isFinite(stroke.a)) return false;
    for (paint.dash) |value| if (!math.isFinite(value)) return false;
    return true;
}

fn validateScene(items: []const scene.Item, view_box: Rect) !void {
    if (!view_box.isFinite()) return error.InvalidGeometry;
    if (!(view_box.w > 0) or !(view_box.h > 0)) return error.InvalidGeometry;
    for (items) |item| switch (item) {
        .rect => |r| {
            if (!r.rect.isFinite() or !paintFinite(r.paint)) return error.InvalidGeometry;
        },
        .ellipse => |e| {
            if (!e.rect.isFinite() or !paintFinite(e.paint)) return error.InvalidGeometry;
        },
        .path => |p| {
            for (p.ops) |op| if (!opFinite(op)) return error.InvalidGeometry;
            if (!paintFinite(p.paint)) return error.InvalidGeometry;
        },
        .text => |t| {
            if (!t.pos.isFinite() or !math.isFinite(t.size) or !math.isFinite(t.color.a)) {
                return error.InvalidGeometry;
            }
        },
    };
}

/// Lay out a parsed agentflow model into an allocator-free scene.
pub fn layout(arena: Allocator, model: *const Model, opts: Options) !scene.Scene {
    var w: Work = .{
        .arena = arena,
        .model = model,
        .opts = opts,
        .theme = opts.theme,
        .measurer = opts.measurer,
        .direction = graphDirection(model.direction),
    };
    try mapCollapse(&w);
    try buildEntities(&w);
    for (model.edges, 0..) |_, ei| {
        try assignEdge(&w, @intCast(ei));
    }

    const out = try layoutLevel(&w, null);
    const total = out.clusters.items.len + out.edges.items.len +
        out.nodes.items.len + out.labels.items.len;
    const items = try arena.alloc(scene.Item, total);
    var cursor: usize = 0;
    for ([_][]const scene.Item{
        out.clusters.items,
        out.edges.items,
        out.nodes.items,
        out.labels.items,
    }) |part| {
        @memcpy(items[cursor .. cursor + part.len], part);
        cursor += part.len;
    }

    var bounds: Bounds = .{};
    bounds.addItems(items, w.measurer);
    const padding = if (math.isFinite(w.theme.diagram_padding) and w.theme.diagram_padding >= 0)
        w.theme.diagram_padding
    else
        8.0;
    var view_box: Rect = .{ .x = 0, .y = 0, .w = 2 * padding, .h = 2 * padding };
    if (bounds.any) {
        const dx = padding - bounds.min_x;
        const dy = padding - bounds.min_y;
        translateItems(items, dx, dy);
        view_box = .{
            .x = 0,
            .y = 0,
            .w = @max((bounds.max_x - bounds.min_x) + 2 * padding, 1.0),
            .h = @max((bounds.max_y - bounds.min_y) + 2 * padding, 1.0),
        };
    }
    try validateScene(items, view_box);
    return .{
        .view_box = view_box,
        .items = items,
        .background = w.theme.background,
        .font_family = w.theme.font_family,
        .title = model.acc_title,
        .desc = model.acc_description,
    };
}

/// Parse preprocessed agentflow text and lay it out in one call.
pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    if (model.edges.len > opts.limits.max_edges) return error.TooManyEdges;
    return layout(arena, &model, opts);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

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

fn collectText(arena: Allocator, sc: *const scene.Scene) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (sc.items) |item| switch (item) {
        .text => |t| {
            if (t.text.len == 0) return error.EmptyTextItem;
            try out.appendSlice(arena, t.text);
            try out.append(arena, '\n');
        },
        else => {},
    };
    return out.toOwnedSlice(arena);
}

fn writeSvg(arena: Allocator, sc: *const scene.Scene) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(sc, &out.writer);
    return out.written();
}

fn checkScene(arena: Allocator, source: []const u8, opts: Options) ![]const u8 {
    const model = try parse(arena, source);
    const sc = try layout(arena, &model, opts);
    try testing.expect(sc.view_box.isFinite());
    try testing.expect(sc.view_box.w > 0 and sc.view_box.h > 0);
    _ = try collectText(arena, &sc);
    const bytes = try writeSvg(arena, &sc);
    try testing.expectStringStartsWith(bytes, "<svg ");
    try testing.expectStringEndsWith(bytes, "</svg>");
    try testing.expect(mem.find(u8, bytes, "NaN") == null);
    try testing.expect(mem.find(u8, bytes, "Infinity") == null);
    try testing.expect(mem.find(u8, bytes, "=-0") == null);
    try testing.expect(mem.find(u8, bytes, "-0.0") == null);
    return bytes;
}

fn labelAppears(haystack: []const u8, raw: []const u8) bool {
    var lines = mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line_raw| {
        const line = mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0) continue;
        if (mem.find(u8, haystack, line) != null) continue;
        var longest: []const u8 = "";
        var words = mem.tokenizeAny(u8, line, " \t");
        while (words.next()) |word| {
            if (word.len > longest.len) longest = word;
        }
        if (longest.len > 0 and mem.find(u8, haystack, longest) != null) continue;
        return false;
    }
    return true;
}

fn subgraphContains(m: *const Model, sg_index: u32, id: []const u8) bool {
    const sg = m.subgraphs[sg_index];
    for (sg.nodes) |member| {
        if (mem.eql(u8, member, id)) return true;
        if (m.subgraph_index.get(member)) |child| {
            if (child != sg_index and subgraphContains(m, child, id)) return true;
        }
    }
    return false;
}

fn hiddenInCollapsed(m: *const Model, id: []const u8) bool {
    for (m.subgraphs, 0..) |sg, si| {
        if (!sg.isCollapsed()) continue;
        if (subgraphContains(m, @intCast(si), id)) return true;
    }
    return false;
}

test "agentflow empty and single node edges" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sources = [_][]const u8{
        "agentflow-beta TB\n",
        "agentflow-beta\n",
        "agentflow-beta LR\n  a --> a\n",
        "agentflow-beta TB\n  only[\"Only\"]\n",
    };
    for (sources) |source| {
        const first = try checkScene(arena, source, .{});
        const second = try checkScene(arena, source, .{});
        try testing.expectEqualStrings(first, second);
    }
    const parsed = try parse(arena, "agentflow-beta TB\n");
    try testing.expectEqual(@as(usize, 0), parsed.vertices.len);
    try testing.expectEqual(@as(usize, 0), parsed.edges.len);
    try testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);
}

test "agentflow malformed input returns a clean error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][]const u8{
        "agentflow-beta TB\n  flow orphan[\"Orphan\"]\n    a[\"Alpha\"]\n",
        "agentflow-beta TB\n  flow f[\"F\"]\n    a --> b\n",
        "agentflow-beta TB\n  a[\"unclosed\n",
        "agentflow-beta TB\n  a@{ shape: NotAShape }\n",
        "agentflow-beta TB\n  end\n",
        "agentflow-beta TB\n  a --> \n",
        "agentflow-beta TB\n  a@{ label: a^b }\n",
        "agentflow-beta TB\n  a --> b\n  linkStyle 99 stroke:red\n",
    };
    for (cases) |source| {
        try testing.expectError(error.SyntaxError, parse(arena, source));
    }
    try testing.expectError(
        error.SyntaxError,
        renderScene(arena, "agentflow-beta TB\n  flow f\n", .{}),
    );
}

test "agentflow all 12 docs examples render deterministically with visible labels" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    const raw = try Io.Dir.cwd().readFileAlloc(
        io,
        "corpus/mermaid-12.1.0/docs/agentflow-docs.json",
        arena,
        .limited(1 << 22),
    );
    const parsed_json = try std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{});
    const docs = parsed_json.array.items;
    try testing.expectEqual(@as(usize, 12), docs.len);
    const opts: Options = .{};
    for (docs) |doc| {
        const source = try stripDoc(arena, doc.string);
        const bytes = try checkScene(arena, source, opts);
        const again = try checkScene(arena, source, opts);
        try testing.expectEqualStrings(bytes, again);
        const m = try parse(arena, source);
        const sc = try layout(arena, &m, opts);
        const hay = try collectText(arena, &sc);
        for (m.vertices) |v| {
            if (v.label.len == 0) continue;
            if (hiddenInCollapsed(&m, v.id)) continue;
            try testing.expect(labelAppears(hay, v.label));
        }
        for (m.subgraphs) |sg| {
            if (sg.isCollapsed() and hiddenInCollapsed(&m, sg.id)) continue;
            if (sg.title.len > 0) {
                if (hiddenInCollapsed(&m, sg.id)) continue;
                try testing.expect(labelAppears(hay, sg.title));
            }
        }
        for (m.edges) |e| {
            if (e.label.len == 0) continue;
            try testing.expect(labelAppears(hay, e.label));
        }
        try testing.expectEqual(@as(usize, 0), m.diagnostics.len);
    }
}

test "agentflow shape catalogue, tool kinds, and shape diagnostics" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const src = "agentflow-beta TB\n" ++
        "  t[\"T\"]@{ shape: task }\n" ++
        "  o[\"O\"]@{ shape: tool }\n" ++
        "  i[\"I\"]@{ shape: input }\n" ++
        "  d[\"D\"]@{ shape: decision }\n" ++
        "  r[\"R\"]@{ shape: refdoc }\n" ++
        "  c[\"C\"]@{ shape: action }\n" ++
        "  t --> o --> i --> d --> r --> c\n";
    const m = try parse(arena, src);
    try testing.expectEqualStrings("roundedRect", m.findVertex("t").?.shape);
    try testing.expectEqualStrings("subroutine", m.findVertex("o").?.shape);
    try testing.expectEqualStrings("lean-right", m.findVertex("i").?.shape);
    try testing.expectEqualStrings("diamond", m.findVertex("d").?.shape);
    try testing.expectEqualStrings("lin-doc", m.findVertex("r").?.shape);
    try testing.expectEqualStrings("hexagon", m.findVertex("c").?.shape);
    try testing.expect(m.findVertex("t").?.kind == .task);
    try testing.expect(m.findVertex("o").?.kind == .tool);
    try testing.expect(m.findVertex("i").?.kind == .input);
    try testing.expect(m.findVertex("d").?.kind == .decision);
    try testing.expect(m.findVertex("r").?.kind == .refdoc);
    try testing.expect(m.findVertex("c").?.kind == .action);
    try testing.expect(m.findVertex("o").?.isToolDefinition());
    try testing.expect(!m.findVertex("i").?.isToolDefinition());
    try testing.expectEqual(@as(usize, 0), m.diagnostics.len);
    _ = try checkScene(arena, src, .{});

    // Icon/image presentation keys stay as metadata and do not pick a shape.
    const icon = try parse(
        arena,
        "agentflow-beta TB\n  a[\"A\"]@{ icon: \"fa:bell\", form: circle, " ++
            "description: \"kept\" }\n  b[\"B\"]\n  a --> b\n",
    );
    try testing.expectEqualStrings("roundedRect", icon.findVertex("a").?.shape);
    try testing.expectEqualStrings("fa:bell", icon.findVertex("a").?.meta("icon").?);
    try testing.expectEqualStrings("kept", icon.findVertex("a").?.meta("description").?);
    try testing.expectEqual(@as(usize, 0), icon.diagnostics.len);

    // A valid Mermaid shape outside the catalogue warns and falls back.
    const warn = try parse(
        arena,
        "agentflow-beta TB\n  x[\"X\"]@{ shape: \"triangle\" }\n  y[\"Y\"]\n  x --> y\n",
    );
    try testing.expectEqualStrings("roundedRect", warn.findVertex("x").?.shape);
    try testing.expect(warn.hasDiagnostic(.shape_unsupported));
    try testing.expectEqual(Severity.warning, warn.diagnostics[0].severity);
    try testing.expectEqualStrings("x", warn.diagnostics[0].node_id.?);
    try testing.expect(warn.diagnostics[0].line == 2);

    // A removed v0.7 shape reports an error diagnostic and still draws.
    const removed_src = "agentflow-beta TB\n  input[\"q\"]@{ shape: input }\n" ++
        "  store[\"Store\"]@{ shape: \"cylinder\" }\n  input --> store\n";
    const removed = try parse(arena, removed_src);
    try testing.expect(removed.hasDiagnostic(.shape_removed));
    try testing.expectEqual(Severity.@"error", removed.diagnostics[0].severity);
    try testing.expectEqualStrings("roundedRect", removed.findVertex("store").?.shape);
    const removed_bytes = try checkScene(arena, removed_src, .{});
    try testing.expect(mem.find(u8, removed_bytes, ">Store</text>") != null);
}

test "agentflow container membership, globals, self-reference, and containment cycle" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Textual membership + nested flows keep only direct children.
    const nested = try parse(arena, "agentflow-beta TB\n" ++
        "  flow outer[\"Outer\"]\n" ++
        "    flow inner[\"Inner\"]\n" ++
        "      a --> b\n" ++
        "    end\n" ++
        "    c\n" ++
        "  end\n");
    const inner = nested.findSubgraph("inner").?;
    try testing.expectEqual(@as(usize, 2), inner.nodes.len);
    const outer = nested.findSubgraph("outer").?;
    try testing.expectEqual(@as(usize, 2), outer.nodes.len);
    try testing.expectEqualStrings("inner", outer.nodes[0]);
    try testing.expectEqualStrings("c", outer.nodes[1]);
    try testing.expectEqualStrings("outer", nested.parentOf("inner").?);
    try testing.expectEqualStrings("inner", nested.parentOf("a").?);

    // Global scope releases ids regardless of order and renders no frame.
    const global_src = "agentflow-beta\n\n" ++
        "global\n  A\nend\n\n" ++
        "flow\n  A --> B --> C\nend\n";
    const global_m = try parse(arena, global_src);
    const flow_sg = global_m.subgraphs[0];
    try testing.expectEqual(@as(usize, 2), flow_sg.nodes.len);
    try testing.expectEqualStrings("B", flow_sg.nodes[0]);
    try testing.expect(global_m.parentOf("A") == null);
    try testing.expectEqualStrings(flow_sg.id, global_m.parentOf("B").?);
    try testing.expectEqual(@as(usize, 2), global_m.edges.len);
    const global_sc = try renderScene(arena, global_src, .{});
    var global_text: std.ArrayList(u8) = .empty;
    for (global_sc.items) |item| if (item == .text) {
        try global_text.appendSlice(arena, item.text.text);
        try global_text.append(arena, ' ');
    };
    try testing.expect(mem.find(u8, global_text.items, "A") != null);

    // Self-reference edge: flow id never becomes its own member; edge still drawn.
    const self_src = "agentflow-beta TB\n  flow myFlow[\"My Flow\"]\n" ++
        "    a[\"Task A\"]\n    a --> myFlow\n  end\n";
    const self_m = try parse(arena, self_src);
    try testing.expect(!mem.eql(u8, self_m.findSubgraph("myFlow").?.nodes[0], "myFlow"));
    try testing.expect(self_m.parentOf("myFlow") == null);
    const self_sc = try renderScene(arena, self_src, .{});
    var self_text: std.ArrayList(u8) = .empty;
    for (self_sc.items) |item| if (item == .text) try self_text.appendSlice(arena, item.text.text);
    try testing.expect(mem.find(u8, self_text.items, "Task A") != null);
    try testing.expect(mem.find(u8, self_text.items, "My Flow") != null);

    // Mutual containment keeps the first parent and drops the cycle-closing one.
    const mutual_src = "agentflow-beta TB\n" ++
        "  flow A[\"Flow A\"]\n    a1[\"Task A1\"]\n    a1 --> B\n  end\n" ++
        "  flow B[\"Flow B\"]\n    b1[\"Task B1\"]\n    b1 --> A\n  end\n";
    const mutual = try parse(arena, mutual_src);
    try testing.expectEqualStrings("B", mutual.parentOf("A").?);
    try testing.expect(mutual.parentOf("B") == null);
    try testing.expectEqualStrings("A", mutual.parentOf("a1").?);
    try testing.expectEqualStrings("B", mutual.parentOf("b1").?);
    try testing.expect(mutual.hasDiagnostic(.containment_violation));
    try testing.expectEqualStrings("B", mutual.diagnostics[0].node_id.?);
    _ = try checkScene(arena, mutual_src, .{});
}

test "agentflow edge semantics, labels, fan-out, chains, and collapse" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const m = try parse(arena, "agentflow-beta TB\n" ++
        "  a[\"A\"]\n  b[\"B\"]\n  c[\"C\"]\n" ++
        "  a --> b\n  a -.- c\n  b --x c\n  a -- yes --> c\n" ++
        "  a ----> b\n  a --> b & c\n  a --> a\n");
    try testing.expectEqual(@as(usize, 8), m.edges.len);
    try testing.expect(m.edges[0].kind == .sequence and m.edges[0].arrow == .point);
    try testing.expect(m.edges[1].kind == .reference and m.edges[1].dotted and
        m.edges[1].arrow == .open);
    try testing.expect(m.edges[2].kind == .failure and m.edges[2].arrow == .cross);
    try testing.expectEqualStrings("yes", m.edges[3].label);
    try testing.expectEqual(@as(u8, 3), m.edges[4].length);
    try testing.expectEqualStrings("sequence", m.edges[0].kind.name());
    try testing.expectEqualStrings("reference", m.edges[1].kind.name());
    try testing.expectEqualStrings("failure", m.edges[2].kind.name());

    const fanout = try parse(
        arena,
        "agentflow-beta TB\n  query[\"query\"]\n  orchestrator[\"Orchestrate\"]\n" ++
            "  search[\"Search\"]\n  analyze[\"Analyze\"]\n  validate[\"Validate\"]\n" ++
            "  query --> orchestrator --> search & analyze & validate\n",
    );
    try testing.expectEqual(@as(usize, 4), fanout.edges.len);
    try testing.expectEqualStrings("query", fanout.edges[0].start);
    try testing.expectEqualStrings("orchestrator", fanout.edges[0].end);
    try testing.expectEqualStrings("orchestrator", fanout.edges[1].start);
    try testing.expectEqualStrings("search", fanout.edges[1].end);
    try testing.expectEqualStrings("analyze", fanout.edges[2].end);
    try testing.expectEqualStrings("validate", fanout.edges[3].end);

    // Collapsed flow hides members, drops the internal edge and redirects crossings.
    const collapsed_src = "agentflow-beta TB\n" ++
        "  flow intake[\"Intake\"]\n    receive[\"Receive request\"]@{ shape: input }\n  end\n" ++
        "  flow processing[\"Processing\"]\n    validate[\"Validate\"]@{ shape: task }\n" ++
        "    enrich[\"Enrich\"]@{ shape: task }\n    validate --> enrich\n  end\n" ++
        "  processing@{ view: \"collapsed\" }\n" ++
        "  flow output[\"Output\"]\n    publish[\"Publish\"]@{ shape: action }\n  end\n" ++
        "  receive --> validate\n  enrich --> publish\n";
    const collapsed_m = try parse(arena, collapsed_src);
    try testing.expect(collapsed_m.findSubgraph("processing").?.isCollapsed());
    const cs = try renderScene(arena, collapsed_src, .{});
    const hay = try collectText(arena, &cs);
    try testing.expect(mem.find(u8, hay, "Processing") != null);
    try testing.expect(mem.find(u8, hay, "Receive request") != null);
    try testing.expect(mem.find(u8, hay, "Publish") != null);
    try testing.expect(mem.find(u8, hay, "Validate") == null);
    try testing.expect(mem.find(u8, hay, "Enrich") == null);
    var edge_paths: usize = 0;
    for (cs.items) |item| if (item == .path and item.path.paint.fill == null) {
        edge_paths += 1;
    };
    try testing.expectEqual(@as(usize, 2), edge_paths);
    _ = try checkScene(arena, collapsed_src, .{});
}

test "agentflow metadata merge, prototype keys, empty blocks, and trailers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const m = try parse(arena, "agentflow-beta TB\n" ++
        "  a[\"A\"]\n" ++
        "  a@{ description: \"alpha node\", instruction: \"be careful\" }\n" ++
        "  a@{ instruction: \"updated\", retry: 2 }\n" ++
        "  a@{\n    __proto__: \"x\", constructor: \"y\", prototype: \"z\",\n" ++
        "    description: \"kept\"\n  }\n" ++
        "  a --> b\n");
    const a = m.findVertex("a").?;
    try testing.expectEqualStrings("kept", a.meta("description").?);
    try testing.expectEqualStrings("updated", a.meta("instruction").?);
    try testing.expectEqualStrings("2", a.meta("retry").?);
    try testing.expect(a.meta("__proto__") == null);
    try testing.expect(a.meta("constructor") == null);
    try testing.expect(a.meta("prototype") == null);

    // Flow header inline metadata and standalone attachment merge.
    const flow_m = try parse(
        arena,
        "agentflow-beta TB\n  flow f[\"F\"]@{ model: \"claude-opus-4\" }\n" ++
            "    x --> y\n  end\n  f@{ memory: \"shared\", view: \"collapsed\" }\n",
    );
    const sg = flow_m.findSubgraph("f").?;
    try testing.expectEqualStrings("claude-opus-4", sg.meta("model").?);
    try testing.expectEqualStrings("shared", sg.meta("memory").?);
    try testing.expect(sg.isCollapsed());

    // Connector declarations and attachments.
    const conn_m = try parse(
        arena,
        "agentflow-beta TB\n  connector github[\"GitHub\"]@{ protocol: \"mcp\" }\n" ++
            "  connector slack[\"Slack\"]\n  github@{ transport: \"stdio\", }\n" ++
            "  title[\"Issue title\"]@{ shape: input }\n" ++
            "  create[\"create_issue\"]@{ shape: tool, " ++
            "connectorRef: \"github.create_issue\" }\n  title --> create\n",
    );
    try testing.expectEqual(@as(usize, 2), conn_m.connectors.len);
    const gh = conn_m.findConnector("github").?;
    try testing.expectEqualStrings("GitHub", gh.label);
    try testing.expectEqualStrings("mcp", gh.meta("protocol").?);
    try testing.expectEqualStrings("stdio", gh.meta("transport").?);
    try testing.expectEqualStrings("Slack", conn_m.findConnector("slack").?.label);
    const create_v = conn_m.findVertex("create").?;
    try testing.expectEqualStrings("github.create_issue", create_v.meta("connectorRef").?);
    try testing.expect(create_v.kind == .tool);
    _ = try checkScene(
        arena,
        "agentflow-beta TB\n  connector github[\"GitHub\"]@{ protocol: \"mcp\" }\n" ++
            "  title[\"Issue title\"]@{ shape: input }\n" ++
            "  create[\"create_issue\"]@{ shape: tool }\n  title --> create\n",
        .{},
    );

    // Empty/whitespace metadata blocks are no-ops and trailing commas work.
    const empty_m = try parse(
        arena,
        "agentflow-beta TB\n  newtask[\"Example\"]@{\n}\n  other[\"Other\"]@{   }\n" ++
            "  flow f[\"F\"]\n  a --> b\n  end\n  f@{}\n",
    );
    _ = empty_m;
    const trailer = try parse(
        arena,
        "agentflow-beta TB\n  connector github[\"GitHub API\"]@{\n" ++
            "    protocol: \"mcp\",\n    transport: \"stdio\",\n  }\n",
    );
    try testing.expectEqualStrings("stdio", trailer.findConnector("github").?.meta("transport").?);
}

test "agentflow edge instruction metadata and linkStyle / class styles" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const m = try parse(arena, "agentflow-beta TB\n" ++
        "  a[\"A\"]\n  b[\"B\"]\n" ++
        "  a e1@--> b\n" ++
        "  e1@{ instruction: \"hand off\", weight: 5 }\n" ++
        "  classDef highlight fill:#f9f,stroke:#333,stroke-width:2px\n" ++
        "  a:::highlight --> b\n" ++
        "  style a fill:#0f0\n" ++
        "  linkStyle 0 stroke:red,stroke-width:3px\n" ++
        "  linkStyle 1 interpolate basis\n" ++
        "  linkStyle default interpolate curve\n");
    const e1 = m.findEdge("e1").?;
    try testing.expectEqualStrings("hand off", e1.meta("instruction").?);
    try testing.expectEqualStrings("5", e1.meta("weight").?);
    try testing.expect(m.edges[0].styles.items.len >= 1);
    try testing.expectEqualStrings("basis", m.edges[1].interpolate.?);
    try testing.expectEqualStrings("curve", m.default_interpolate.?);
    try testing.expectEqualStrings("highlight", m.findVertex("a").?.classes.items[0]);
    try testing.expect(m.findClassDef("highlight") != null);
    try testing.expect(m.findVertex("a").?.styles.items.len >= 1);

    // Styles reach the scene: fill overrides and edge linkStyle colour.
    const styled_src = "agentflow-beta TB\n" ++
        "  classDef highlight fill:#f9f,stroke:#333,stroke-width:2px\n" ++
        "  a[\"A\"]:::highlight --> b[\"B\"]\n" ++
        "  style a fill:#0f0\n" ++
        "  linkStyle 0 stroke:red,stroke-width:3px\n";
    const bytes = try checkScene(arena, styled_src, .{});
    try testing.expect(mem.find(u8, bytes, "fill=\"#00ff00\"") != null or
        mem.find(u8, bytes, "fill=\"#0f0\"") != null);
    try testing.expect(mem.find(u8, bytes, "stroke=\"#ff0000\"") != null);

    // Out-of-bounds linkStyle index is a clean error.
    try testing.expectError(
        error.SyntaxError,
        parse(arena, "agentflow-beta TB\n  a --> b\n  linkStyle 99 stroke:red\n"),
    );
    try testing.expectError(
        error.SyntaxError,
        parse(
            arena,
            "agentflow-beta TB\n  a --> b\n  linkStyle 0 interpolate basis\n" ++
                "  linkStyle 4 stroke:red\n",
        ),
    );
}

test "agentflow diagnostics and shape validation errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const clean = try parse(arena, "agentflow-beta TB\n  a[\"Alpha\"]\n  b[\"Beta\"]\n  a --> b\n");
    try testing.expectEqual(@as(usize, 0), clean.diagnostics.len);
    const unsupported = try parse(
        arena,
        "agentflow-beta TB\n  a[\"Alpha\"]@{ shape: \"triangle\" }\n  b[\"Beta\"]\n  a --> b\n",
    );
    try testing.expect(unsupported.hasDiagnostic(.shape_unsupported));
    const removed = try parse(
        arena,
        "agentflow-beta TB\n  a[\"Alpha\"]@{ shape: \"cylinder\" }\n  b[\"Beta\"]\n  a --> b\n",
    );
    try testing.expect(removed.hasDiagnostic(.shape_removed));
    try testing.expect(removed.diagnostics[0].line > 0);
    try testing.expectError(
        error.SyntaxError,
        parse(arena, "agentflow-beta TB\n  a[\"Alpha\"]@{ shape: NotAShape }\n"),
    );
}

test "agentflow generated larger graph is deterministic, finite, and fast" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("agentflow-beta TB\n");
    for (0..8) |team| {
        try out.writer.print("  flow team{d}[\"Team {d}\"]\n", .{ team, team });
        for (0..12) |i| {
            const shape = switch (i % 4) {
                0 => "input",
                1 => "task",
                2 => "tool",
                else => "decision",
            };
            try out.writer.print(
                "    t{d}_{d}[\"Step {d}-{d}\"]@{{ shape: {s} }}\n",
                .{ team, i, team, i, shape },
            );
            if (i > 0) {
                try out.writer.print("    t{d}_{d} --> t{d}_{d}\n", .{ team, i - 1, team, i });
            }
        }
        try out.writer.writeAll("  end\n");
    }
    for (0..7) |team| {
        try out.writer.print("  t{d}_11 -- hand off --> t{d}_0\n", .{ team, team + 1 });
        try out.writer.print("  t{d}_11 --> t{d}_0\n", .{ team, team + 1 });
    }
    const first = try checkScene(arena, out.written(), .{});
    const second = try checkScene(arena, out.written(), .{});
    try testing.expectEqualStrings(first, second);
    try testing.expect(mem.find(u8, first, ">Team 7</text>") != null);
    try testing.expect(mem.find(u8, first, ">Step 7-11</text>") != null);
}

fn testColorMatches(a: Color, b: Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and @abs(a.a - b.a) < 0.01;
}

fn testPaintFilledWith(paint: Paint, color: Color) bool {
    const fill = paint.fill orelse return false;
    return testColorMatches(fill, color);
}

fn testRectsOverlap(a: Rect, b: Rect) bool {
    const overlap_x = @min(a.x + a.w, b.x + b.w) - @max(a.x, b.x);
    const overlap_y = @min(a.y + a.h, b.y + b.h) - @max(a.y, b.y);
    return overlap_x > 0.01 and overlap_y > 0.01;
}

fn testRectContains(outer: Rect, inner: Rect) bool {
    return inner.x >= outer.x - 0.01 and inner.y >= outer.y - 0.01 and
        inner.x + inner.w <= outer.x + outer.w + 0.01 and
        inner.y + inner.h <= outer.y + outer.h + 0.01;
}

fn testRectArea(r: Rect) f32 {
    return r.w * r.h;
}

test "agentflow nested flow containers separate, nest, and route cluster edges" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const th = theme_mod.Theme.default;
    const source =
        \\agentflow-beta TB
        \\  connector llm["LLM API"]
        \\  flow coffee_team["Coffee Team"]
        \\    flow researcher["Researcher"]
        \\      research["research_location"]@{ shape: tool }
        \\      write["write_copy"]@{ shape: tool, connectorRef: "llm.chat" }
        \\      research --> write
        \\    end
        \\    flow designer["Designer"]
        \\      render["generate_html"]@{ shape: tool }
        \\      brand["Nordic Brand Guide"]@{ shape: refdoc }
        \\      render -.- brand
        \\    end
        \\    researcher --> designer
        \\  end
    ;
    const sc = try renderScene(arena, source, .{});
    var clusters: std.ArrayList(Rect) = .empty;
    var nodes: std.ArrayList(Rect) = .empty;
    var connector: ?Rect = null;
    var tips: std.ArrayList(Point) = .empty;
    for (sc.items) |item| switch (item) {
        .rect => |r| {
            if (testPaintFilledWith(r.paint, th.secondary_color)) {
                try clusters.append(arena, r.rect);
            } else if (testPaintFilledWith(r.paint, th.tertiary)) {
                connector = r.rect;
            } else if (testPaintFilledWith(r.paint, th.primary_color)) {
                try nodes.append(arena, r.rect);
            }
        },
        .path => |p| {
            if (!testPaintFilledWith(p.paint, th.line_color)) continue;
            if (p.ops.len < 3) continue;
            switch (p.ops[0]) {
                .move_to => |tip| try tips.append(arena, tip),
                else => {},
            }
        },
        else => {},
    };
    try testing.expectEqual(@as(usize, 3), clusters.items.len);
    var root_index: usize = 0;
    for (clusters.items, 0..) |rect, i| {
        if (testRectArea(rect) > testRectArea(clusters.items[root_index])) root_index = i;
    }
    const root = clusters.items[root_index];
    var children: [2]Rect = undefined;
    var child_count: usize = 0;
    for (clusters.items, 0..) |rect, i| {
        if (i == root_index) continue;
        try testing.expect(testRectContains(root, rect));
        children[child_count] = rect;
        child_count += 1;
    }
    try testing.expectEqual(@as(usize, 2), child_count);
    try testing.expect(!testRectsOverlap(children[0], children[1]));
    const llm_rect = connector orelse return error.TestUnexpectedResult;
    try testing.expect(!testRectsOverlap(llm_rect, root));
    for (nodes.items) |rect| try testing.expect(testRectContains(root, rect));
    const designer = if (children[0].y >= children[1].y) children[0] else children[1];
    var landed: bool = false;
    for (tips.items) |tip| {
        if (@abs(tip.y - designer.y) <= 0.6 and tip.x >= designer.x and
            tip.x <= designer.x + designer.w)
        {
            landed = true;
        }
    }
    try testing.expect(landed);
}

test "agentflow container edges point at the child boundary on the near side" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const th = theme_mod.Theme.default;
    const sources = [_][]const u8{
        "agentflow-beta TB\n  flow f[\"F\"]\n    a[\"Task A\"]\n    f --> a\n  end\n",
        "agentflow-beta TB\n  flow f[\"F\"]\n    a[\"Task A\"]\n    a --> f\n  end\n",
    };
    for (sources, 0..) |source, direction| {
        const sc = try renderScene(arena, source, .{});
        var frame: ?Rect = null;
        var child: ?Rect = null;
        var tip: ?Point = null;
        var line_start: ?Point = null;
        for (sc.items) |item| switch (item) {
            .rect => |r| {
                if (testPaintFilledWith(r.paint, th.secondary_color)) frame = r.rect;
                if (testPaintFilledWith(r.paint, th.primary_color)) child = r.rect;
            },
            .path => |p| {
                if (testPaintFilledWith(p.paint, th.line_color) and p.ops.len >= 3) {
                    switch (p.ops[0]) {
                        .move_to => |pt| tip = pt,
                        else => {},
                    }
                } else if (!testPaintFilledWith(p.paint, th.line_color) and
                    p.paint.fill == null and p.paint.stroke != null and p.ops.len >= 2)
                {
                    switch (p.ops[0]) {
                        .move_to => |pt| line_start = pt,
                        else => {},
                    }
                }
            },
            else => {},
        };
        const child_rect = child orelse return error.TestUnexpectedResult;
        const frame_rect = frame orelse return error.TestUnexpectedResult;
        const arrow_tip = tip orelse return error.TestUnexpectedResult;
        const start = line_start orelse return error.TestUnexpectedResult;
        if (direction == 0) {
            // Container to child: from the frame border to the near child edge.
            try testing.expect(@abs(start.y - (frame_rect.y + frame_rect.h)) <= 0.6);
            try testing.expect(@abs(arrow_tip.y - (child_rect.y + child_rect.h)) <= 0.6);
        } else {
            // Child to container: from the child edge to the frame border.
            try testing.expect(@abs(start.y - (child_rect.y + child_rect.h)) <= 0.6);
            try testing.expect(@abs(arrow_tip.y - (frame_rect.y + frame_rect.h)) <= 0.6);
        }
    }
}

test "agentflow diamond arrowheads stop on the diamond outline" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const th = theme_mod.Theme.default;
    const source =
        \\agentflow-beta TB
        \\  check["Tests pass?"]@{ shape: decision }
        \\  fix["Fix the build"]@{ shape: task }
        \\  fix --x check
    ;
    const sc = try renderScene(arena, source, .{});
    var diamond: ?Rect = null;
    var diamond_center: Point = .{ .x = 0, .y = 0 };
    var cross_center: ?Point = null;
    for (sc.items) |item| switch (item) {
        .path => |p| {
            if (testPaintFilledWith(p.paint, th.primary_color) and
                p.paint.stroke != null and p.ops.len >= 4)
            {
                var bounds: Bounds = .{};
                for (p.ops) |op| switch (op) {
                    .move_to => |pt| bounds.addPoint(pt),
                    .line_to => |pt| bounds.addPoint(pt),
                    else => {},
                };
                if (bounds.any) {
                    diamond = .{
                        .x = bounds.min_x,
                        .y = bounds.min_y,
                        .w = bounds.max_x - bounds.min_x,
                        .h = bounds.max_y - bounds.min_y,
                    };
                    diamond_center = .{
                        .x = bounds.min_x + (bounds.max_x - bounds.min_x) * 0.5,
                        .y = bounds.min_y + (bounds.max_y - bounds.min_y) * 0.5,
                    };
                }
            } else if (p.paint.fill == null and p.paint.stroke != null and
                testColorMatches(p.paint.stroke.?, th.@"error") and p.ops.len >= 4)
            {
                for (p.ops) |op| switch (op) {
                    .move_to => |pt| {
                        if (cross_center == null) {
                            cross_center = .{ .x = pt.x + 5, .y = pt.y + 5 };
                        }
                    },
                    else => {},
                };
            }
        },
        else => {},
    };
    const rect = diamond orelse return error.TestUnexpectedResult;
    const tip = cross_center orelse return error.TestUnexpectedResult;
    const hw = rect.w * 0.5;
    const hh = rect.h * 0.5;
    const on_diamond = @abs(tip.x - diamond_center.x) / hw +
        @abs(tip.y - diamond_center.y) / hh;
    try testing.expect(on_diamond > 0.95 and on_diamond < 1.05);
}
