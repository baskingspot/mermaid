//! C4 diagram module: parser, model, layout, and `renderScene`.
//!
//! Syntax follows `mermaid@12.1.0` `c4Diagram.jison`: the five headers
//! (`C4Context`, `C4Container`, `C4Component`, `C4Dynamic`, `C4Deployment`),
//! `title`, `accTitle:`/`accDescr:`, person/system/container/component
//! declarations (including `_Ext`, `_Db`, `_Queue` variants), nested boundaries
//! (`Boundary`, `*_Boundary`, `Deployment_Node`, `Node`, `Node_L`, `Node_R`),
//! relations (`Rel`, `BiRel`, `Rel_Back`, directional `Rel_*`, `RelIndex`),
//! `UpdateElementStyle`, `UpdateRelStyle`, and `UpdateLayoutConfig`.
//!
//! Layout is a deterministic hierarchical grid: inside each container, direct
//! shapes are placed in rows of `c4ShapeInRow` and child boundaries in rows of
//! `c4BoundaryInRow`, each boundary sized around its content and a wrapped
//! header. Shapes grow to fit their wrapped type badge, label, and description.
//! Relations are orthogonal arrows clipped at the endpoint box edges; relation
//! labels sit on the route with a background patch and are emitted after all
//! nodes and edges, sliding to a clear spot when one exists. Every allocation
//! lives in `arena`; the model borrows `text` and the scene borrows arena storage.

const std = @import("std");
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg = @import("../svg.zig");
const text_mod = @import("../text.zig");
const theme = @import("../theme.zig");

const default_shape_in_row: u32 = 4;
const default_boundary_in_row: u32 = 2;
const layout_rows_max: u32 = 32;

const shape_width_min: f32 = 216;
const shape_height_min: f32 = 64;
const shape_pad_x: f32 = 14;
const shape_pad_y: f32 = 12;
const shape_gap_x: f32 = 200;
const shape_gap_y: f32 = 96;
const boundary_gap_x: f32 = 144;
const boundary_gap_y: f32 = 64;
const shapes_boundaries_gap: f32 = 88;
const boundary_pad_x: f32 = 18;
const boundary_header_top: f32 = 10;
const boundary_header_gap: f32 = 10;
const boundary_pad_bottom: f32 = 16;
const boundary_min_width: f32 = 140;

const badge_wrap: f32 = 320;
const label_wrap: f32 = 340;
const descr_wrap: f32 = 240;
const header_wrap: f32 = 280;
const rel_label_wrap: f32 = 190;
const rel_label_pad_x: f32 = 6;
const rel_label_pad_y: f32 = 2;
const rel_label_gap: f32 = 4;
const rel_label_side_x: f32 = 8;
const rel_label_side_y: f32 = 6;
const rel_label_border_margin: f32 = 2;
const rel_label_slides = [_]f32{
    0.5,  0.45, 0.55, 0.4,  0.6,  0.35, 0.65, 0.3,  0.7,  0.25,
    0.75, 0.2,  0.8,  0.15, 0.85, 0.1,  0.9,  0.05, 0.95,
};
const label_search_budget: usize = 2_000_000;
const route_clearance: f32 = 12;
const route_port_stub: f32 = 16;

// Fallback fonts (DejaVu Sans) run up to ~16% wider than the Arial tables.
// Layout with headroom so wrapped lines and pills still fit those glyphs.
const font_safety: f32 = 1.2;

const section_gap: f32 = 3;
const line_height_factor: f32 = 1.35;
const relation_stroke: f32 = 1.4;
const arrow_head_len: f32 = 10;
const arrow_head_half: f32 = 4.5;
const title_size_delta: f32 = 2;
const margin_min: f32 = 14;
const rel_offset_limit: i32 = 40;

pub const Kind = enum {
    person,
    external_person,
    system,
    system_db,
    system_queue,
    external_system,
    external_system_db,
    external_system_queue,
    container,
    container_db,
    container_queue,
    external_container,
    external_container_db,
    external_container_queue,
    component,
    component_db,
    component_queue,
    external_component,
    external_component_db,
    external_component_queue,
};

pub const Element = struct {
    alias: []const u8,
    label: []const u8,
    descr: []const u8,
    techn: ?[]const u8,
    tags: ?[]const u8,
    sprite: ?[]const u8,
    link: ?[]const u8,
    parent: ?u32,
    kind: Kind,
    fill_color: ?scene.Color,
    stroke_color: ?scene.Color,
    text_color: ?scene.Color,

    pub fn init(alias: []const u8, label: []const u8, kind: Kind) Element {
        return .{
            .alias = alias,
            .label = label,
            .kind = kind,
            .descr = "",
            .techn = null,
            .tags = null,
            .sprite = null,
            .link = null,
            .parent = null,
            .fill_color = null,
            .stroke_color = null,
            .text_color = null,
        };
    }
};

pub const Boundary = struct {
    alias: []const u8,
    label: []const u8,
    type_text: []const u8,
    descr: []const u8,
    tags: ?[]const u8,
    link: ?[]const u8,
    parent: ?u32,
    deployment: bool,
    fill_color: ?scene.Color,
    stroke_color: ?scene.Color,
    text_color: ?scene.Color,

    pub fn init(alias: []const u8, label: []const u8) Boundary {
        return .{
            .alias = alias,
            .label = label,
            .type_text = "",
            .descr = "",
            .tags = null,
            .link = null,
            .parent = null,
            .deployment = false,
            .fill_color = null,
            .stroke_color = null,
            .text_color = null,
        };
    }
};

pub const RelKind = enum {
    rel,
    birel,
    rel_u,
    rel_d,
    rel_l,
    rel_r,
    rel_b,
    rel_index,
};

pub const Rel = struct {
    from: []const u8,
    to: []const u8,
    label: []const u8,
    techn: []const u8,
    descr: []const u8,
    sprite: ?[]const u8,
    tags: ?[]const u8,
    link: ?[]const u8,
    kind: RelKind,
    offset_x: i32,
    offset_y: i32,
    line_color: ?scene.Color,
    text_color: ?scene.Color,

    pub fn init(from: []const u8, to: []const u8) Rel {
        return .{
            .from = from,
            .to = to,
            .label = "",
            .techn = "",
            .descr = "",
            .sprite = null,
            .tags = null,
            .link = null,
            .kind = .rel,
            .offset_x = 0,
            .offset_y = 0,
            .line_color = null,
            .text_color = null,
        };
    }
};

pub const Model = struct {
    c4_type: []const u8,
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    shapes: []const Element,
    boundaries: []const Boundary,
    rels: []const Rel,
    shape_in_row: u32,
    boundary_in_row: u32,

    pub const empty: Model = .{
        .c4_type = "",
        .title = null,
        .acc_title = null,
        .acc_descr = null,
        .shapes = &.{},
        .boundaries = &.{},
        .rels = &.{},
        .shape_in_row = default_shape_in_row,
        .boundary_in_row = default_boundary_in_row,
    };
};

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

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

const Attr = union(enum) {
    pos: []const u8,
    named: struct { key: []const u8, value: []const u8 },
};

const Call = struct {
    name: []const u8,
    attrs: []const Attr,
    trailing: []const u8,
};

const header_names = [_][]const u8{
    "C4Context",
    "C4Container",
    "C4Component",
    "C4Dynamic",
    "C4Deployment",
};

const BoundarySpec = struct {
    fallback_type: []const u8,
    fixed_type: bool = false,
    deployment: bool = false,
};

const boundary_specs: std.StaticStringMap(BoundarySpec) = .initComptime(.{
    .{ "Boundary", BoundarySpec{ .fallback_type = "system" } },
    .{ "Enterprise_Boundary", BoundarySpec{ .fallback_type = "ENTERPRISE", .fixed_type = true } },
    .{ "System_Boundary", BoundarySpec{ .fallback_type = "SYSTEM", .fixed_type = true } },
    .{ "Container_Boundary", BoundarySpec{ .fallback_type = "CONTAINER", .fixed_type = true } },
    .{ "Deployment_Node", BoundarySpec{ .fallback_type = "node", .deployment = true } },
    .{ "Node", BoundarySpec{ .fallback_type = "node", .deployment = true } },
    .{ "Node_L", BoundarySpec{ .fallback_type = "node", .deployment = true } },
    .{ "Node_R", BoundarySpec{ .fallback_type = "node", .deployment = true } },
});

const shape_kinds: std.StaticStringMap(Kind) = .initComptime(.{
    .{ "Person", .person },
    .{ "Person_Ext", .external_person },
    .{ "System", .system },
    .{ "SystemDb", .system_db },
    .{ "SystemQueue", .system_queue },
    .{ "System_Ext", .external_system },
    .{ "SystemDb_Ext", .external_system_db },
    .{ "SystemQueue_Ext", .external_system_queue },
    .{ "Container", .container },
    .{ "ContainerDb", .container_db },
    .{ "ContainerQueue", .container_queue },
    .{ "Container_Ext", .external_container },
    .{ "ContainerDb_Ext", .external_container_db },
    .{ "ContainerQueue_Ext", .external_container_queue },
    .{ "Component", .component },
    .{ "ComponentDb", .component_db },
    .{ "ComponentQueue", .component_queue },
    .{ "Component_Ext", .external_component },
    .{ "ComponentDb_Ext", .external_component_db },
    .{ "ComponentQueue_Ext", .external_component_queue },
});

const rel_kinds: std.StaticStringMap(RelKind) = .initComptime(.{
    .{ "Rel", .rel },
    .{ "BiRel", .birel },
    .{ "Rel_Up", .rel_u },
    .{ "Rel_U", .rel_u },
    .{ "Rel_Down", .rel_d },
    .{ "Rel_D", .rel_d },
    .{ "Rel_Left", .rel_l },
    .{ "Rel_L", .rel_l },
    .{ "Rel_Right", .rel_r },
    .{ "Rel_R", .rel_r },
    .{ "Rel_Back", .rel_b },
    .{ "RelIndex", .rel_index },
});

const element_slots_person = [_][]const u8{
    "alias", "label", "descr", "sprite", "tags", "link",
};
const element_slots_container = [_][]const u8{
    "alias", "label", "techn", "descr", "sprite", "tags", "link",
};
const boundary_slots_plain = [_][]const u8{ "alias", "label", "type", "tags", "link" };
const boundary_slots_fixed = [_][]const u8{ "alias", "label", "tags", "link" };
const boundary_slots_deployment = [_][]const u8{
    "alias", "label", "type", "descr", "sprite", "tags", "link",
};
const rel_slots = [_][]const u8{
    "from", "to", "label", "techn", "descr", "sprite", "tags", "link",
};
const element_style_slots = [_][]const u8{
    "alias", "bgColor", "fontColor", "borderColor", "shadowing",
    "shape", "sprite",  "techn",     "legendText",  "legendSprite",
};
const rel_style_slots = [_][]const u8{
    "from", "to", "textColor", "lineColor", "offsetX", "offsetY",
};

