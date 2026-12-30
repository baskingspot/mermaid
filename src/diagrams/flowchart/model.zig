//! Arena-owned flowchart model and shape registry.
//!
//! Lifetime: every slice in a `Model` either borrows the source text passed to
//! `parser.parse` or points into the arena passed to it. Both must outlive the
//! model. The parser never mutates the source text.
//!
//! Determinism: ordered output is carried by dense arrays (`vertices`, `edges`,
//! `subgraphs`, `classes`, `tooltips`, `clicks`). The hash indexes on `Model`
//! are lookup-only and must never be iterated to produce output.
//!
//! Layout contract:
//! - `vertices` is in first-insertion order; `edges` is in creation order.
//! - `subgraphs` is in close/creation order: nested subgraphs appear before
//!   their parent, and repeated ids have already been merged into the first
//!   declaration. `Subgraph.nodes` holds direct members (including nested
//!   subgraph ids) in Mermaid's document order: a vertex statement appends its
//!   `&` groups in reverse link order, and duplicate ids are dropped. A node
//!   belongs to at most one subgraph because later subgraphs drop ids already
//!   claimed by an earlier one, matching Mermaid's `makeUniq`.
//! - `Subgraph.declaration_index` is a dense source-order slot (pre-order of
//!   the containment forest, parents before children) suitable for Mermaid's
//!   `colorIndex`. It ignores collapsed state, so collapsing a subgraph never
//!   shifts another subgraph's palette slot.
//! - Parent containment and collapsed-group projection are derived by layout:
//!   a node's parent is the subgraph whose `nodes` contains it, and a subgraph
//!   with `isCollapsed()` hides its members and redirects crossing edges to
//!   the collapsed node (outermost collapsed ancestor wins).

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const StringMap = std.StringHashMapUnmanaged;

/// Graph direction after Mermaid's top-level normalization (`TD` -> `TB`,
/// `<` -> `RL`, `>` -> `LR`, `^` -> `BT`, `v` -> `TB`). Subgraph directions
/// stay raw in `Subgraph.dir`; use `Subgraph.directionValue()` to map them.
pub const Direction = enum {
    TB,
    BT,
    LR,
    RL,

    pub fn name(self: Direction) []const u8 {
        return switch (self) {
            .TB => "TB",
            .BT => "BT",
            .LR => "LR",
            .RL => "RL",
        };
    }

    /// Mermaid's `setDirection` mapping, including the raw shorthand forms.
    /// `TD` normalizes to `TB`; the undocumented `BR` lexer quirk maps to
    /// `LR` (Mermaid leaves it unmapped).
    pub fn fromRaw(raw: []const u8) ?Direction {
        const trimmed = mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) return null;
        if (mem.eql(u8, trimmed, "TD")) return .TB;
        if (mem.eql(u8, trimmed, "TB")) return .TB;
        if (mem.eql(u8, trimmed, "BT")) return .BT;
        if (mem.eql(u8, trimmed, "LR")) return .LR;
        if (mem.eql(u8, trimmed, "RL")) return .RL;
        if (mem.eql(u8, trimmed, "BR")) return .LR;
        if (mem.eql(u8, trimmed, "<")) return .RL;
        if (mem.eql(u8, trimmed, ">")) return .LR;
        if (mem.eql(u8, trimmed, "^")) return .BT;
        if (mem.eql(u8, trimmed, "v")) return .TB;
        return null;
    }
};

pub const LabelType = enum { text, string, markdown };

/// Edge arrow ends. `arrow_open` draws no arrowhead; `arrow_point`,
/// `arrow_cross` and `arrow_circle` put one marker at the end only; the
/// `double_` variants put the same marker at both ends.
pub const ArrowKind = enum {
    arrow_open,
    arrow_point,
    arrow_cross,
    arrow_circle,
    double_arrow_point,
    double_arrow_cross,
    double_arrow_circle,
};

pub const Stroke = enum { normal, thick, dotted, invisible };