const Parser = struct {
    arena: Allocator,
    lines: LineIterator,
    shapes: std.ArrayList(Element) = .empty,
    boundaries: std.ArrayList(Boundary) = .empty,
    rels: std.ArrayList(Rel) = .empty,
    stack: std.ArrayList(u32) = .empty,
    pending_boundary: ?u32 = null,
    header_seen: bool = false,
    model: Model = .empty,

    fn currentParent(self: *const Parser) ?u32 {
        if (self.stack.items.len == 0) return null;
        return self.stack.items[self.stack.items.len - 1];
    }

    fn run(self: *Parser) !void {
        while (self.lines.next()) |raw_line| {
            const trimmed = mem.trim(u8, stripComment(raw_line), " \t\r");
            if (trimmed.len == 0) continue;
            try self.statement(trimmed);
        }
        if (!self.header_seen) return error.InvalidSyntax;
        if (self.pending_boundary != null) return error.InvalidSyntax;
        if (self.stack.items.len != 0) return error.InvalidSyntax;
    }

    fn statement(self: *Parser, line: []const u8) !void {
        if (self.pending_boundary) |pending| {
            if (!mem.eql(u8, line, "{")) return error.InvalidSyntax;
            try self.stack.append(self.arena, pending);
            self.pending_boundary = null;
            return;
        }
        if (!self.header_seen) {
            if (!isHeader(line)) return error.InvalidSyntax;
            self.model.c4_type = line;
            self.header_seen = true;
            return;
        }
        if (mem.eql(u8, line, "}")) {
            if (self.stack.items.len == 0) return error.InvalidSyntax;
            _ = self.stack.pop();
            return;
        }
        if (try self.other(line)) return;
        const open = mem.findScalar(u8, line, '(') orelse return error.InvalidSyntax;
        const call = try parseCall(self.arena, line, open);
        if (shape_kinds.get(call.name)) |kind| {
            try self.addElement(kind, call);
            return;
        }
        if (boundary_specs.get(call.name)) |spec| {
            try self.addBoundary(spec, call);
            return;
        }
        if (rel_kinds.get(call.name)) |kind| {
            try self.addRel(kind, call);
            return;
        }
        if (mem.eql(u8, call.name, "UpdateElementStyle")) {
            self.updateElementStyle(call);
            return;
        }
        if (mem.eql(u8, call.name, "UpdateRelStyle")) {
            self.updateRelStyle(call);
            return;
        }
        if (mem.eql(u8, call.name, "UpdateLayoutConfig")) {
            self.updateLayoutConfig(call);
            return;
        }
        // Unknown directives are ignored so future C4 additions stay renderable.
    }

    fn other(self: *Parser, line: []const u8) !bool {
        if (keywordRest(line, "title")) |rest| {
            self.model.title = try nonEmpty(self.arena, rest);
            return true;
        }
        if (keywordRest(line, "accDescription")) |rest| {
            self.model.acc_descr = try nonEmpty(self.arena, rest);
            return true;
        }
        if (keywordColonRest(line, "accTitle")) |rest| {
            const value = try nonEmpty(self.arena, stripColon(rest));
            self.model.acc_title = value;
            if (value != null and self.model.title == null) self.model.title = value;
            return true;
        }
        if (keywordColonRest(line, "accDescr")) |rest| {
            if (rest.len > 0 and rest[0] == '{') {
                self.model.acc_descr = try self.parseDescrBlock(rest[1..]);
            } else {
                self.model.acc_descr = try nonEmpty(self.arena, stripColon(rest));
            }
            return true;
        }
        if (keywordRest(line, "direction")) |_| return true;
        return false;
    }

    fn parseDescrBlock(self: *Parser, first: []const u8) !?[]const u8 {
        var buffer: std.ArrayList(u8) = .empty;
        if (mem.findScalar(u8, first, '}')) |close| {
            const value = mem.trim(u8, first[0..close], " \t");
            const result = try nonEmpty(self.arena, value);
            return result;
        }
        try appendBlockLine(self.arena, &buffer, mem.trim(u8, first, " \t"));
        while (self.lines.next()) |raw_line| {
            const line = mem.trim(u8, stripComment(raw_line), " \t\r");
            if (mem.findScalar(u8, line, '}')) |close| {
                try appendBlockLine(self.arena, &buffer, mem.trim(u8, line[0..close], " \t"));
                if (buffer.items.len == 0) return null;
                const result = try buffer.toOwnedSlice(self.arena);
                return result;
            }
            try appendBlockLine(self.arena, &buffer, line);
        }
        return error.InvalidSyntax;
    }

    fn addElement(self: *Parser, kind: Kind, call: Call) !void {
        if (call.attrs.len == 0) return error.InvalidSyntax;
        var el: Element = .init("", "", kind);
        el.parent = self.currentParent();
        const slots: []const []const u8 = if (isContainerKind(kind))
            &element_slots_container
        else
            &element_slots_person;
        for (call.attrs, 0..) |attr, index| {
            switch (attr) {
                .pos => |value| {
                    if (index < slots.len) setElementField(&el, slots[index], value);
                },
                .named => |kv| setElementField(&el, kv.key, kv.value),
            }
        }
        try self.shapes.append(self.arena, el);
    }

    fn addBoundary(self: *Parser, spec: BoundarySpec, call: Call) !void {
        if (call.attrs.len == 0) return error.InvalidSyntax;
        var boundary: Boundary = .init("", "");
        boundary.type_text = spec.fallback_type;
        boundary.deployment = spec.deployment;
        boundary.parent = self.currentParent();
        const slots: []const []const u8 = if (spec.deployment)
            &boundary_slots_deployment
        else if (spec.fixed_type)
            &boundary_slots_fixed
        else
            &boundary_slots_plain;
        for (call.attrs, 0..) |attr, index| {
            switch (attr) {
                .pos => |value| {
                    if (index < slots.len) setBoundaryField(&boundary, slots[index], value);
                },
                .named => |kv| setBoundaryField(&boundary, kv.key, kv.value),
            }
        }
        const boundary_index: u32 = @intCast(self.boundaries.items.len);
        try self.boundaries.append(self.arena, boundary);
        if (mem.eql(u8, call.trailing, "{")) {
            try self.stack.append(self.arena, boundary_index);
        } else if (call.trailing.len == 0) {
            self.pending_boundary = boundary_index;
        } else {
            return error.InvalidSyntax;
        }
    }

    fn addRel(self: *Parser, kind: RelKind, call: Call) !void {
        var rel: Rel = .init("", "");
        rel.kind = kind;
        const attrs = if (kind == .rel_index) dropFirst(call.attrs) else call.attrs;
        for (attrs, 0..) |attr, index| {
            switch (attr) {
                .pos => |value| {
                    if (index < rel_slots.len) setRelField(&rel, rel_slots[index], value);
                },
                .named => |kv| setRelField(&rel, kv.key, kv.value),
            }
        }
        if (rel.from.len == 0 or rel.to.len == 0) return error.InvalidSyntax;
        try self.rels.append(self.arena, rel);
    }

    fn updateElementStyle(self: *Parser, call: Call) void {
        var alias: []const u8 = "";
        for (call.attrs) |attr| {
            switch (attr) {
                .pos => |value| alias = value,
                .named => {},
            }
            if (alias.len > 0) break;
        }
        if (alias.len == 0) return;
        for (self.shapes.items) |*el| {
            if (mem.eql(u8, el.alias, alias)) {
                applyStylesToElement(el, call);
                return;
            }
        }
        for (self.boundaries.items) |*boundary| {
            if (mem.eql(u8, boundary.alias, alias)) {
                applyStylesToBoundary(boundary, call);
                return;
            }
        }
    }

    fn updateRelStyle(self: *Parser, call: Call) void {
        for (self.rels.items) |*rel| {
            if (matchRelTarget(rel, call.attrs)) {
                applyStylesToRel(rel, call.attrs);
                return;
            }
        }
    }

    fn updateLayoutConfig(self: *Parser, call: Call) void {
        for (call.attrs, 0..) |attr, index| {
            switch (attr) {
                .pos => |value| {
                    if (index == 0) applyLayoutValue(&self.model.shape_in_row, value);
                    if (index == 1) applyLayoutValue(&self.model.boundary_in_row, value);
                },
                .named => |kv| {
                    if (mem.eql(u8, kv.key, "c4ShapeInRow")) {
                        applyLayoutValue(&self.model.shape_in_row, kv.value);
                    } else if (mem.eql(u8, kv.key, "c4BoundaryInRow")) {
                        applyLayoutValue(&self.model.boundary_in_row, kv.value);
                    }
                },
            }
        }
    }

    fn finish(self: *Parser) !Model {
        var model = self.model;
        model.shapes = try self.shapes.toOwnedSlice(self.arena);
        model.boundaries = try self.boundaries.toOwnedSlice(self.arena);
        model.rels = try self.rels.toOwnedSlice(self.arena);
        return model;
    }
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var parser: Parser = .{ .arena = arena, .lines = .{ .rest = text } };
    try parser.run();
    return parser.finish();
}

fn isHeader(line: []const u8) bool {
    for (header_names) |name| {
        if (mem.eql(u8, line, name)) return true;
    }
    return false;
}

fn parseCall(arena: Allocator, line: []const u8, open: usize) !Call {
    const name = mem.trim(u8, line[0..open], " \t");
    if (name.len == 0) return error.InvalidSyntax;
    var attrs_owned: std.ArrayList(Attr) = .empty;
    var i: usize = open + 1;
    while (true) {
        skipSpaces(line, &i);
        if (i >= line.len) return error.InvalidSyntax;
        if (line[i] == ')') {
            i += 1;
            break;
        }
        if (line[i] == ',') {
            try attrs_owned.append(arena, .{ .pos = "" });
            i += 1;
            continue;
        }
        const attr = try parseAttr(line, &i);
        try attrs_owned.append(arena, attr);
        skipSpaces(line, &i);
        if (i >= line.len) return error.InvalidSyntax;
        if (line[i] == ',') {
            i += 1;
            continue;
        }
        if (line[i] == ')') {
            i += 1;
            break;
        }
        return error.InvalidSyntax;
    }
    return .{
        .name = name,
        .attrs = try attrs_owned.toOwnedSlice(arena),
        .trailing = mem.trim(u8, line[i..], " \t"),
    };
}

fn parseAttr(line: []const u8, cursor: *usize) !Attr {
    var i = cursor.*;
    if (line[i] == '"') {
        const end = mem.findScalarPos(u8, line, i + 1, '"') orelse return error.InvalidSyntax;
        cursor.* = end + 1;
        return .{ .pos = line[i + 1 .. end] };
    }
    if (line[i] == '$') {
        i += 1;
        const key_start = i;
        while (i < line.len and line[i] != '=' and line[i] != ',' and line[i] != ')') : (i += 1) {}
        if (i >= line.len or line[i] != '=') return error.InvalidSyntax;
        const key = mem.trim(u8, line[key_start..i], " \t");
        i += 1;
        skipSpaces(line, &i);
        if (i >= line.len) return error.InvalidSyntax;
        var value: []const u8 = "";
        if (line[i] == '"') {
            const end = mem.findScalarPos(u8, line, i + 1, '"') orelse return error.InvalidSyntax;
            value = line[i + 1 .. end];
            i = end + 1;
        } else {
            const start = i;
            while (i < line.len and line[i] != ',' and line[i] != ')') : (i += 1) {}
            value = mem.trim(u8, line[start..i], " \t");
        }
        cursor.* = i;
        return .{ .named = .{ .key = key, .value = value } };
    }
    const start = i;
    while (i < line.len and line[i] != ',' and line[i] != ')') : (i += 1) {}
    cursor.* = i;
    return .{ .pos = mem.trim(u8, line[start..i], " \t") };
}

fn skipSpaces(line: []const u8, cursor: *usize) void {
    while (cursor.* < line.len) {
        const byte = line[cursor.*];
        if (byte != ' ' and byte != '\t') break;
        cursor.* += 1;
    }
}

fn dropFirst(attrs: []const Attr) []const Attr {
    if (attrs.len == 0) return &.{};
    return attrs[1..];
}

fn setElementField(el: *Element, field: []const u8, value: []const u8) void {
    if (mem.eql(u8, field, "alias")) {
        el.alias = value;
    } else if (mem.eql(u8, field, "label")) {
        el.label = value;
    } else if (mem.eql(u8, field, "descr")) {
        el.descr = value;
    } else if (mem.eql(u8, field, "techn")) {
        el.techn = if (value.len == 0) null else value;
    } else if (mem.eql(u8, field, "tags")) {
        el.tags = if (value.len == 0) null else value;
    } else if (mem.eql(u8, field, "sprite")) {
        el.sprite = if (value.len == 0) null else value;
    } else if (mem.eql(u8, field, "link")) {
        el.link = if (value.len == 0) null else value;
    } else if (mem.eql(u8, field, "bgColor")) {
        el.fill_color = parseColor(value);
    } else if (mem.eql(u8, field, "fontColor")) {
        el.text_color = parseColor(value);
    } else if (mem.eql(u8, field, "borderColor")) {
        el.stroke_color = parseColor(value);
    }
}

fn setBoundaryField(boundary: *Boundary, field: []const u8, value: []const u8) void {
    if (mem.eql(u8, field, "alias")) {
        boundary.alias = value;
    } else if (mem.eql(u8, field, "label")) {
        boundary.label = value;
    } else if (mem.eql(u8, field, "type")) {
        boundary.type_text = value;
    } else if (mem.eql(u8, field, "descr")) {
        boundary.descr = value;
    } else if (mem.eql(u8, field, "tags")) {
        boundary.tags = if (value.len == 0) null else value;
    } else if (mem.eql(u8, field, "link")) {
        boundary.link = if (value.len == 0) null else value;
    } else if (mem.eql(u8, field, "bgColor")) {
        boundary.fill_color = parseColor(value);
    } else if (mem.eql(u8, field, "fontColor")) {
        boundary.text_color = parseColor(value);
    } else if (mem.eql(u8, field, "borderColor")) {
        boundary.stroke_color = parseColor(value);
    }
}

fn setRelField(rel: *Rel, field: []const u8, value: []const u8) void {
    if (mem.eql(u8, field, "from")) {
        rel.from = value;
    } else if (mem.eql(u8, field, "to")) {
        rel.to = value;
    } else if (mem.eql(u8, field, "label")) {
        rel.label = value;
    } else if (mem.eql(u8, field, "techn")) {
        rel.techn = value;
    } else if (mem.eql(u8, field, "descr")) {
        rel.descr = value;
    } else if (mem.eql(u8, field, "sprite")) {
        rel.sprite = if (value.len == 0) null else value;
    } else if (mem.eql(u8, field, "tags")) {
        rel.tags = if (value.len == 0) null else value;
    } else if (mem.eql(u8, field, "link")) {
        rel.link = if (value.len == 0) null else value;
    } else if (mem.eql(u8, field, "textColor")) {
        rel.text_color = parseColor(value);
    } else if (mem.eql(u8, field, "lineColor")) {
        rel.line_color = parseColor(value);
    } else if (mem.eql(u8, field, "offsetX")) {
        rel.offset_x = clampOffset(parseInt(value));
    } else if (mem.eql(u8, field, "offsetY")) {
        rel.offset_y = clampOffset(parseInt(value));
    }
}

fn parseInt(value: []const u8) i32 {
    const trimmed = mem.trim(u8, value, " \t");
    return std.fmt.parseInt(i32, trimmed, 10) catch 0;
}

fn clampOffset(value: i32) i32 {
    return @max(-rel_offset_limit, @min(rel_offset_limit, value));
}

fn applyStylesToElement(el: *Element, call: Call) void {
    for (call.attrs, 0..) |attr, index| {
        if (index >= element_style_slots.len) continue;
        const field = element_style_slots[index];
        switch (attr) {
            .pos => |value| if (index > 0) setElementField(el, field, value),
            .named => |kv| setElementField(el, kv.key, kv.value),
        }
    }
}

fn applyStylesToBoundary(boundary: *Boundary, call: Call) void {
    for (call.attrs, 0..) |attr, index| {
        if (index >= element_style_slots.len) continue;
        const field = element_style_slots[index];
        switch (attr) {
            .pos => |value| if (index > 0) setBoundaryField(boundary, field, value),
            .named => |kv| setBoundaryField(boundary, kv.key, kv.value),
        }
    }
}