/// Canonical drawable shape. Bracket syntax and `@{ shape: ... }` aliases
/// normalize into this enum; `shapeName` maps back to Mermaid's canonical
/// hyphenated name. `Vertex.legacy_type` retains the raw Mermaid `vertex.type`
/// string for assertions that check the grammar type or supplied shape name.
pub const Shape = enum {
    rect,
    rounded,
    stadium,
    fr_rect,
    cyl,
    circle,
    dbl_circ,
    ellipse,
    diam,
    hex,
    odd,
    lean_r,
    lean_l,
    trap_b,
    trap_t,
    text,
    sm_circ,
    f_circ,
    fr_circ,
    fork,
    notch_rect,
    lin_rect,
    div_rect,
    win_pane,
    tri,
    flip_tri,
    sl_rect,
    notch_pent,
    hourglass,
    delay,
    h_cyl,
    cross_circ,
    st_rect,
    doc,
    flag,
    datastore,
    folder,
    bucket,
    console,
    browser,
    person,
    bang,
    cloud,
    brace,
    brace_r,
    braces,
    bolt,
    lin_cyl,
    curv_trap,
    docs,
    bow_rect,
    tag_rect,
    tag_doc,
    lin_doc,
    collapsed_group,
    icon,
    icon_circle,
    icon_rounded,
    icon_square,
    image_square,

    pub fn shapeName(self: Shape) []const u8 {
        return switch (self) {
            .rect => "rect",
            .rounded => "rounded",
            .stadium => "stadium",
            .fr_rect => "fr-rect",
            .cyl => "cyl",
            .circle => "circle",
            .dbl_circ => "dbl-circ",
            .ellipse => "ellipse",
            .diam => "diam",
            .hex => "hex",
            .odd => "odd",
            .lean_r => "lean-r",
            .lean_l => "lean-l",
            .trap_b => "trap-b",
            .trap_t => "trap-t",
            .text => "text",
            .sm_circ => "sm-circ",
            .f_circ => "f-circ",
            .fr_circ => "fr-circ",
            .fork => "fork",
            .notch_rect => "notch-rect",
            .lin_rect => "lin-rect",
            .div_rect => "div-rect",
            .win_pane => "win-pane",
            .tri => "tri",
            .flip_tri => "flip-tri",
            .sl_rect => "sl-rect",
            .notch_pent => "notch-pent",
            .hourglass => "hourglass",
            .delay => "delay",
            .h_cyl => "h-cyl",
            .cross_circ => "cross-circ",
            .st_rect => "st-rect",
            .doc => "doc",
            .flag => "flag",
            .datastore => "datastore",
            .folder => "folder",
            .bucket => "bucket",
            .console => "console",
            .browser => "browser",
            .person => "person",
            .bang => "bang",
            .cloud => "cloud",
            .brace => "brace",
            .brace_r => "brace-r",
            .braces => "braces",
            .bolt => "bolt",
            .lin_cyl => "lin-cyl",
            .curv_trap => "curv-trap",
            .docs => "docs",
            .bow_rect => "bow-rect",
            .tag_rect => "tag-rect",
            .tag_doc => "tag-doc",
            .lin_doc => "lin-doc",
            .collapsed_group => "collapsedGroup",
            .icon => "icon",
            .icon_circle => "iconCircle",
            .icon_rounded => "iconRounded",
            .icon_square => "iconSquare",
            .image_square => "imageSquare",
        };
    }
};

const ShapeAlias = struct { []const u8, Shape };

/// Bracket-syntax grammar types (`Vertex.legacy_type`) mapped to canonical
/// drawable shapes. Bare vertices fall back to `.rect`.
const syntax_shapes: std.StaticStringMap(Shape) = .initComptime(.{
    .{ "square", .rect },
    .{ "round", .rounded },
    .{ "circle", .circle },
    .{ "doublecircle", .dbl_circ },
    .{ "ellipse", .ellipse },
    .{ "stadium", .stadium },
    .{ "subroutine", .fr_rect },
    .{ "cylinder", .cyl },
    .{ "diamond", .diam },
    .{ "hexagon", .hex },
    .{ "odd", .odd },
    .{ "trapezoid", .trap_b },
    .{ "inv_trapezoid", .trap_t },
    .{ "lean_right", .lean_r },
    .{ "lean_left", .lean_l },
    .{ "rect", .rect },
});

/// Map a bracket-syntax type name to its canonical shape. Unknown names
/// (including `null`/empty) fall back to `.rect`, matching Mermaid's
/// `getTypeFromVertex`.
pub fn shapeFromSyntax(syntax_name: []const u8) Shape {
    return syntax_shapes.get(syntax_name) orelse .rect;
}