fn matchRelTarget(rel: *const Rel, attrs: []const Attr) bool {
    var from: []const u8 = "";
    var to: []const u8 = "";
    for (attrs, 0..) |attr, index| {
        if (index >= rel_style_slots.len) continue;
        const field = rel_style_slots[index];
        switch (attr) {
            .pos => |value| {
                if (mem.eql(u8, field, "from")) from = value;
                if (mem.eql(u8, field, "to")) to = value;
            },
            .named => |kv| {
                if (mem.eql(u8, kv.key, "from")) from = kv.value;
                if (mem.eql(u8, kv.key, "to")) to = kv.value;
            },
        }
    }
    return mem.eql(u8, rel.from, from) and mem.eql(u8, rel.to, to);
}

fn applyStylesToRel(rel: *Rel, attrs: []const Attr) void {
    for (attrs, 0..) |attr, index| {
        if (index >= rel_style_slots.len) continue;
        const field = rel_style_slots[index];
        switch (attr) {
            .pos => |value| if (index >= 2) setRelField(rel, field, value),
            .named => |kv| setRelField(rel, kv.key, kv.value),
        }
    }
}

fn applyLayoutValue(slot: *u32, value: []const u8) void {
    const n = std.fmt.parseInt(u32, mem.trim(u8, value, " \t"), 10) catch return;
    if (n == 0) return;
    slot.* = @min(n, layout_rows_max);
}

fn isContainerKind(kind: Kind) bool {
    return switch (kind) {
        .container,
        .container_db,
        .container_queue,
        .external_container,
        .external_container_db,
        .external_container_queue,
        .component,
        .component_db,
        .component_queue,
        .external_component,
        .external_component_db,
        .external_component_queue,
        => true,
        else => false,
    };
}

fn isExternalKind(kind: Kind) bool {
    return switch (kind) {
        .external_person,
        .external_system,
        .external_system_db,
        .external_system_queue,
        .external_container,
        .external_container_db,
        .external_container_queue,
        .external_component,
        .external_component_db,
        .external_component_queue,
        => true,
        else => false,
    };
}

fn kindLabel(kind: Kind) []const u8 {
    return switch (kind) {
        .person => "<<person>>",
        .external_person => "<<external_person>>",
        .system => "<<system>>",
        .system_db => "<<system_db>>",
        .system_queue => "<<system_queue>>",
        .external_system => "<<external_system>>",
        .external_system_db => "<<external_system_db>>",
        .external_system_queue => "<<external_system_queue>>",
        .container => "<<container>>",
        .container_db => "<<container_db>>",
        .container_queue => "<<container_queue>>",
        .external_container => "<<external_container>>",
        .external_container_db => "<<external_container_db>>",
        .external_container_queue => "<<external_container_queue>>",
        .component => "<<component>>",
        .component_db => "<<component_db>>",
        .component_queue => "<<component_queue>>",
        .external_component => "<<external_component>>",
        .external_component_db => "<<external_component_db>>",
        .external_component_queue => "<<external_component_queue>>",
    };
}

fn stripComment(line: []const u8) []const u8 {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < line.len) {
        const byte = line[i];
        if (quote != 0) {
            if (byte == quote) quote = 0;
            i += 1;
            continue;
        }
        if (byte == '"') {
            quote = byte;
            i += 1;
            continue;
        }
        if (byte == '%' and i + 1 < line.len and line[i + 1] == '%') return line[0..i];
        i += 1;
    }
    return line;
}

fn keywordRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    if (line.len == word.len) return "";
    const next = line[word.len];
    if (next != ' ' and next != '\t') return null;
    return mem.trim(u8, line[word.len..], " \t");
}

fn keywordColonRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    if (line.len == word.len) return "";
    const next = line[word.len];
    if (next != ' ' and next != '\t' and next != ':') return null;
    return mem.trim(u8, line[word.len..], " \t");
}

fn stripColon(rest: []const u8) []const u8 {
    const trimmed = mem.trim(u8, rest, " \t");
    if (trimmed.len > 0 and trimmed[0] == ':') return mem.trim(u8, trimmed[1..], " \t");
    return trimmed;
}

fn nonEmpty(arena: Allocator, value: []const u8) !?[]const u8 {
    const trimmed = mem.trim(u8, value, " \t");
    if (trimmed.len == 0) return null;
    const copy = try arena.dupe(u8, trimmed);
    return copy;
}

fn appendBlockLine(arena: Allocator, buffer: *std.ArrayList(u8), line: []const u8) !void {
    if (line.len == 0) return;
    if (buffer.items.len > 0) try buffer.append(arena, '\n');
    try buffer.appendSlice(arena, line);
}

// ---------------------------------------------------------------------------
// Colors
// ---------------------------------------------------------------------------

const NamedColor = struct { name: []const u8, rgb: u24 };

const named_colors = [_]NamedColor{
    .{ .name = "red", .rgb = 0xFF0000 },
    .{ .name = "blue", .rgb = 0x0000FF },
    .{ .name = "grey", .rgb = 0x808080 },
    .{ .name = "gray", .rgb = 0x808080 },
    .{ .name = "white", .rgb = 0xFFFFFF },
    .{ .name = "black", .rgb = 0x000000 },
    .{ .name = "green", .rgb = 0x008000 },
    .{ .name = "yellow", .rgb = 0xFFFF00 },
    .{ .name = "orange", .rgb = 0xFFA500 },
    .{ .name = "purple", .rgb = 0x800080 },
    .{ .name = "pink", .rgb = 0xFFC0CB },
    .{ .name = "cyan", .rgb = 0x00FFFF },
    .{ .name = "brown", .rgb = 0xA52A2A },
    .{ .name = "lightblue", .rgb = 0xADD8E6 },
    .{ .name = "lightgrey", .rgb = 0xD3D3D3 },
};

fn parseColor(raw: []const u8) ?scene.Color {
    const value = mem.trim(u8, raw, " \t");
    if (value.len == 0) return null;
    if (value[0] == '#') return parseHexColor(value[1..]);
    for (named_colors) |entry| {
        if (std.ascii.eqlIgnoreCase(value, entry.name)) return rgbColor(entry.rgb);
    }
    return null;
}

fn rgbColor(rgb: u24) scene.Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
        .a = 1.0,
    };
}

fn parseHexColor(hex: []const u8) ?scene.Color {
    if (hex.len == 3) {
        const r = hexDigit(hex[0]) orelse return null;
        const g = hexDigit(hex[1]) orelse return null;
        const b = hexDigit(hex[2]) orelse return null;
        return .{ .r = r * 17, .g = g * 17, .b = b * 17, .a = 1.0 };
    }
    if (hex.len == 6) {
        const r1 = hexDigit(hex[0]) orelse return null;
        const r2 = hexDigit(hex[1]) orelse return null;
        const g1 = hexDigit(hex[2]) orelse return null;
        const g2 = hexDigit(hex[3]) orelse return null;
        const b1 = hexDigit(hex[4]) orelse return null;
        const b2 = hexDigit(hex[5]) orelse return null;
        return .{ .r = r1 * 16 + r2, .g = g1 * 16 + g2, .b = b1 * 16 + b2, .a = 1.0 };
    }
    return null;
}

fn hexDigit(byte: u8) ?u8 {
    if (byte >= '0' and byte <= '9') return byte - '0';
    if (byte >= 'a' and byte <= 'f') return byte - 'a' + 10;
    if (byte >= 'A' and byte <= 'F') return byte - 'A' + 10;
    return null;
}

// ---------------------------------------------------------------------------
// Text measurement and markup decoding
// ---------------------------------------------------------------------------

const MeasuredLines = struct {
    lines: []const []const u8 = &.{},
    width: f32 = 0,
    height: f32 = 0,
    size: f32 = 16,
    line_h: f32 = 22,
    weight: scene.FontWeight = .normal,

    fn empty(self: *const MeasuredLines) bool {
        return self.lines.len == 0;
    }
};

const ShapeText = struct {
    badge: MeasuredLines,
    label: MeasuredLines,
    tech: MeasuredLines,
    descr: MeasuredLines,
};

const BoundaryText = struct {
    label: MeasuredLines,
    kind: MeasuredLines,
    descr: MeasuredLines,
    width: f32 = 0,
    height: f32 = 0,
};

const RelLabel = struct {
    label: MeasuredLines,
    techn: MeasuredLines,
    rect: scene.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },

    fn empty(self: *const RelLabel) bool {
        return self.label.empty() and self.techn.empty();
    }
};

fn layoutTextWidth(
    measurer: text_mod.TextMeasurer,
    text: []const u8,
    size: f32,
    style: text_mod.Style,
) f32 {
    return measurer.width(text, size, style) * font_safety;
}

fn measureBlock(
    arena: Allocator,
    measurer: text_mod.TextMeasurer,
    raw: []const u8,
    size: f32,
    style: text_mod.Style,
    max_width: f32,
    weight: scene.FontWeight,
) !MeasuredLines {
    const line_h = size * line_height_factor;
    if (raw.len == 0) {
        return .{ .size = size, .line_h = line_h, .weight = weight };
    }
    const decoded = try decodeMarkup(arena, raw);
    var lines: std.ArrayList([]const u8) = .empty;
    var max_line_w: f32 = 0;
    var start: usize = 0;
    while (start <= decoded.len) {
        const end = mem.findScalarPos(u8, decoded, start, '\n') orelse decoded.len;
        try wrapParagraph(
            arena,
            measurer,
            decoded[start..end],
            size,
            style,
            max_width,
            &lines,
            &max_line_w,
        );
        if (end >= decoded.len) break;
        start = end + 1;
    }
    if (lines.items.len == 0) {
        return .{ .size = size, .line_h = line_h, .weight = weight };
    }
    const line_count: f32 = @floatFromInt(lines.items.len);
    return .{
        .lines = try lines.toOwnedSlice(arena),
        .width = max_line_w,
        .height = line_count * line_h,
        .size = size,
        .line_h = line_h,
        .weight = weight,
    };
}

fn wrapParagraph(
    arena: Allocator,
    measurer: text_mod.TextMeasurer,
    para: []const u8,
    size: f32,
    style: text_mod.Style,
    max_width: f32,
    out: *std.ArrayList([]const u8),
    max_line_w: *f32,
) !void {
    const trimmed = mem.trim(u8, para, " \t\r");
    if (trimmed.len == 0) return;
    const full_w = layoutTextWidth(measurer, trimmed, size, style);
    if (full_w <= max_width) {
        try out.append(arena, trimmed);
        if (full_w > max_line_w.*) max_line_w.* = full_w;
        return;
    }
    const space_w = layoutTextWidth(measurer, " ", size, style);
    var buf: std.ArrayList(u8) = .empty;
    var line_w: f32 = 0;
    var i: usize = 0;
    while (i < trimmed.len) {
        while (i < trimmed.len and (trimmed[i] == ' ' or trimmed[i] == '\t')) i += 1;
        if (i >= trimmed.len) break;
        const start = i;
        while (i < trimmed.len and trimmed[i] != ' ' and trimmed[i] != '\t') i += 1;
        const word = trimmed[start..i];
        const word_w = layoutTextWidth(measurer, word, size, style);
        if (buf.items.len == 0) {
            try buf.appendSlice(arena, word);
            line_w = word_w;
        } else if (line_w + space_w + word_w <= max_width) {
            try buf.append(arena, ' ');
            try buf.appendSlice(arena, word);
            line_w += space_w + word_w;
        } else {
            try finishWrappedLine(arena, &buf, out, max_line_w, line_w);
            try buf.appendSlice(arena, word);
            line_w = word_w;
        }
    }
    if (buf.items.len > 0) try finishWrappedLine(arena, &buf, out, max_line_w, line_w);
}

fn finishWrappedLine(
    arena: Allocator,
    buf: *std.ArrayList(u8),
    out: *std.ArrayList([]const u8),
    max_line_w: *f32,
    line_w: f32,
) !void {
    const copy = try arena.dupe(u8, buf.items);
    try out.append(arena, copy);
    if (line_w > max_line_w.*) max_line_w.* = line_w;
    buf.clearRetainingCapacity();
}

fn decodeMarkup(arena: Allocator, raw: []const u8) ![]const u8 {
    if (mem.findScalar(u8, raw, '<') == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '<') {
            if (matchBreakTag(raw[i..])) |tag_len| {
                try out.append(arena, '\n');
                i += tag_len;
                continue;
            }
            if (matchStripTag(raw[i..])) |tag_len| {
                i += tag_len;
                continue;
            }
        }
        try out.append(arena, raw[i]);
        i += 1;
    }
    const result = try out.toOwnedSlice(arena);
    return result;
}

fn matchBreakTag(rest: []const u8) ?usize {
    if (rest.len < 4 or rest[0] != '<') return null;
    if (!std.ascii.eqlIgnoreCase(rest[1..3], "br")) return null;
    var i: usize = 3;
    while (i < rest.len and i <= 6) : (i += 1) {
        const byte = rest[i];
        if (byte == '>') return i + 1;
        if (byte != ' ' and byte != '/') return null;
    }
    return null;
}