/// Documented `@{ shape: ... }` names and aliases, plus the lowercase internal
/// names Mermaid's shape registry accepts. Names are validated separately for
/// lowercase/no-underscore before lookup, so entries with uppercase letters or
/// underscores exist only for completeness and are never reachable from `@{}`.
pub const shape_aliases = [_]ShapeAlias{
    .{ "rect", .rect },
    .{ "proc", .rect },
    .{ "process", .rect },
    .{ "rectangle", .rect },
    .{ "squareRect", .rect },
    .{ "state", .rect },
    .{ "choice", .rect },
    .{ "note", .rect },
    .{ "composite", .rect },
    .{ "anchor", .rect },
    .{ "rounded", .rounded },
    .{ "event", .rounded },
    .{ "roundedRect", .rounded },
    .{ "stadium", .stadium },
    .{ "terminal", .stadium },
    .{ "pill", .stadium },
    .{ "fr-rect", .fr_rect },
    .{ "subprocess", .fr_rect },
    .{ "subproc", .fr_rect },
    .{ "framed-rectangle", .fr_rect },
    .{ "subroutine", .fr_rect },
    .{ "cyl", .cyl },
    .{ "db", .cyl },
    .{ "database", .cyl },
    .{ "cylinder", .cyl },
    .{ "datastore", .datastore },
    .{ "data-store", .datastore },
    .{ "folder", .folder },
    .{ "directory", .folder },
    .{ "bucket", .bucket },
    .{ "console", .console },
    .{ "browser", .browser },
    .{ "person", .person },
    .{ "circle", .circle },
    .{ "circ", .circle },
    .{ "bang", .bang },
    .{ "cloud", .cloud },
    .{ "diam", .diam },
    .{ "decision", .diam },
    .{ "diamond", .diam },
    .{ "question", .diam },
    .{ "hex", .hex },
    .{ "hexagon", .hex },
    .{ "prepare", .hex },
    .{ "lean-r", .lean_r },
    .{ "lean-right", .lean_r },
    .{ "in-out", .lean_r },
    .{ "lean_right", .lean_r },
    .{ "lean-l", .lean_l },
    .{ "lean-left", .lean_l },
    .{ "out-in", .lean_l },
    .{ "lean_left", .lean_l },
    .{ "trap-b", .trap_b },
    .{ "priority", .trap_b },
    .{ "trapezoid-bottom", .trap_b },
    .{ "trapezoid", .trap_b },
    .{ "trap-t", .trap_t },
    .{ "manual", .trap_t },
    .{ "trapezoid-top", .trap_t },
    .{ "inv-trapezoid", .trap_t },
    .{ "inv_trapezoid", .trap_t },
    .{ "dbl-circ", .dbl_circ },
    .{ "double-circle", .dbl_circ },
    .{ "doublecircle", .dbl_circ },
    .{ "ellipse", .ellipse },
    .{ "text", .text },
    .{ "notch-rect", .notch_rect },
    .{ "card", .notch_rect },
    .{ "notched-rectangle", .notch_rect },
    .{ "lin-rect", .lin_rect },
    .{ "lined-rectangle", .lin_rect },
    .{ "lined-process", .lin_rect },
    .{ "lin-proc", .lin_rect },
    .{ "shaded-process", .lin_rect },
    .{ "sm-circ", .sm_circ },
    .{ "start", .sm_circ },
    .{ "small-circle", .sm_circ },
    .{ "stateStart", .sm_circ },
    .{ "fr-circ", .fr_circ },
    .{ "stop", .fr_circ },
    .{ "framed-circle", .fr_circ },
    .{ "stateEnd", .fr_circ },
    .{ "fork", .fork },
    .{ "join", .fork },
    .{ "forkJoin", .fork },
    .{ "hourglass", .hourglass },
    .{ "collate", .hourglass },
    .{ "brace", .brace },
    .{ "comment", .brace },
    .{ "brace-l", .brace },
    .{ "brace-r", .brace_r },
    .{ "braces", .braces },
    .{ "bolt", .bolt },
    .{ "com-link", .bolt },
    .{ "lightning-bolt", .bolt },
    .{ "doc", .doc },
    .{ "document", .doc },
    .{ "delay", .delay },
    .{ "half-rounded-rectangle", .delay },
    .{ "h-cyl", .h_cyl },
    .{ "das", .h_cyl },
    .{ "horizontal-cylinder", .h_cyl },
    .{ "lin-cyl", .lin_cyl },
    .{ "disk", .lin_cyl },
    .{ "lined-cylinder", .lin_cyl },
    .{ "curv-trap", .curv_trap },
    .{ "curved-trapezoid", .curv_trap },
    .{ "display", .curv_trap },
    .{ "div-rect", .div_rect },
    .{ "div-proc", .div_rect },
    .{ "divided-rectangle", .div_rect },
    .{ "divided-process", .div_rect },
    .{ "tri", .tri },
    .{ "extract", .tri },
    .{ "triangle", .tri },
    .{ "win-pane", .win_pane },
    .{ "internal-storage", .win_pane },
    .{ "window-pane", .win_pane },
    .{ "f-circ", .f_circ },
    .{ "junction", .f_circ },
    .{ "filled-circle", .f_circ },
    .{ "notch-pent", .notch_pent },
    .{ "loop-limit", .notch_pent },
    .{ "notched-pentagon", .notch_pent },
    .{ "flip-tri", .flip_tri },
    .{ "manual-file", .flip_tri },
    .{ "flipped-triangle", .flip_tri },
    .{ "sl-rect", .sl_rect },
    .{ "manual-input", .sl_rect },
    .{ "sloped-rectangle", .sl_rect },
    .{ "docs", .docs },
    .{ "documents", .docs },
    .{ "st-doc", .docs },
    .{ "stacked-document", .docs },
    .{ "st-rect", .st_rect },
    .{ "procs", .st_rect },
    .{ "processes", .st_rect },
    .{ "stacked-rectangle", .st_rect },
    .{ "bow-rect", .bow_rect },
    .{ "stored-data", .bow_rect },
    .{ "bow-tie-rectangle", .bow_rect },
    .{ "cross-circ", .cross_circ },
    .{ "summary", .cross_circ },
    .{ "crossed-circle", .cross_circ },
    .{ "tag-doc", .tag_doc },
    .{ "tagged-document", .tag_doc },
    .{ "tag-rect", .tag_rect },
    .{ "tagged-rectangle", .tag_rect },
    .{ "tag-proc", .tag_rect },
    .{ "tagged-process", .tag_rect },
    .{ "flag", .flag },
    .{ "paper-tape", .flag },
    .{ "odd", .odd },
    .{ "rect_left_inv_arrow", .odd },
    .{ "lin-doc", .lin_doc },
    .{ "lined-document", .lin_doc },
    .{ "icon", .icon },
};

const shape_map: std.StaticStringMap(Shape) = .initComptime(shape_aliases);

/// Look up a raw `@{ shape: ... }` name or alias. Callers validate the
/// lowercase/no-underscore rule first (see `parser.zig`).
pub fn shapeFromName(name: []const u8) ?Shape {
    return shape_map.get(name);
}

pub const Prop = struct {
    field: []const u8,
    value: []const u8,
};

pub const MetaValue = union(enum) {
    string: []const u8,
    number: f64,
    boolean: bool,
};

pub const MetaEntry = struct {
    key: []const u8,
    value: MetaValue,
};

pub fn metaValue(entries: []const MetaEntry, key: []const u8) ?MetaValue {
    for (entries) |entry| {
        if (mem.eql(u8, entry.key, key)) return entry.value;
    }
    return null;
}

/// Parsed flowchart vertex. `text` is the label (trimmed, one inner pair of
/// quotes stripped); it defaults to `id`. `shape` is the canonical drawable
/// shape; `legacy_type` is Mermaid's `vertex.type` string (grammar type, or
/// the `@{ shape: ... }` name that overrode it). Metadata fields retain the
/// merged `@{}` values; `metadata` keeps every parsed key in order.
pub const Vertex = struct {
    id: []const u8,
    text: []const u8,
    label_type: LabelType,
    shape: Shape,
    legacy_type: ?[]const u8,
    styles: []const []const u8,
    classes: []const []const u8,
    props: []const Prop,
    metadata: []const MetaEntry,
    icon: ?[]const u8,
    form: ?[]const u8,
    pos: ?[]const u8,
    img: ?[]const u8,
    constraint: ?[]const u8,
    asset_width: ?f64,
    asset_height: ?f64,
    link: ?[]const u8,
    link_target: ?[]const u8,
    tooltip: ?[]const u8,
    has_callback: bool,
    dir: ?[]const u8,

    pub const empty: Vertex = .{
        .id = "",
        .text = "",
        .label_type = .text,
        .shape = .rect,
        .legacy_type = null,
        .styles = &.{},
        .classes = &.{},
        .props = &.{},
        .metadata = &.{},
        .icon = null,
        .form = null,
        .pos = null,
        .img = null,
        .constraint = null,
        .asset_width = null,
        .asset_height = null,
        .link = null,
        .link_target = null,
        .tooltip = null,
        .has_callback = false,
        .dir = null,
    };
};