fn matchStripTag(rest: []const u8) ?usize {
    const tags = [_][]const u8{
        "<b>", "</b>", "<i>", "</i>", "<strong>", "</strong>", "<em>", "</em>",
    };
    for (tags) |tag| {
        if (rest.len >= tag.len and std.ascii.eqlIgnoreCase(rest[0..tag.len], tag)) return tag.len;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------

const EndpointRef = struct {
    kind: enum { shape, boundary },
    index: u32,
};

const Bounds = struct {
    min_x: f32 = math.inf(f32),
    min_y: f32 = math.inf(f32),
    max_x: f32 = -math.inf(f32),
    max_y: f32 = -math.inf(f32),

    fn includePoint(self: *Bounds, p: scene.Point) void {
        self.min_x = @min(self.min_x, p.x);
        self.min_y = @min(self.min_y, p.y);
        self.max_x = @max(self.max_x, p.x);
        self.max_y = @max(self.max_y, p.y);
    }

    fn includeRect(self: *Bounds, r: scene.Rect) void {
        self.includePoint(.{ .x = r.x, .y = r.y });
        self.includePoint(.{ .x = r.x + r.w, .y = r.y + r.h });
    }

    fn empty(self: *const Bounds) bool {
        return self.min_x > self.max_x;
    }
};

const Layouter = struct {
    arena: Allocator,
    m: *const Model,
    opts: Options,
    th: theme.Theme,

    shape_text: []ShapeText = &.{},
    shape_w: []f32 = &.{},
    shape_h: []f32 = &.{},
    shape_rel_x: []f32 = &.{},
    shape_rel_y: []f32 = &.{},
    shape_abs_x: []f32 = &.{},
    shape_abs_y: []f32 = &.{},

    boundary_text: []BoundaryText = &.{},
    boundary_w: []f32 = &.{},
    boundary_h: []f32 = &.{},
    boundary_rel_x: []f32 = &.{},
    boundary_rel_y: []f32 = &.{},
    boundary_abs_x: []f32 = &.{},
    boundary_abs_y: []f32 = &.{},

    rel_points: [][]const scene.Point = &.{},
    rel_labels: []RelLabel = &.{},

    root_w: f32 = 0,
    root_h: f32 = 0,
};

pub fn layout(arena: Allocator, model: *const Model, opts: Options) !scene.Scene {
    if (model.rels.len > opts.limits.max_edges) return error.TooManyEdges;
    var l: Layouter = .{ .arena = arena, .m = model, .opts = opts, .th = opts.theme };
    try measureAll(&l);
    try layoutHierarchy(&l);
    try placeAbsolute(&l);
    try buildRelations(&l);
    const result = try emit(&l);
    return result;
}

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, &model, opts);
}

fn badgeString(el: Element) []const u8 {
    return kindLabel(el.kind);
}

fn measureShape(l: *Layouter, index: usize, el: Element) !void {
    const th = l.th;
    const measurer = l.opts.measurer;
    const badge = try measureBlock(
        l.arena,
        measurer,
        badgeString(el),
        th.font_size - 4,
        .{},
        badge_wrap,
        .normal,
    );
    const label = try measureBlock(
        l.arena,
        measurer,
        el.label,
        th.font_size,
        .{ .bold = true },
        label_wrap,
        .bold,
    );
    var tech: MeasuredLines = .{};
    if (el.techn) |raw_tech| {
        if (raw_tech.len > 0) {
            const tech_raw = try l.arena.print("[{s}]", .{raw_tech});
            tech = try measureBlock(
                l.arena,
                measurer,
                tech_raw,
                th.font_size - 3,
                .{},
                descr_wrap,
                .normal,
            );
        }
    }
    const descr = try measureBlock(
        l.arena,
        measurer,
        el.descr,
        th.font_size - 3,
        .{},
        descr_wrap,
        .normal,
    );
    l.shape_text[index] = .{ .badge = badge, .label = label, .tech = tech, .descr = descr };
    const text_w = @max(@max(badge.width, label.width), @max(tech.width, descr.width));
    l.shape_w[index] = @max(shape_width_min, text_w + 2 * shape_pad_x);
    const sections: f32 = @floatFromInt(countSections(badge, label, tech, descr));
    const gaps = if (sections > 1) (sections - 1) * section_gap else 0;
    const text_h = badge.height + label.height + tech.height + descr.height + gaps;
    l.shape_h[index] = @max(shape_height_min, text_h + 2 * shape_pad_y);
}

fn countSections(
    badge: MeasuredLines,
    label: MeasuredLines,
    tech: MeasuredLines,
    descr: MeasuredLines,
) u32 {
    var count: u32 = 0;
    if (!badge.empty()) count += 1;
    if (!label.empty()) count += 1;
    if (!tech.empty()) count += 1;
    if (!descr.empty()) count += 1;
    return count;
}

fn measureBoundary(l: *Layouter, index: usize, boundary: Boundary) !void {
    const th = l.th;
    const measurer = l.opts.measurer;
    const label = try measureBlock(
        l.arena,
        measurer,
        boundary.label,
        th.font_size,
        .{ .bold = true },
        header_wrap,
        .bold,
    );
    var kind: MeasuredLines = .{
        .size = th.font_size - 3,
        .line_h = (th.font_size - 3) * line_height_factor,
    };
    if (boundary.type_text.len > 0) {
        const raw = try l.arena.print("[{s}]", .{boundary.type_text});
        kind = try measureBlock(
            l.arena,
            measurer,
            raw,
            th.font_size - 3,
            .{},
            header_wrap,
            .normal,
        );
    }
    const descr = try measureBlock(
        l.arena,
        measurer,
        boundary.descr,
        th.font_size - 3,
        .{},
        header_wrap,
        .normal,
    );
    const width = @max(label.width, @max(kind.width, descr.width));
    const height = label.height + kind.height + descr.height;
    l.boundary_text[index] = .{
        .label = label,
        .kind = kind,
        .descr = descr,
        .width = width,
        .height = height,
    };
}

fn measureAll(l: *Layouter) !void {
    const shape_count = l.m.shapes.len;
    const boundary_count = l.m.boundaries.len;
    l.shape_text = try l.arena.alloc(ShapeText, shape_count);
    l.shape_w = try l.arena.alloc(f32, shape_count);
    l.shape_h = try l.arena.alloc(f32, shape_count);
    l.shape_rel_x = try l.arena.alloc(f32, shape_count);
    l.shape_rel_y = try l.arena.alloc(f32, shape_count);
    l.shape_abs_x = try l.arena.alloc(f32, shape_count);
    l.shape_abs_y = try l.arena.alloc(f32, shape_count);
    for (l.m.shapes, 0..) |el, index| try measureShape(l, index, el);

    l.boundary_text = try l.arena.alloc(BoundaryText, boundary_count);
    l.boundary_w = try l.arena.alloc(f32, boundary_count);
    l.boundary_h = try l.arena.alloc(f32, boundary_count);
    l.boundary_rel_x = try l.arena.alloc(f32, boundary_count);
    l.boundary_rel_y = try l.arena.alloc(f32, boundary_count);
    l.boundary_abs_x = try l.arena.alloc(f32, boundary_count);
    l.boundary_abs_y = try l.arena.alloc(f32, boundary_count);
    l.rel_points = try l.arena.alloc([]const scene.Point, l.m.rels.len);
    l.rel_labels = try l.arena.alloc(RelLabel, l.m.rels.len);
    for (l.m.boundaries, 0..) |boundary, index| try measureBoundary(l, index, boundary);
    for (l.rel_labels) |*label| label.* = .{ .label = .{}, .techn = .{} };
}

fn layoutHierarchy(l: *Layouter) !void {
    var rev: usize = l.m.boundaries.len;
    while (rev > 0) {
        rev -= 1;
        try layoutContainer(l, @intCast(rev));
    }
    try layoutContainer(l, null);
}

fn collectChildren(
    l: *Layouter,
    container: ?u32,
    shape_ids: *std.ArrayList(u32),
    boundary_ids: *std.ArrayList(u32),
) !void {
    for (l.m.shapes, 0..) |el, index| {
        if (optionalEq(el.parent, container)) {
            try shape_ids.append(l.arena, @intCast(index));
        }
    }
    for (l.m.boundaries, 0..) |boundary, index| {
        if (optionalEq(boundary.parent, container)) {
            try boundary_ids.append(l.arena, @intCast(index));
        }
    }
}

fn optionalEq(a: ?u32, b: ?u32) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return a.? == b.?;
}

fn layoutContainer(l: *Layouter, container: ?u32) !void {
    var shape_ids: std.ArrayList(u32) = .empty;
    var boundary_ids: std.ArrayList(u32) = .empty;
    try collectChildren(l, container, &shape_ids, &boundary_ids);

    var content_left: f32 = 0;
    var content_top: f32 = 0;
    if (container) |c| {
        content_left = boundary_pad_x;
        content_top = boundary_header_top + l.boundary_text[c].height + boundary_header_gap;
    }

    const shape_block = try layoutShapeRows(l, shape_ids.items);
    var cursor_y = shape_block.height;
    if (shape_ids.items.len > 0 and boundary_ids.items.len > 0) cursor_y += shapes_boundaries_gap;
    const boundary_block = try layoutBoundaryRows(l, boundary_ids.items, cursor_y);

    const content_w = @max(shape_block.width, boundary_block.width);
    const content_h = cursor_y + boundary_block.height;

    if (container) |c| {
        const header_w = l.boundary_text[c].width;
        l.boundary_w[c] = @max(@max(content_w, header_w) + 2 * boundary_pad_x, boundary_min_width);
        l.boundary_h[c] = content_top + content_h + boundary_pad_bottom;
        for (shape_ids.items) |id| {
            l.shape_rel_x[id] += content_left;
            l.shape_rel_y[id] += content_top;
        }
        for (boundary_ids.items) |id| {
            l.boundary_rel_x[id] += content_left;
            l.boundary_rel_y[id] += content_top;
        }
    } else {
        l.root_w = content_w;
        l.root_h = content_h;
    }
}

const BlockExtent = struct { width: f32, height: f32 };

fn layoutShapeRows(l: *Layouter, ids: []const u32) !BlockExtent {
    const per_row = @max(l.m.shape_in_row, 1);
    var y: f32 = 0;
    var max_width: f32 = 0;
    var index: usize = 0;
    while (index < ids.len) {
        const row_end = @min(index + per_row, ids.len);
        var row_h: f32 = 0;
        for (ids[index..row_end]) |id| row_h = @max(row_h, l.shape_h[id]);
        var x: f32 = 0;
        for (ids[index..row_end]) |id| {
            l.shape_rel_x[id] = x;
            l.shape_rel_y[id] = y;
            l.shape_h[id] = row_h;
            x += l.shape_w[id] + shape_gap_x;
        }
        max_width = @max(max_width, x - shape_gap_x);
        y += row_h + shape_gap_y;
        index = row_end;
    }
    const height = if (ids.len > 0) y - shape_gap_y else 0;
    return .{ .width = max_width, .height = height };
}

fn layoutBoundaryRows(l: *Layouter, ids: []const u32, start_y: f32) !BlockExtent {
    const per_row = @max(l.m.boundary_in_row, 1);
    var y: f32 = start_y;
    var max_width: f32 = 0;
    var index: usize = 0;
    while (index < ids.len) {
        const row_end = @min(index + per_row, ids.len);
        var row_h: f32 = 0;
        for (ids[index..row_end]) |id| row_h = @max(row_h, l.boundary_h[id]);
        var x: f32 = 0;
        for (ids[index..row_end]) |id| {
            l.boundary_rel_x[id] = x;
            l.boundary_rel_y[id] = y;
            x += l.boundary_w[id] + boundary_gap_x;
        }
        max_width = @max(max_width, x - boundary_gap_x);
        y += row_h + boundary_gap_y;
        index = row_end;
    }
    const height = if (ids.len > 0) y - boundary_gap_y - start_y else 0;
    return .{ .width = max_width, .height = height };
}

fn placeAbsolute(l: *Layouter) !void {
    const boundary_count = l.m.boundaries.len;
    for (l.m.boundaries, 0..) |boundary, index| {
        var base_x: f32 = 0;
        var base_y: f32 = 0;
        if (boundary.parent) |parent| {
            if (parent >= index) return error.InvalidModel;
            base_x = l.boundary_abs_x[parent];
            base_y = l.boundary_abs_y[parent];
        }
        l.boundary_abs_x[index] = base_x + l.boundary_rel_x[index];
        l.boundary_abs_y[index] = base_y + l.boundary_rel_y[index];
    }
    for (l.m.shapes, 0..) |el, index| {
        var base_x: f32 = 0;
        var base_y: f32 = 0;
        if (el.parent) |parent| {
            if (parent >= boundary_count) return error.InvalidModel;
            base_x = l.boundary_abs_x[parent];
            base_y = l.boundary_abs_y[parent];
        }
        l.shape_abs_x[index] = base_x + l.shape_rel_x[index];
        l.shape_abs_y[index] = base_y + l.shape_rel_y[index];
    }
}

fn shapeRect(l: *const Layouter, index: usize) scene.Rect {
    return .{
        .x = l.shape_abs_x[index],
        .y = l.shape_abs_y[index],
        .w = l.shape_w[index],
        .h = l.shape_h[index],
    };
}

fn boundaryRect(l: *const Layouter, index: usize) scene.Rect {
    return .{
        .x = l.boundary_abs_x[index],
        .y = l.boundary_abs_y[index],
        .w = l.boundary_w[index],
        .h = l.boundary_h[index],
    };
}

const RouteObstacle = struct {
    rect: scene.Rect,
    shape_index: ?usize = null,
};

const RouteChoice = struct {
    points: [6]scene.Point = undefined,
    len: usize = 0,
    distance: f32 = math.inf(f32),
};

fn buildRelations(l: *Layouter) !void {
    var lookup: std.StringHashMapUnmanaged(EndpointRef) = .empty;
    for (l.m.boundaries, 0..) |boundary, index| {
        if (boundary.alias.len == 0) continue;
        try lookup.put(l.arena, boundary.alias, .{ .kind = .boundary, .index = @intCast(index) });
    }
    for (l.m.shapes, 0..) |el, index| {
        if (el.alias.len == 0) continue;
        try lookup.put(l.arena, el.alias, .{ .kind = .shape, .index = @intCast(index) });
    }
    var obstacles: std.ArrayList(RouteObstacle) = .empty;
    for (0..l.m.shapes.len) |shape_index| {
        try obstacles.append(l.arena, .{
            .rect = shapeRect(l, shape_index),
            .shape_index = shape_index,
        });
    }
    for (0..l.m.boundaries.len) |boundary_index| {
        const header = boundaryHeaderRect(l, boundary_index);
        if (header.w > 0 and header.h > 0) {
            try obstacles.append(l.arena, .{ .rect = header });
        }
    }
    for (l.m.rels, 0..) |rel, index| {
        const from_ref = lookup.get(rel.from) orelse return error.UnknownElement;
        const to_ref = lookup.get(rel.to) orelse return error.UnknownElement;
        const from_rect = endpointRect(l, from_ref);
        const to_rect = endpointRect(l, to_ref);
        l.rel_points[index] = try routeBetween(
            l,
            from_rect,
            to_rect,
            from_ref,
            to_ref,
            obstacles.items,
        );
        l.rel_labels[index] = try measureRelLabel(
            l,
            rel,
            l.rel_points[index],
            l.rel_labels[0..index],
        );
    }
    resolveRelLabelOverlaps(l);
}

fn endpointRect(l: *const Layouter, ref: EndpointRef) scene.Rect {
    return switch (ref.kind) {
        .shape => shapeRect(l, ref.index),
        .boundary => boundaryRect(l, ref.index),
    };
}

fn routeBetween(
    l: *const Layouter,
    from: scene.Rect,
    to: scene.Rect,
    from_ref: EndpointRef,
    to_ref: EndpointRef,
    obstacles: []const RouteObstacle,
) ![]const scene.Point {
    if (overlaps(from, to) or sameRectCenter(from, to)) {
        return clippedStraightRoute(l.arena, from, to);
    }
    const fc = from.center();
    const tc = to.center();
    const dx = tc.x - fc.x;
    const dy = tc.y - fc.y;
    const horizontal = @abs(dx) >= @abs(dy);
    var choice: RouteChoice = .{};
    if (horizontal) {
        const rightward = dx >= 0;
        const start: scene.Point = if (rightward)
            .{ .x = from.x + from.w, .y = fc.y }
        else
            .{ .x = from.x, .y = fc.y };
        const end: scene.Point = if (rightward)
            .{ .x = to.x, .y = tc.y }
        else
            .{ .x = to.x + to.w, .y = tc.y };
        const forward = if (rightward) start.x <= end.x else start.x >= end.x;
        if (!forward) return clippedStraightRoute(l.arena, from, to);
        const dir: f32 = if (rightward) 1 else -1;
        considerHorizontalRoutes(
            &choice,
            start,
            end,
            .{ .x = start.x + dir * route_port_stub, .y = start.y },
            .{ .x = end.x - dir * route_port_stub, .y = end.y },
            obstacles,
            from_ref,
            to_ref,
        );
    } else {
        const downward = dy >= 0;
        const start: scene.Point = if (downward)
            .{ .x = fc.x, .y = from.y + from.h }
        else
            .{ .x = fc.x, .y = from.y };
        const end: scene.Point = if (downward)
            .{ .x = tc.x, .y = to.y }
        else
            .{ .x = tc.x, .y = to.y + to.h };
        const forward = if (downward) start.y <= end.y else start.y >= end.y;
        if (!forward) return clippedStraightRoute(l.arena, from, to);
        const dir: f32 = if (downward) 1 else -1;
        considerVerticalRoutes(
            &choice,
            start,
            end,
            .{ .x = start.x, .y = start.y + dir * route_port_stub },
            .{ .x = end.x, .y = end.y - dir * route_port_stub },
            obstacles,
            from_ref,
            to_ref,
        );
    }
    if (choice.len > 0) {
        const result = try l.arena.alloc(scene.Point, choice.len);
        for (choice.points[0..choice.len], 0..) |point, i| result[i] = point;
        return result;
    }
    if (horizontal) return horizontalRoute(l.arena, from, to, dx >= 0);
    return verticalRoute(l.arena, from, to, dy >= 0);
}

fn considerHorizontalRoutes(
    choice: *RouteChoice,
    start: scene.Point,
    end: scene.Point,
    start_stub: scene.Point,
    end_stub: scene.Point,
    obstacles: []const RouteObstacle,
    from_ref: EndpointRef,
    to_ref: EndpointRef,
) void {
    var buf: [6]scene.Point = undefined;
    if (@abs(start.y - end.y) < 0.01) {
        buf[0] = start;
        buf[1] = end;
        considerRoute(choice, buf[0..2], obstacles, from_ref, to_ref);
    }
    const mid_x = (start.x + end.x) / 2;
    buf[0] = start;
    buf[1] = .{ .x = mid_x, .y = start.y };
    buf[2] = .{ .x = mid_x, .y = end.y };
    buf[3] = end;
    considerRoute(choice, buf[0..4], obstacles, from_ref, to_ref);
    for (obstacles) |obstacle| {
        const rect = obstacle.rect;
        const corridors = [_]f32{
            rect.y - route_clearance,
            rect.y + rect.h + route_clearance,
        };
        for (corridors) |corridor_y| {
            buf[0] = start;
            buf[1] = start_stub;
            buf[2] = .{ .x = start_stub.x, .y = corridor_y };
            buf[3] = .{ .x = end_stub.x, .y = corridor_y };
            buf[4] = end_stub;
            buf[5] = end;
            considerRoute(choice, buf[0..6], obstacles, from_ref, to_ref);
        }
    }
}

fn considerVerticalRoutes(
    choice: *RouteChoice,
    start: scene.Point,
    end: scene.Point,
    start_stub: scene.Point,
    end_stub: scene.Point,
    obstacles: []const RouteObstacle,
    from_ref: EndpointRef,
    to_ref: EndpointRef,
) void {
    var buf: [6]scene.Point = undefined;
    if (@abs(start.x - end.x) < 0.01) {
        buf[0] = start;
        buf[1] = end;
        considerRoute(choice, buf[0..2], obstacles, from_ref, to_ref);
    }
    const mid_y = (start.y + end.y) / 2;
    buf[0] = start;
    buf[1] = .{ .x = start.x, .y = mid_y };
    buf[2] = .{ .x = end.x, .y = mid_y };
    buf[3] = end;
    considerRoute(choice, buf[0..4], obstacles, from_ref, to_ref);
    for (obstacles) |obstacle| {
        const rect = obstacle.rect;
        const corridors = [_]f32{
            rect.x - route_clearance,
            rect.x + rect.w + route_clearance,
        };
        for (corridors) |corridor_x| {
            buf[0] = start;
            buf[1] = start_stub;
            buf[2] = .{ .x = corridor_x, .y = start_stub.y };
            buf[3] = .{ .x = corridor_x, .y = end_stub.y };
            buf[4] = end_stub;
            buf[5] = end;
            considerRoute(choice, buf[0..6], obstacles, from_ref, to_ref);
        }
    }
}

fn considerRoute(
    choice: *RouteChoice,
    raw: []scene.Point,
    obstacles: []const RouteObstacle,
    from_ref: EndpointRef,
    to_ref: EndpointRef,
) void {
    const points = compactPoints(raw);
    if (points.len < 2) return;
    if (!routeClear(points, obstacles, from_ref, to_ref)) return;
    const length = polylineLength(points);
    if (length >= choice.distance) return;
    choice.len = points.len;
    choice.distance = length;
    for (points, 0..) |point, i| choice.points[i] = point;
}

fn compactPoints(points: []scene.Point) []scene.Point {
    if (points.len == 0) return points;
    var count: usize = 1;
    for (points[1..]) |point| {
        const last = points[count - 1];
        if (@abs(point.x - last.x) < 0.001 and @abs(point.y - last.y) < 0.001) continue;
        points[count] = point;
        count += 1;
    }
    return points[0..count];
}

fn polylineLength(points: []const scene.Point) f32 {
    var total: f32 = 0;
    for (points[1..], 0..) |point, i| total += distance(points[i], point);
    return total;
}

fn routeClear(
    points: []const scene.Point,
    obstacles: []const RouteObstacle,
    from_ref: EndpointRef,
    to_ref: EndpointRef,
) bool {
    for (points[1..], 0..) |b, i| {
        if (!segmentClear(points[i], b, obstacles, from_ref, to_ref)) return false;
    }
    return true;
}

fn segmentClear(
    a: scene.Point,
    b: scene.Point,
    obstacles: []const RouteObstacle,
    from_ref: EndpointRef,
    to_ref: EndpointRef,
) bool {
    for (obstacles) |obstacle| {
        if (obstacleIsEndpoint(obstacle, from_ref) or obstacleIsEndpoint(obstacle, to_ref)) {
            continue;
        }
        const r = obstacle.rect;
        const x0 = r.x - route_clearance;
        const y0 = r.y - route_clearance;
        const x1 = r.x + r.w + route_clearance;
        const y1 = r.y + r.h + route_clearance;
        if (@abs(a.x - b.x) < 0.001) {
            const y_min = @min(a.y, b.y);
            const y_max = @max(a.y, b.y);
            if (a.x > x0 and a.x < x1 and y_min < y1 and y_max > y0) return false;
        } else {
            const x_min = @min(a.x, b.x);
            const x_max = @max(a.x, b.x);
            if (a.y > y0 and a.y < y1 and x_min < x1 and x_max > x0) return false;
        }
    }
    return true;
}

fn obstacleIsEndpoint(obstacle: RouteObstacle, ref: EndpointRef) bool {
    const shape_index = obstacle.shape_index orelse return false;
    return ref.kind == .shape and shape_index == @as(usize, ref.index);
}

fn sameRectCenter(a: scene.Rect, b: scene.Rect) bool {
    const ac = a.center();
    const bc = b.center();
    return @abs(ac.x - bc.x) < 0.001 and @abs(ac.y - bc.y) < 0.001;
}

fn overlaps(a: scene.Rect, b: scene.Rect) bool {
    if (a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h) {
        return true;
    }
    return containsRect(a, b) or containsRect(b, a);
}

fn containsRect(outer: scene.Rect, inner: scene.Rect) bool {
    return inner.x >= outer.x and inner.y >= outer.y and
        inner.x + inner.w <= outer.x + outer.w and inner.y + inner.h <= outer.y + outer.h;
}

fn clippedStraightRoute(arena: Allocator, from: scene.Rect, to: scene.Rect) ![]const scene.Point {
    const fc = from.center();
    const tc = to.center();
    var start = clipRectToward(from, fc, tc);
    var end = clipRectToward(to, tc, fc);
    if (@abs(start.x - end.x) < 0.01 and @abs(start.y - end.y) < 0.01) {
        start = .{ .x = fc.x + from.w / 2, .y = fc.y };
        end = .{ .x = tc.x - to.w / 2, .y = tc.y };
        if (@abs(start.x - end.x) < 0.01) {
            start = .{ .x = fc.x, .y = fc.y - from.h / 2 };
            end = .{ .x = tc.x, .y = tc.y + to.h / 2 };
        }
    }
    const points = try arena.alloc(scene.Point, 2);
    points[0] = start;
    points[1] = end;
    return points;
}

fn clipRectToward(rect: scene.Rect, center: scene.Point, target: scene.Point) scene.Point {
    const dx = target.x - center.x;
    const dy = target.y - center.y;
    if (dx == 0 and dy == 0) return center;
    const half_w = rect.w / 2;
    const half_h = rect.h / 2;
    var t: f32 = math.inf(f32);
    if (dx != 0) t = @min(t, half_w / @abs(dx));
    if (dy != 0) t = @min(t, half_h / @abs(dy));
    return .{ .x = center.x + dx * t, .y = center.y + dy * t };
}

fn horizontalRoute(
    arena: Allocator,
    from: scene.Rect,
    to: scene.Rect,
    rightward: bool,
) ![]const scene.Point {
    const fc = from.center();
    const tc = to.center();
    const start: scene.Point = if (rightward)
        .{ .x = from.x + from.w, .y = fc.y }
    else
        .{ .x = from.x, .y = fc.y };
    const end: scene.Point = if (rightward)
        .{ .x = to.x, .y = tc.y }
    else
        .{ .x = to.x + to.w, .y = tc.y };
    const forward = if (rightward) start.x <= end.x else start.x >= end.x;
    if (!forward) {
        const result = try clippedStraightRoute(arena, from, to);
        return result;
    }
    if (@abs(start.y - end.y) < 0.01) {
        const points = try arena.alloc(scene.Point, 2);
        points[0] = start;
        points[1] = end;
        return points;
    }
    const mid_x = (start.x + end.x) / 2;
    const points = try arena.alloc(scene.Point, 4);
    points[0] = start;
    points[1] = .{ .x = mid_x, .y = start.y };
    points[2] = .{ .x = mid_x, .y = end.y };
    points[3] = end;
    return points;
}

fn verticalRoute(
    arena: Allocator,
    from: scene.Rect,
    to: scene.Rect,
    downward: bool,
) ![]const scene.Point {
    const fc = from.center();
    const tc = to.center();
    const start: scene.Point = if (downward)
        .{ .x = fc.x, .y = from.y + from.h }
    else
        .{ .x = fc.x, .y = from.y };
    const end: scene.Point = if (downward)
        .{ .x = tc.x, .y = to.y }
    else
        .{ .x = tc.x, .y = to.y + to.h };
    const forward = if (downward) start.y <= end.y else start.y >= end.y;
    if (!forward) {
        const result = try clippedStraightRoute(arena, from, to);
        return result;
    }
    if (@abs(start.x - end.x) < 0.01) {
        const points = try arena.alloc(scene.Point, 2);
        points[0] = start;
        points[1] = end;
        return points;
    }
    const mid_y = (start.y + end.y) / 2;
    const points = try arena.alloc(scene.Point, 4);
    points[0] = start;
    points[1] = .{ .x = start.x, .y = mid_y };
    points[2] = .{ .x = end.x, .y = mid_y };
    points[3] = end;
    return points;
}