/// Parsed flowchart edge. `id` is the user id or synthetic
/// `L_<start>_<end>_<n>`; `is_user_defined_id` distinguishes them.
/// `interpolate` is the effective per-edge interpolation (linkStyle or
/// metadata curve); `curve` keeps the raw metadata curve for precedence.
/// `length` is clamped to 10.
pub const Edge = struct {
    id: []const u8,
    is_user_defined_id: bool,
    start: []const u8,
    end: []const u8,
    kind: ArrowKind,
    stroke: Stroke,
    length: u8,
    text: []const u8,
    label_type: LabelType,
    styles: []const []const u8,
    interpolate: ?[]const u8,
    curve: ?[]const u8,
    animate: ?bool,
    animation: ?[]const u8,
    classes: []const []const u8,

    pub const empty: Edge = .{
        .id = "",
        .is_user_defined_id = false,
        .start = "",
        .end = "",
        .kind = .arrow_point,
        .stroke = .normal,
        .length = 1,
        .text = "",
        .label_type = .text,
        .styles = &.{},
        .interpolate = null,
        .curve = null,
        .animate = null,
        .animation = null,
        .classes = &.{},
    };
};

/// Parsed subgraph. `dir` preserves the raw direction statement value (`TD`,
/// `BT`, ...) or is null when none was given; `directionValue` maps it for
/// layout. `nodes` is direct membership in Mermaid order (see module docs).
/// `metadata` holds merged `@{}` entries (`view`, `algorithm`, ...);
/// `declaration_index` is the dense source-order palette slot.
pub const Subgraph = struct {
    id: []const u8,
    title: []const u8,
    label_type: LabelType,
    nodes: []const []const u8,
    dir: ?[]const u8,
    classes: []const []const u8,
    metadata: []const MetaEntry,
    declaration_index: u32,

    pub const empty: Subgraph = .{
        .id = "",
        .title = "",
        .label_type = .text,
        .nodes = &.{},
        .dir = null,
        .classes = &.{},
        .metadata = &.{},
        .declaration_index = 0,
    };

    pub fn directionValue(self: *const Subgraph) ?Direction {
        return Direction.fromRaw(self.dir orelse return null);
    }

    pub fn isCollapsed(self: *const Subgraph) bool {
        const view = metaValue(self.metadata, "view") orelse return false;
        return switch (view) {
            .string => |s| mem.eql(u8, s, "collapsed"),
            else => false,
        };
    }

    pub fn algorithm(self: *const Subgraph) ?[]const u8 {
        const value = metaValue(self.metadata, "algorithm") orelse return null;
        return switch (value) {
            .string => |s| s,
            else => null,
        };
    }
};

/// Class definition from `classDef`. `text_styles` mirrors Mermaid's rule:
/// every style containing the substring `color` is also kept with the first
/// `fill` replaced by `bgFill`.
pub const ClassDef = struct {
    id: []const u8,
    styles: []const []const u8,
    text_styles: []const []const u8,

    pub const empty: ClassDef = .{
        .id = "",
        .styles = &.{},
        .text_styles = &.{},
    };
};

pub const Tooltip = struct {
    id: []const u8,
    text: []const u8,
};

/// Interactivity recorded by `click`. One entry per id; fields are merged
/// across statements and may refer to a node, edge or subgraph id.
pub const Click = struct {
    id: []const u8,
    callback: ?[]const u8 = null,
    args: ?[]const u8 = null,
    link: ?[]const u8 = null,
    target: ?[]const u8 = null,
    tooltip: ?[]const u8 = null,
};