fn measureRelLabel(
    l: *Layouter,
    rel: Rel,
    points: []const scene.Point,
    prior: []const RelLabel,
) !RelLabel {
    const th = l.th;
    var result: RelLabel = .{ .label = .{}, .techn = .{} };
    const label = try measureBlock(
        l.arena,
        l.opts.measurer,
        rel.label,
        th.font_size - 4,
        .{},
        rel_label_wrap,
        .normal,
    );
    const techn_raw = if (rel.techn.len > 0)
        try l.arena.print("[{s}]", .{rel.techn})
    else
        "";
    const techn = try measureBlock(
        l.arena,
        l.opts.measurer,
        techn_raw,
        th.font_size - 5,
        .{},
        rel_label_wrap,
        .normal,
    );
    if (label.empty() and techn.empty()) return result;
    result.label = label;
    result.techn = techn;
    const width = @max(label.width, techn.width) + 2 * rel_label_pad_x;
    const height = label.height + techn.height + 2 * rel_label_pad_y;
    const offset_x: f32 = @floatFromInt(rel.offset_x);
    const offset_y: f32 = @floatFromInt(rel.offset_y);
    const mid = polylineAt(points, 0.5);
    var rect = labelRectAt(mid, width, height, offset_x, offset_y, false);
    const care = l.m.rels.len * (l.m.shapes.len + l.m.boundaries.len + l.m.rels.len) <=
        label_search_budget;
    if (care and !labelRectClear(l, rect, prior)) {
        if (findClearLabelRect(l, points, width, height, prior)) |clear| rect = clear;
    }
    result.rect = rect;
    return result;
}

fn findClearLabelRect(
    l: *const Layouter,
    points: []const scene.Point,
    width: f32,
    height: f32,
    prior: []const RelLabel,
) ?scene.Rect {
    for (rel_label_slides) |fraction| {
        const mid = polylineAt(points, fraction);
        for ([_]bool{ false, true }) |flipped| {
            const rect = labelRectAt(mid, width, height, 0, 0, flipped);
            if (labelRectClear(l, rect, prior)) return rect;
        }
    }
    return null;
}

fn labelRectAt(
    mid: Midpoint,
    width: f32,
    height: f32,
    offset_x: f32,
    offset_y: f32,
    flipped: bool,
) scene.Rect {
    const horizontal = @abs(mid.end.x - mid.start.x) >= @abs(mid.end.y - mid.start.y);
    if (horizontal) {
        const y = if (flipped)
            mid.point.y + offset_y + rel_label_side_y
        else
            mid.point.y + offset_y - height - rel_label_side_y;
        return .{
            .x = mid.point.x + offset_x - width / 2,
            .y = y,
            .w = width,
            .h = height,
        };
    }
    const x = if (flipped)
        mid.point.x + offset_x - width - rel_label_side_x
    else
        mid.point.x + offset_x + rel_label_side_x;
    return .{
        .x = x,
        .y = mid.point.y + offset_y - height / 2,
        .w = width,
        .h = height,
    };
}

fn labelRectClear(l: *const Layouter, rect: scene.Rect, prior: []const RelLabel) bool {
    for (0..l.m.shapes.len) |index| {
        const shape = expandRect(shapeRect(l, index), rel_label_border_margin);
        if (rectsOverlap(rect, shape)) return false;
    }
    for (0..l.m.boundaries.len) |index| {
        if (rectCrossesBorder(rect, boundaryRect(l, index))) return false;
        if (rectsOverlap(rect, boundaryHeaderRect(l, index))) return false;
    }
    for (prior) |other| {
        if (other.empty()) continue;
        if (labelRectsClash(rect, other.rect)) return false;
    }
    return true;
}

fn boundaryHeaderRect(l: *const Layouter, index: usize) scene.Rect {
    const rect = boundaryRect(l, index);
    const text = l.boundary_text[index];
    return .{
        .x = rect.x + boundary_pad_x,
        .y = rect.y + boundary_header_top,
        .w = text.width,
        .h = text.height,
    };
}

fn expandRect(rect: scene.Rect, amount: f32) scene.Rect {
    return .{
        .x = rect.x - amount,
        .y = rect.y - amount,
        .w = rect.w + 2 * amount,
        .h = rect.h + 2 * amount,
    };
}

fn rectCrossesBorder(inner: scene.Rect, outer: scene.Rect) bool {
    if (!rectsOverlap(inner, outer)) return false;
    const margin = rel_label_border_margin;
    const inside = inner.x >= outer.x + margin and
        inner.y >= outer.y + margin and
        inner.x + inner.w <= outer.x + outer.w - margin and
        inner.y + inner.h <= outer.y + outer.h - margin;
    return !inside;
}

fn rectsOverlap(a: scene.Rect, b: scene.Rect) bool {
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h;
}

const Midpoint = struct { point: scene.Point, start: scene.Point, end: scene.Point };

fn polylineAt(points: []const scene.Point, fraction: f32) Midpoint {
    if (points.len == 0) {
        const zero: scene.Point = .{ .x = 0, .y = 0 };
        return .{ .point = zero, .start = zero, .end = zero };
    }
    if (points.len == 1) {
        return .{ .point = points[0], .start = points[0], .end = points[0] };
    }
    var total: f32 = 0;
    for (points[1..], 0..) |point, i| total += distance(points[i], point);
    if (total <= 0) {
        return .{ .point = points[0], .start = points[0], .end = points[points.len - 1] };
    }
    var remaining = total * @min(@max(fraction, 0), 1);
    for (points[1..], 0..) |point, i| {
        const a = points[i];
        const b = point;
        const seg = distance(a, b);
        if (remaining <= seg or i + 2 == points.len) {
            const t = if (seg > 0) @min(remaining / seg, 1.0) else 0;
            return .{
                .point = .{ .x = a.x + (b.x - a.x) * t, .y = a.y + (b.y - a.y) * t },
                .start = a,
                .end = b,
            };
        }
        remaining -= seg;
    }
    return .{ .point = points[0], .start = points[0], .end = points[points.len - 1] };
}

fn distance(a: scene.Point, b: scene.Point) f32 {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    return @sqrt(dx * dx + dy * dy);
}

fn resolveRelLabelOverlaps(l: *Layouter) void {
    for (l.rel_labels, 0..) |*label, index| {
        if (label.empty()) continue;
        const prior = l.rel_labels[0..index];
        var moves: usize = 0;
        while (firstLabelClash(label.rect, prior)) |other| {
            if (moves >= 8) {
                stackLabelBelowPrior(label, prior);
                break;
            }
            nudgeLabelClear(label, other);
            moves += 1;
        }
    }
}

fn firstLabelClash(rect: scene.Rect, prior: []const RelLabel) ?scene.Rect {
    for (prior) |other| {
        if (other.empty()) continue;
        if (labelRectsClash(rect, other.rect)) return other.rect;
    }
    return null;
}

fn labelRectsClash(a: scene.Rect, b: scene.Rect) bool {
    return a.x < b.x + b.w + rel_label_gap and
        b.x < a.x + a.w + rel_label_gap and
        a.y < b.y + b.h + rel_label_gap and
        b.y < a.y + a.h + rel_label_gap;
}

fn nudgeLabelClear(label: *RelLabel, other: scene.Rect) void {
    const rect = label.rect;
    const candidates = [_]struct { x_axis: bool, delta: f32 }{
        .{ .x_axis = true, .delta = other.x + other.w + rel_label_gap - rect.x },
        .{ .x_axis = true, .delta = other.x - rel_label_gap - rect.x - rect.w },
        .{ .x_axis = false, .delta = other.y + other.h + rel_label_gap - rect.y },
        .{ .x_axis = false, .delta = other.y - rel_label_gap - rect.y - rect.h },
    };
    var best = candidates[0];
    for (candidates[1..]) |candidate| {
        if (@abs(candidate.delta) < @abs(best.delta)) best = candidate;
    }
    if (best.x_axis) {
        label.rect.x += best.delta;
    } else {
        label.rect.y += best.delta;
    }
}

fn stackLabelBelowPrior(label: *RelLabel, prior: []const RelLabel) void {
    var bottom: ?f32 = null;
    for (prior) |other| {
        if (other.empty()) continue;
        const edge = other.rect.y + other.rect.h;
        bottom = if (bottom) |b| @max(b, edge) else edge;
    }
    if (bottom) |b| label.rect.y = b + rel_label_gap;
}

// ---------------------------------------------------------------------------
// Scene emission
// ---------------------------------------------------------------------------

fn emit(l: *Layouter) !scene.Scene {
    const th = l.th;
    var bounds: Bounds = .{};
    for (0..l.m.shapes.len) |index| bounds.includeRect(shapeRect(l, index));
    for (0..l.m.boundaries.len) |index| bounds.includeRect(boundaryRect(l, index));
    for (l.rel_points) |points| {
        for (points) |point| bounds.includePoint(point);
    }
    for (l.rel_labels) |label| {
        if (!label.empty()) bounds.includeRect(label.rect);
    }

    const margin = @max(th.diagram_padding, margin_min);
    const title_size = th.font_size + title_size_delta;
    const title_h: f32 = if (l.m.title != null) title_size * line_height_factor else 0;
    const title_w: f32 = if (l.m.title) |title|
        layoutTextWidth(l.opts.measurer, title, title_size, .{ .bold = true })
    else
        0;
    const has_content = !bounds.empty();
    const content_w = if (has_content) bounds.max_x - bounds.min_x else 0;
    const content_h = if (has_content) bounds.max_y - bounds.min_y else 0;
    const total_w = @max(content_w, title_w);
    const width = @max(total_w + 2 * margin, 120);
    const height = @max(title_h + content_h + 2 * margin, 60);
    const shift_x = if (has_content)
        margin + (total_w - content_w) / 2 - bounds.min_x
    else
        margin;
    const shift_y = margin + title_h - (if (has_content) bounds.min_y else 0);

    var items: std.ArrayList(scene.Item) = .empty;
    try emitBoundaries(l, &items, shift_x, shift_y);
    try emitShapes(l, &items, shift_x, shift_y);
    try emitRelationEdges(l, &items, shift_x, shift_y);
    try emitRelationLabels(l, &items, shift_x, shift_y);
    if (l.m.title) |title| {
        try items.append(l.arena, .{ .text = .{
            .pos = .{ .x = width / 2, .y = margin + title_h / 2 },
            .text = title,
            .size = title_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } });
    }
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = width, .h = height },
        .items = try items.toOwnedSlice(l.arena),
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = l.m.acc_title orelse l.m.title,
        .desc = l.m.acc_descr,
    };
}

fn shiftRect(rect: scene.Rect, dx: f32, dy: f32) scene.Rect {
    return .{ .x = rect.x + dx, .y = rect.y + dy, .w = rect.w, .h = rect.h };
}

fn shiftPoint(point: scene.Point, dx: f32, dy: f32) scene.Point {
    return .{ .x = point.x + dx, .y = point.y + dy };
}

fn emitBoundaries(l: *Layouter, items: *std.ArrayList(scene.Item), dx: f32, dy: f32) !void {
    const th = l.th;
    for (l.m.boundaries, 0..) |boundary, index| {
        const rect = shiftRect(boundaryRect(l, index), dx, dy);
        const fill = boundary.fill_color orelse th.tertiary;
        const stroke = boundary.stroke_color orelse th.primary_border;
        const dash: []const f32 = if (boundary.deployment) &.{} else &.{ 6, 4 };
        try items.append(l.arena, .{ .rect = .{
            .rect = rect,
            .radius = th.radius,
            .paint = .{
                .fill = fill,
                .stroke = stroke,
                .stroke_width = th.stroke_width,
                .dash = dash,
            },
        } });
        const text = &l.boundary_text[index];
        var cursor_y = rect.y + boundary_header_top;
        const text_x = rect.x + boundary_pad_x;
        const color = boundary.text_color orelse th.text_color;
        cursor_y = try emitTextBlock(l.arena, items, text.label, text_x, cursor_y, color);
        cursor_y = try emitTextBlock(l.arena, items, text.kind, text_x, cursor_y, color);
        _ = try emitTextBlock(l.arena, items, text.descr, text_x, cursor_y, color);
    }
}

fn emitTextBlock(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    block: MeasuredLines,
    x: f32,
    top: f32,
    color: scene.Color,
) !f32 {
    var y = top;
    for (block.lines) |line| {
        try items.append(arena, .{ .text = .{
            .pos = .{ .x = x, .y = y + block.line_h / 2 },
            .text = line,
            .size = block.size,
            .anchor = .start,
            .baseline = .middle,
            .weight = block.weight,
            .color = color,
        } });
        y += block.line_h;
    }
    return y;
}

fn emitShapes(l: *Layouter, items: *std.ArrayList(scene.Item), dx: f32, dy: f32) !void {
    const th = l.th;
    for (l.m.shapes, 0..) |el, index| {
        const rect = shiftRect(shapeRect(l, index), dx, dy);
        const external = isExternalKind(el.kind);
        const fill = el.fill_color orelse if (external)
            th.secondary_color
        else
            th.primary_color;
        const stroke = el.stroke_color orelse if (external)
            th.secondary_border
        else
            th.primary_border;
        const dash: []const f32 = if (external) &.{ 4, 3 } else &.{};
        try items.append(l.arena, .{ .rect = .{
            .rect = rect,
            .radius = th.radius,
            .paint = .{
                .fill = fill,
                .stroke = stroke,
                .stroke_width = th.stroke_width,
                .dash = dash,
            },
        } });
        const text = &l.shape_text[index];
        const color = el.text_color orelse th.text_color;
        const center_x = rect.x + rect.w / 2;
        var cursor_y = rect.y + shape_pad_y;
        cursor_y = try emitCenteredBlock(l.arena, items, text.badge, center_x, cursor_y, color);
        cursor_y = try emitCenteredBlock(l.arena, items, text.label, center_x, cursor_y, color);
        cursor_y = try emitCenteredBlock(l.arena, items, text.tech, center_x, cursor_y, color);
        _ = try emitCenteredBlock(l.arena, items, text.descr, center_x, cursor_y, color);
    }
}

fn emitCenteredBlock(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    block: MeasuredLines,
    center_x: f32,
    top: f32,
    color: scene.Color,
) !f32 {
    if (block.empty()) return top;
    var y = top;
    for (block.lines) |line| {
        try items.append(arena, .{ .text = .{
            .pos = .{ .x = center_x, .y = y + block.line_h / 2 },
            .text = line,
            .size = block.size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = block.weight,
            .color = color,
        } });
        y += block.line_h;
    }
    return y + section_gap;
}

fn emitRelationEdges(l: *Layouter, items: *std.ArrayList(scene.Item), dx: f32, dy: f32) !void {
    const th = l.th;
    for (l.m.rels, 0..) |rel, index| {
        const points = l.rel_points[index];
        if (points.len == 0) continue;
        const line_color = rel.line_color orelse th.line_color;
        const ops = try l.arena.alloc(scene.PathOp, points.len);
        for (points, 0..) |point, i| {
            const shifted = shiftPoint(point, dx, dy);
            ops[i] = if (i == 0) .{ .move_to = shifted } else .{ .line_to = shifted };
        }
        try items.append(l.arena, .{ .path = .{
            .ops = ops,
            .paint = .{
                .stroke = line_color,
                .stroke_width = relation_stroke,
                .line_join = .round,
                .line_cap = .round,
            },
        } });
        const start_arrow = rel.kind == .birel or rel.kind == .rel_b;
        const end_arrow = rel.kind != .rel_b;
        if (start_arrow and points.len >= 2) {
            const tip = shiftPoint(points[0], dx, dy);
            const from = shiftPoint(points[1], dx, dy);
            try appendArrowHead(l.arena, items, tip, from, line_color);
        }
        if (end_arrow and points.len >= 2) {
            const tip = shiftPoint(points[points.len - 1], dx, dy);
            const from = shiftPoint(points[points.len - 2], dx, dy);
            try appendArrowHead(l.arena, items, tip, from, line_color);
        }
    }
}

fn emitRelationLabels(l: *Layouter, items: *std.ArrayList(scene.Item), dx: f32, dy: f32) !void {
    for (l.m.rels, 0..) |rel, index| {
        try emitRelLabel(l, &l.rel_labels[index], rel, items, dx, dy);
    }
}

fn appendArrowHead(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    tip: scene.Point,
    from: scene.Point,
    color: scene.Color,
) !void {
    const length = distance(tip, from);
    if (length < 0.01) return;
    const ux = (tip.x - from.x) / length;
    const uy = (tip.y - from.y) / length;
    const base: scene.Point = .{
        .x = tip.x - ux * arrow_head_len,
        .y = tip.y - uy * arrow_head_len,
    };
    const perp: scene.Point = .{
        .x = -uy * arrow_head_half,
        .y = ux * arrow_head_half,
    };
    const ops = try arena.alloc(scene.PathOp, 4);
    ops[0] = .{ .move_to = tip };
    ops[1] = .{ .line_to = .{ .x = base.x + perp.x, .y = base.y + perp.y } };
    ops[2] = .{ .line_to = .{ .x = base.x - perp.x, .y = base.y - perp.y } };
    ops[3] = .close;
    try items.append(arena, .{ .path = .{
        .ops = ops,
        .paint = .{ .fill = color, .stroke = null },
    } });
}

fn emitRelLabel(
    l: *Layouter,
    label: *const RelLabel,
    rel: Rel,
    items: *std.ArrayList(scene.Item),
    dx: f32,
    dy: f32,
) !void {
    if (label.empty()) return;
    const th = l.th;
    const rect = shiftRect(label.rect, dx, dy);
    try items.append(l.arena, .{ .rect = .{
        .rect = rect,
        .radius = 3,
        .paint = .{ .fill = th.background, .stroke = null },
    } });
    const color = rel.text_color orelse th.text_color;
    const center_x = rect.x + rect.w / 2;
    var cursor_y = rect.y + rel_label_pad_y;
    cursor_y = try emitRelBlock(l.arena, items, label.label, center_x, cursor_y, color);
    _ = try emitRelBlock(l.arena, items, label.techn, center_x, cursor_y, color);
}

fn emitRelBlock(
    arena: Allocator,
    items: *std.ArrayList(scene.Item),
    block: MeasuredLines,
    center_x: f32,
    top: f32,
    color: scene.Color,
) !f32 {
    var y = top;
    for (block.lines) |line| {
        try items.append(arena, .{ .text = .{
            .pos = .{ .x = center_x, .y = y + block.line_h / 2 },
            .text = line,
            .size = block.size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = block.weight,
            .color = color,
        } });
        y += block.line_h;
    }
    return y;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testArena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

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

fn stripCommentLines(arena: Allocator, source: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = source;
    while (rest.len > 0) {
        const end = mem.findScalar(u8, rest, '\n') orelse rest.len;
        const line = rest[0..end];
        const trimmed = mem.trim(u8, line, " \t\r");
        if (!mem.startsWith(u8, trimmed, "%%")) {
            try out.appendSlice(arena, line);
            if (end < rest.len) try out.append(arena, '\n');
        }
        rest = if (end >= rest.len) "" else rest[end + 1 ..];
    }
    const result = try out.toOwnedSlice(arena);
    return result;
}

fn renderSvg(arena: Allocator, source: []const u8) ![]const u8 {
    const sc = try renderScene(arena, source, .{});
    var out: Io.Writer.Allocating = .init(arena);
    try svg.write(&sc, &out.writer);
    return out.written();
}

fn expectPointInside(vb: scene.Rect, p: scene.Point) !void {
    try testing.expect(p.isFinite());
    try testing.expect(p.x >= vb.x - 0.05);
    try testing.expect(p.x <= vb.x + vb.w + 0.05);
    try testing.expect(p.y >= vb.y - 0.05);
    try testing.expect(p.y <= vb.y + vb.h + 0.05);
}

fn expectRectInside(vb: scene.Rect, r: scene.Rect) !void {
    try testing.expect(r.isFinite());
    try testing.expect(r.x >= vb.x - 0.05);
    try testing.expect(r.y >= vb.y - 0.05);
    try testing.expect(r.x + r.w <= vb.x + vb.w + 0.05);
    try testing.expect(r.y + r.h <= vb.y + vb.h + 0.05);
}

fn expectFiniteScene(sc: *const scene.Scene) !void {
    try testing.expect(sc.view_box.isFinite());
    try testing.expect(sc.view_box.w > 0);
    try testing.expect(sc.view_box.h > 0);
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| try expectRectInside(sc.view_box, r.rect),
            .ellipse => |e| try expectRectInside(sc.view_box, e.rect),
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
    try testing.expect(mem.find(u8, bytes, "\"inf\"") == null);
    try testing.expect(mem.find(u8, bytes, "Infinity") == null);
}

fn textHaystack(arena: Allocator, sc: *const scene.Scene) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (sc.items) |item| switch (item) {
        .text => |t| {
            try out.appendSlice(arena, t.text);
            try out.append(arena, '\n');
        },
        else => {},
    };
    const result = try out.toOwnedSlice(arena);
    return result;
}

fn loadDocs(arena: Allocator, path: []const u8) ![]const []const u8 {
    const docs_json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        path,
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const items = parsed.array.items;
    const sources = try arena.alloc([]const u8, items.len);
    for (items, 0..) |item, index| sources[index] = item.string;
    return sources;
}

fn isNodeRect(item: scene.Item) bool {
    return switch (item) {
        .rect => |r| r.paint.fill != null and r.paint.stroke != null,
        else => false,
    };
}

fn isLabelPill(item: scene.Item) bool {
    return switch (item) {
        .rect => |r| r.paint.stroke == null and r.radius == 3,
        else => false,
    };
}

fn normalizeSpaces(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending_space = false;
    for (text) |byte| {
        const is_space = byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
        if (is_space) {
            pending_space = out.items.len > 0;
            continue;
        }
        if (pending_space) {
            try out.append(arena, ' ');
            pending_space = false;
        }
        try out.append(arena, byte);
    }
    const result = try out.toOwnedSlice(arena);
    return result;
}

test "c4 docs examples parse and render deterministically" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const docs = try loadDocs(arena, "corpus/mermaid-12.1.0/docs/c4-docs.json");
    try testing.expectEqual(@as(usize, 6), docs.len);

    const expected_shapes = [_]usize{ 12, 12, 8, 8, 4, 6 };
    const expected_boundaries = [_]usize{ 4, 4, 1, 1, 1, 12 };
    const expected_rels = [_]usize{ 4, 4, 10, 8, 3, 6 };
    const needles = [_][]const []const u8{
        &.{
            "Banking Customer A", "Internet Banking System", "Mainframe Banking System",
            "Uses",               "SMTP",                    "BankBoundary0",
            "ENTERPRISE",
        },
        &.{ "Banking Customer A", "Internet Banking System", "BankBoundary3", "boundary" },
        &.{
            "E-Mail System", "Internet Banking", "Single-Page App", "Mobile App",
            "Database",      "API Application",  "HTTPS",           "JDBC",
        },
        &.{
            "API Application", "Sign In Controller", "Mainframe Banking System Facade",
            "JSON/HTTPS",      "Read & write to",
        },
        &.{
            "Security Component", "Sign In Controller",  "Submits credentials to",
            "JDBC",               "select * from users",
        },
        &.{
            "Customer's mobile device", "Web Browser",        "Big Bank plc",       "Apache Tomcat",
            "Oracle - Primary",         "Makes API calls to", "Replicates data to",
        },
    };

    for (docs, 0..) |raw_source, index| {
        const source = try stripCommentLines(arena, stripFrontmatter(raw_source));
        const model = try parse(arena, source);
        try testing.expectEqual(expected_shapes[index], model.shapes.len);
        try testing.expectEqual(expected_boundaries[index], model.boundaries.len);
        try testing.expectEqual(expected_rels[index], model.rels.len);

        const bytes_one = try renderSvg(arena, source);
        const bytes_two = try renderSvg(arena, source);
        try testing.expectEqualStrings(bytes_one, bytes_two);
        try expectSvgValid(bytes_one);

        const sc = try renderScene(arena, source, .{});
        try expectFiniteScene(&sc);
        const hay = try textHaystack(arena, &sc);
        for (model.shapes) |el| {
            try testing.expect(mem.find(u8, hay, el.label) != null);
        }
        for (model.boundaries) |boundary| {
            try testing.expect(mem.find(u8, hay, boundary.label) != null);
        }
        for (needles[index]) |needle| {
            try testing.expect(mem.find(u8, hay, needle) != null);
        }
    }
}

fn pointNearRect(rect: scene.Rect, point: scene.Point) bool {
    return point.x >= rect.x - 1 and point.x <= rect.x + rect.w + 1 and
        point.y >= rect.y - 1 and point.y <= rect.y + rect.h + 1;
}

fn segmentHitsRect(a: scene.Point, b: scene.Point, rect: scene.Rect) bool {
    if (@abs(a.x - b.x) < 0.01) {
        const y_min = @min(a.y, b.y);
        const y_max = @max(a.y, b.y);
        return a.x > rect.x and a.x < rect.x + rect.w and
            y_min < rect.y + rect.h and y_max > rect.y;
    }
    if (@abs(a.y - b.y) < 0.01) {
        const x_min = @min(a.x, b.x);
        const x_max = @max(a.x, b.x);
        return a.y > rect.y and a.y < rect.y + rect.h and
            x_min < rect.x + rect.w and x_max > rect.x;
    }
    return false;
}

fn expectPillsAndEdgesClear(
    arena: Allocator,
    sc: *const scene.Scene,
    pills: []const scene.Rect,
) !void {
    var shapes: std.ArrayList(scene.Rect) = .empty;
    var boundaries: std.ArrayList(scene.Rect) = .empty;
    var edges: std.ArrayList([]const scene.PathOp) = .empty;
    for (sc.items) |item| switch (item) {
        .rect => |r| {
            if (!isNodeRect(item)) continue;
            const fill = r.paint.fill orelse continue;
            if (sameColor(fill, theme.default.tertiary)) {
                try boundaries.append(arena, r.rect);
            } else {
                try shapes.append(arena, r.rect);
            }
        },
        .path => |p| if (p.paint.stroke != null and p.paint.fill == null) {
            try edges.append(arena, p.ops);
        },
        else => {},
    };
    const margin = rel_label_border_margin;
    for (pills) |pill| {
        for (shapes.items) |shape| {
            try testing.expect(!rectsOverlap(pill, expandRect(shape, margin)));
        }
        for (boundaries.items) |boundary| {
            if (!rectsOverlap(pill, boundary)) continue;
            const inside = pill.x >= boundary.x + margin and
                pill.y >= boundary.y + margin and
                pill.x + pill.w <= boundary.x + boundary.w - margin and
                pill.y + pill.h <= boundary.y + boundary.h - margin;
            try testing.expect(inside);
        }
    }
    for (edges.items) |ops| {
        if (ops.len == 0) continue;
        const start = switch (ops[0]) {
            .move_to => |point| point,
            else => continue,
        };
        var end = start;
        for (ops) |op| switch (op) {
            .move_to => |point| end = point,
            .line_to => |point| end = point,
            else => {},
        };
        var current = start;
        for (ops) |op| switch (op) {
            .move_to => |point| current = point,
            .line_to => |point| {
                for (shapes.items) |shape| {
                    if (pointNearRect(shape, start) or pointNearRect(shape, end)) continue;
                    try testing.expect(!segmentHitsRect(current, point, shape));
                }
                current = point;
            },
            else => {},
        };
    }
}