/// Arena-owned flowchart model. Fields are public and ordered; lookup maps are
/// maintained by the parser and are not part of ordered output.
pub const Model = struct {
    direction: Direction,
    vertices: []Vertex,
    edges: []Edge,
    subgraphs: []Subgraph,
    classes: []ClassDef,
    tooltips: []Tooltip,
    clicks: []Click,
    acc_title: ?[]const u8,
    acc_description: ?[]const u8,
    default_interpolate: ?[]const u8,
    default_link_style: []const []const u8,

    vertex_index: StringMap(u32),
    edge_index: StringMap(u32),
    subgraph_index: StringMap(u32),
    class_index: StringMap(u32),
    tooltip_index: StringMap(u32),
    click_index: StringMap(u32),

    pub const empty: Model = .{
        .direction = .TB,
        .vertices = &.{},
        .edges = &.{},
        .subgraphs = &.{},
        .classes = &.{},
        .tooltips = &.{},
        .clicks = &.{},
        .acc_title = null,
        .acc_description = null,
        .default_interpolate = null,
        .default_link_style = &.{},
        .vertex_index = .empty,
        .edge_index = .empty,
        .subgraph_index = .empty,
        .class_index = .empty,
        .tooltip_index = .empty,
        .click_index = .empty,
    };

    pub fn findVertex(self: *const Model, id: []const u8) ?*const Vertex {
        const index = self.vertex_index.get(id) orelse return null;
        return &self.vertices[index];
    }

    pub fn findVertexMut(self: *Model, id: []const u8) ?*Vertex {
        const index = self.vertex_index.get(id) orelse return null;
        return &self.vertices[index];
    }

    pub fn findEdge(self: *const Model, id: []const u8) ?*const Edge {
        const index = self.edge_index.get(id) orelse return null;
        return &self.edges[index];
    }

    pub fn findClassDef(self: *const Model, id: []const u8) ?*const ClassDef {
        const index = self.class_index.get(id) orelse return null;
        return &self.classes[index];
    }

    pub fn findSubgraph(self: *const Model, id: []const u8) ?*const Subgraph {
        const index = self.subgraph_index.get(id) orelse return null;
        return &self.subgraphs[index];
    }

    pub fn findSubgraphMut(self: *Model, id: []const u8) ?*Subgraph {
        const index = self.subgraph_index.get(id) orelse return null;
        return &self.subgraphs[index];
    }

    pub fn findTooltip(self: *const Model, id: []const u8) ?[]const u8 {
        const index = self.tooltip_index.get(id) orelse return null;
        return self.tooltips[index].text;
    }

    pub fn findClick(self: *const Model, id: []const u8) ?*const Click {
        const index = self.click_index.get(id) orelse return null;
        return &self.clicks[index];
    }

    /// Effective interpolation precedence for an edge: metadata `curve`
    /// overrides `linkStyle ... interpolate`, which overrides the default.
    /// The default is left to layout/config, so a null return means "use
    /// `default_interpolate` (then the configured curve)".
    pub fn edgeCurve(self: *const Model, edge: *const Edge) ?[]const u8 {
        return edge.curve orelse edge.interpolate orelse self.default_interpolate;
    }
};

test "shape registry canonical names" {
    const testing = std.testing;
    try testing.expectEqual(Shape.rect, shapeFromSyntax("square"));
    try testing.expectEqual(Shape.rounded, shapeFromSyntax("round"));
    try testing.expectEqual(Shape.diam, shapeFromSyntax("diamond"));
    try testing.expectEqual(Shape.hex, shapeFromSyntax("hexagon"));
    try testing.expectEqual(Shape.rect, shapeFromSyntax("unknown"));
    try testing.expectEqualStrings("dbl-circ", Shape.dbl_circ.shapeName());
    try testing.expectEqual(Shape.flip_tri, shapeFromName("manual-file").?);
    try testing.expectEqual(Shape.st_rect, shapeFromName("processes").?);
    try testing.expectEqual(Shape.fr_circ, shapeFromName("framed-circle").?);
    try testing.expectEqual(Shape.h_cyl, shapeFromName("das").?);
    try testing.expect(shapeFromName("this-shape-does-not-exist") == null);
}

test "direction mapping" {
    const testing = std.testing;
    try testing.expectEqual(Direction.TB, Direction.fromRaw("TD").?);
    try testing.expectEqual(Direction.RL, Direction.fromRaw("<").?);
    try testing.expectEqual(Direction.LR, Direction.fromRaw(">").?);
    try testing.expectEqual(Direction.BT, Direction.fromRaw("^").?);
    try testing.expectEqual(Direction.TB, Direction.fromRaw("v").?);
    try testing.expectEqual(Direction.LR, Direction.fromRaw(" BR ").?);
    try testing.expect(Direction.fromRaw("nope") == null);
}