test "c4 relation labels draw above nodes and clear of each other" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const docs = try loadDocs(arena, "corpus/mermaid-12.1.0/docs/c4-docs.json");

    for (docs) |raw_source| {
        const source = try stripCommentLines(arena, stripFrontmatter(raw_source));
        const model = try parse(arena, source);
        const sc = try renderScene(arena, source, .{});
        try expectFiniteScene(&sc);

        var last_node_rect: usize = 0;
        var has_node_rect = false;
        for (sc.items, 0..) |item, index| {
            if (isNodeRect(item)) {
                last_node_rect = index;
                has_node_rect = true;
            }
        }
        try testing.expect(has_node_rect);

        var expected_pills: usize = 0;
        for (model.rels) |rel| {
            if (rel.label.len > 0 or rel.techn.len > 0) expected_pills += 1;
        }

        var pills: std.ArrayList(scene.Rect) = .empty;
        var first_pill: ?usize = null;
        for (sc.items, 0..) |item, index| {
            if (!isLabelPill(item)) continue;
            try testing.expect(index > last_node_rect);
            if (first_pill == null) first_pill = index;
            try pills.append(arena, item.rect.rect);
        }
        try testing.expectEqual(expected_pills, pills.items.len);
        if (expected_pills == 0) continue;
        try expectPillsAndEdgesClear(arena, &sc, pills.items);

        const pill_start = first_pill.?;
        const title_index = if (model.title != null) sc.items.len - 1 else sc.items.len;
        var label_text: std.ArrayList(u8) = .empty;
        var current_pill: ?scene.Rect = null;
        for (sc.items[pill_start..title_index]) |item| switch (item) {
            .rect => |r| {
                try testing.expect(isLabelPill(item));
                current_pill = r.rect;
            },
            .text => |t| {
                try testing.expect(current_pill != null);
                const pill = current_pill.?;
                const style: text_mod.Style = .{ .bold = t.weight == .bold };
                const text_w = layoutTextWidth(
                    text_mod.TextMeasurer.default,
                    t.text,
                    t.size,
                    style,
                );
                try testing.expect(text_w <= pill.w - 2 * rel_label_pad_x + 0.05);
                try label_text.appendSlice(arena, t.text);
                try label_text.append(arena, ' ');
            },
            else => try testing.expect(false),
        };
        const hay = try normalizeSpaces(arena, label_text.items);
        for (model.rels) |rel| {
            if (rel.label.len > 0) {
                const decoded = try decodeMarkup(arena, rel.label);
                try testing.expect(mem.find(u8, hay, try normalizeSpaces(arena, decoded)) != null);
            }
            if (rel.techn.len > 0) {
                const techn = try arena.print("[{s}]", .{rel.techn});
                try testing.expect(mem.find(u8, hay, try normalizeSpaces(arena, techn)) != null);
            }
        }
        for (pills.items, 0..) |a, i| {
            for (pills.items[i + 1 ..]) |b| {
                const overlap = a.x < b.x + b.w - 0.01 and b.x < a.x + a.w - 0.01 and
                    a.y < b.y + b.h - 0.01 and b.y < a.y + a.h - 0.01;
                try testing.expect(!overlap);
            }
        }
    }
}

test "c4 parser handles kinds, boundaries, named attributes and updates" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\C4Context
        \\title Bank
        \\Person(p, "P", "Person desc")
        \\Person_Ext(pe, "PE")
        \\System(s, "S", $tags="cylinder")
        \\SystemDb_Ext(sd, "SD", "Store")
        \\Container_Ext(ce, "CE", "Go")
        \\ComponentQueue_Ext(cqe, "CQE", "Queue tech", "Queue desc")
        \\Container(c, "C", $descr="a description")
        \\Enterprise_Boundary(eb, "Enterprise") {
        \\  System_Boundary(sb, "System B") {
        \\    Boundary(b, "Plain", "company") {
        \\      System(inner, "Inner")
        \\    }
        \\  }
        \\}
        \\Rel(p, s, "uses", $techn="async")
        \\BiRel(s, sd, "syncs", "HTTPS")
        \\Rel_Back(sd, s, "reads")
        \\RelIndex(7, inner, b, "contains")
        \\UpdateElementStyle(p, $fontColor="red", $bgColor="grey", $borderColor="red")
        \\UpdateRelStyle(p, s, $textColor="blue", $lineColor="blue", $offsetX="5", $offsetY="-10")
        \\UpdateLayoutConfig($c4ShapeInRow="3", $c4BoundaryInRow="1")
    ;
    const model = try parse(arena, source);
    try testing.expectEqualStrings("C4Context", model.c4_type);
    try testing.expectEqualStrings("Bank", model.title.?);
    try testing.expectEqual(@as(usize, 8), model.shapes.len);
    try testing.expectEqual(Kind.person, model.shapes[0].kind);
    try testing.expectEqual(Kind.external_person, model.shapes[1].kind);
    try testing.expectEqualStrings("cylinder", model.shapes[2].tags.?);
    try testing.expectEqual(@as(?[]const u8, null), model.shapes[2].techn);
    try testing.expectEqualStrings("", model.shapes[2].descr);
    try testing.expectEqualStrings("Go", model.shapes[4].techn.?);
    try testing.expectEqualStrings("a description", model.shapes[6].descr);
    try testing.expectEqual(@as(?[]const u8, null), model.shapes[6].techn);
    try testing.expectEqual(@as(usize, 3), model.boundaries.len);
    try testing.expectEqualStrings("ENTERPRISE", model.boundaries[0].type_text);
    try testing.expectEqualStrings("SYSTEM", model.boundaries[1].type_text);
    try testing.expectEqualStrings("company", model.boundaries[2].type_text);
    try testing.expectEqual(@as(?u32, 1), model.boundaries[2].parent);
    try testing.expectEqual(@as(?u32, 2), model.shapes[7].parent);
    try testing.expectEqual(@as(usize, 4), model.rels.len);
    try testing.expectEqual(RelKind.birel, model.rels[1].kind);
    try testing.expectEqual(RelKind.rel_b, model.rels[2].kind);
    try testing.expectEqualStrings("async", model.rels[0].techn);
    try testing.expectEqualStrings("HTTPS", model.rels[1].techn);
    try testing.expectEqual(@as(i32, 5), model.rels[0].offset_x);
    try testing.expectEqual(@as(i32, -10), model.rels[0].offset_y);
    try testing.expectEqual(@as(u32, 3), model.shape_in_row);
    try testing.expectEqual(@as(u32, 1), model.boundary_in_row);
    try testing.expect(model.shapes[0].fill_color != null);
    try testing.expect(model.rels[0].line_color != null);
    try testing.expectEqualStrings("inner", model.rels[3].from);
    try testing.expectEqualStrings("b", model.rels[3].to);

    const keyword_params = try parse(
        arena,
        "C4Context\ntitle title\n" ++
            "Person(Person, \"Person\", \"Person\")\n" ++
            "Person(default, \"default\", \"default\")\n",
    );
    try testing.expectEqualStrings("title", keyword_params.title.?);
    try testing.expectEqualStrings("Person", keyword_params.shapes[0].alias);
    try testing.expectEqualStrings("Person", keyword_params.shapes[0].label);
    try testing.expectEqualStrings("Person", keyword_params.shapes[0].descr);
    try testing.expectEqualStrings("default", keyword_params.shapes[1].alias);
}

test "c4 render draws boundaries, badges, labels, and arrowheads" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const source =
        \\C4Context
        \\title System Context
        \\Person(user, "User", "Uses the bank")
        \\Enterprise_Boundary(bank, "Bank") {
        \\  System(app, "Banking", "Moves money")
        \\  SystemDb_Ext(ledger, "Ledger")
        \\  Deployment_Node(node, "Host", "Linux") {
        \\    Container(api, "API", "Node.js", "Serves requests")
        \\  }
        \\}
        \\Rel(user, app, "Uses", "HTTPS")
        \\BiRel(app, ledger, "Syncs")
        \\Rel_Back(ledger, app, "Reads")
        \\Rel_R(ledger, user, "Notifies")
    ;
    const sc = try renderScene(arena, source, .{});
    try expectFiniteScene(&sc);
    const hay = try textHaystack(arena, &sc);

    try testing.expect(mem.find(u8, hay, "User") != null);
    try testing.expect(mem.find(u8, hay, "Bank") != null);
    try testing.expect(mem.find(u8, hay, "<<person>>") != null);
    try testing.expect(mem.find(u8, hay, "<<system>>") != null);
    try testing.expect(mem.find(u8, hay, "<<external_system_db>>") != null);
    try testing.expect(mem.find(u8, hay, "<<container>>") != null);
    try testing.expect(mem.find(u8, hay, "[Node.js]") != null);
    try testing.expect(mem.find(u8, hay, "[Linux]") != null);
    try testing.expect(mem.find(u8, hay, "Uses") != null);
    try testing.expect(mem.find(u8, hay, "[HTTPS]") != null);
    try testing.expect(mem.find(u8, hay, "Syncs") != null);
    try testing.expect(mem.find(u8, hay, "Reads") != null);
    try testing.expect(mem.find(u8, hay, "Notifies") != null);

    var filled_arrows: usize = 0;
    var stroked_edges: usize = 0;
    var boundary_rect_count: usize = 0;
    for (sc.items) |item| switch (item) {
        .path => |p| {
            if (p.paint.fill != null and p.paint.stroke == null) filled_arrows += 1;
            if (p.paint.fill == null and p.paint.stroke != null) stroked_edges += 1;
        },
        .rect => |r| {
            if (r.paint.fill != null and r.paint.stroke != null and r.rect.w > 200) {
                boundary_rect_count += 1;
            }
        },
        else => {},
    };
    // Rel (1), BiRel (2), Rel_Back (1), Rel_R (1) = 5 arrowheads.
    try testing.expectEqual(@as(usize, 5), filled_arrows);
    try testing.expectEqual(@as(usize, 4), stroked_edges);
    try testing.expect(boundary_rect_count >= 2);

    // Boundary rectangles enclose their member shapes and nested boundaries.
    const th = theme.default;
    var boundary_rects: std.ArrayList(scene.Rect) = .empty;
    var shape_rects: std.ArrayList(scene.Rect) = .empty;
    for (sc.items) |item| switch (item) {
        .rect => |r| {
            const fill = r.paint.fill orelse continue;
            if (sameColor(fill, th.tertiary)) try boundary_rects.append(arena, r.rect);
            if (sameColor(fill, th.primary_color) or sameColor(fill, th.secondary_color)) {
                try shape_rects.append(arena, r.rect);
            }
        },
        else => {},
    };
    try testing.expect(boundary_rects.items.len >= 2);
    var contained_shapes: usize = 0;
    for (shape_rects.items) |shape| {
        for (boundary_rects.items) |outer| {
            if (rectContains(outer, shape)) {
                contained_shapes += 1;
                break;
            }
        }
    }
    try testing.expectEqual(@as(usize, 3), contained_shapes);
    var nested_boundaries: usize = 0;
    for (boundary_rects.items, 0..) |outer, i| {
        for (boundary_rects.items, 0..) |inner, j| {
            if (i != j and rectContains(outer, inner)) nested_boundaries += 1;
        }
    }
    try testing.expect(nested_boundaries >= 1);
}

fn sameColor(a: scene.Color, b: scene.Color) bool {
    return a.r == b.r and a.g == b.g and a.b == b.b and a.a == b.a;
}

fn rectContains(outer: scene.Rect, inner: scene.Rect) bool {
    return inner.x >= outer.x and inner.y >= outer.y and
        inner.x + inner.w <= outer.x + outer.w and inner.y + inner.h <= outer.y + outer.h;
}

test "c4 empty header and malformed inputs" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const sc = try renderScene(arena, "C4Context\n", .{});
    try expectFiniteScene(&sc);
    try testing.expectEqual(@as(usize, 0), sc.items.len);
    try testing.expectError(error.InvalidSyntax, renderScene(arena, "Person(a, \"A\")\n", .{}));
    try testing.expectError(
        error.InvalidSyntax,
        renderScene(arena, "C4Context\nBoundary(b, \"B\") {\nSystem(s, \"S\")\n", .{}),
    );
    try testing.expectError(
        error.InvalidSyntax,
        renderScene(arena, "C4Context\nSystem(s, \"S\"\n", .{}),
    );
    try testing.expectError(
        error.UnknownElement,
        renderScene(arena, "C4Context\nSystem(s, \"S\")\nRel(s, ghost, \"x\")\n", .{}),
    );
    const acc = try parse(arena, "C4Context\naccTitle: Accessible\naccDescr: Described\n");
    try testing.expectEqualStrings("Accessible", acc.title.?);
    try testing.expectEqualStrings("Described", acc.acc_descr.?);
    const block = try parse(arena, "C4Context\naccDescr {\n  First line\n  Second line\n}\n");
    try testing.expectEqualStrings("First line\nSecond line", block.acc_descr.?);
}

test "c4 generated 40 elements render deterministically" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena, "C4Context\ntitle Generated C4\n");
    for (0..8) |b| {
        try source.print(arena, "System_Boundary(b{d}, \"Boundary {d}\") {{\n", .{ b, b });
        for (0..5) |s| {
            const id = b * 5 + s;
            try source.print(
                arena,
                "  System(sys{d}, \"Service {d}\", " ++
                    "\"Handles requests for service {d} in boundary {d}.\")\n",
                .{ id, id, id, b },
            );
        }
        try source.appendSlice(arena, "}\n");
    }
    for (0..39) |i| {
        try source.print(
            arena,
            "Rel(sys{d}, sys{d}, \"Calls\", \"HTTPS\")\n",
            .{ i, i + 1 },
        );
    }
    const bytes_one = try renderSvg(arena, source.items);
    const bytes_two = try renderSvg(arena, source.items);
    try testing.expectEqualStrings(bytes_one, bytes_two);
    try expectSvgValid(bytes_one);
    const sc = try renderScene(arena, source.items, .{});
    try expectFiniteScene(&sc);
    const model = try parse(arena, source.items);
    try testing.expectEqual(@as(usize, 40), model.shapes.len);
    try testing.expectEqual(@as(usize, 8), model.boundaries.len);
    try testing.expectEqual(@as(usize, 39), model.rels.len);
    try testing.expect(sc.items.len > 100);
}
