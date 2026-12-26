//! Layered flowchart layout: projection, ranking, ordering, routing, scenes.
//!
//! The layout follows `docs/slop/design.md`: measure labels and shapes, break
//! cycles, assign ranks with longest paths, order ranks with barycenter sweeps,
//! assign coordinates, route edges, wrap clusters, and emit a `scene.Scene`.
//! All storage lives in the caller's arena; every slice in the returned scene
//! borrows that arena or the model's source text.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const options_mod = @import("../../options.zig");
const Options = options_mod.Options;
const scene = @import("../../scene.zig");
const Color = scene.Color;
const PathOp = scene.PathOp;
const Point = scene.Point;
const Rect = scene.Rect;
const theme_mod = @import("../../theme.zig");
const labels = @import("labels.zig");
const model = @import("model.zig");
const shapes = @import("shapes.zig");
const style = @import("style.zig");

const pad_x: f32 = 25.0;
const pad_top: f32 = 35.0;
const pad_bottom: f32 = 20.0;
const label_pad_x: f32 = 4.0;
const label_pad_y: f32 = 2.0;
const label_line_gap: f32 = 8.0;
const parallel_gap: f32 = 12.0;
const arrow_len: f32 = 10.0;
const arrow_half: f32 = 4.0;
const head_circle_r: f32 = 5.0;
const sweep_limit: u32 = 6;
const sweep_item_cap: u32 = 4000;

const dotted_dash = [_]f32{3};

const EntityKind = enum { node, proxy };

const Entity = struct {
    kind: EntityKind,
    drawn: bool,
    vertex_index: ?u32 = null,
    sg_index: ?u32 = null,
    container: ?u32 = null,
    shape: model.Shape = .rect,
    style: style.Style = .{},
    label: labels.Label = .{},
    box_w: f32 = 0,
    box_h: f32 = 0,
    rank: u32 = 0,
    cross: f32 = 0,
    center: Point = .{ .x = 0, .y = 0 },
    rect: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
};

const PEdge = struct {
    model_index: u32,
    start_entity: u32,
    end_entity: u32,
    dropped: bool = false,
    self_loop: bool = false,
    reversed: bool = false,
    dummy_start: u32 = 0,
    dummy_count: u32 = 0,
    offset: f32 = 0,
    label: labels.Label = .{},
};

const Dummy = struct {
    rank: u32,
    extent: f32 = 0,
    point: Point = .{ .x = 0, .y = 0 },
};

const ClusterInfo = struct {
    box: ?Rect = null,
    label: labels.Label = .{},
    style: style.Style = .{},
};

const Pair = struct {
    low_item: u32,
    high_item: u32,
};

const PairRec = struct {
    boundary: u32,
    low_pos: u32,
    high_pos: u32,
};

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
};

const Work = struct {
    arena: Allocator,
    model: *const model.Model,
    opts: Options,
    theme: theme_mod.Theme,

    vertex_styles: []style.Style,
    vertex_labels: []labels.Label,
    edge_styles: []style.Style,
    edge_labels: []labels.Label,
    clusters: []ClusterInfo,

    node_parent: []?u32,
    sg_parent: []?u32,
    outer_collapsed: []?u32,
    node_has_content: []bool,
    vertex_entity: []?u32,
    sg_entity: []?u32,
    entities: std.ArrayList(Entity),
    pedges: std.ArrayList(PEdge),
    dummies: std.ArrayList(Dummy),
    synth_map: std.StringHashMapUnmanaged(u32),

    max_rank: u32 = 0,
    layer_start: []u32 = &.{},
    order: []u32 = &.{},
    item_count: u32 = 0,
    pos: []u32 = &.{},
    pairs: []Pair = &.{},
    adj_start: []u32 = &.{},
    adj_items: []u32 = &.{},
    cross: []f32 = &.{},
    rank_centers: []f32 = &.{},

    fn entityCount(self: *const Work) u32 {
        return @intCast(self.entities.items.len);
    }

    fn dummyCount(self: *const Work) u32 {
        return @intCast(self.dummies.items.len);
    }

    fn isVertical(self: *const Work) bool {
        return self.model.direction == .TB or self.model.direction == .BT;
    }

    fn isVisibleCluster(self: *const Work, s: u32) bool {
        if (self.model.subgraphs[s].isCollapsed()) return false;
        return self.outer_collapsed[s] == null;
    }

    fn itemRank(self: *const Work, item: u32) u32 {
        const count = self.entityCount();
        if (item < count) return self.entities.items[item].rank;
        return self.dummies.items[item - count].rank;
    }

    fn labelHeight(label: labels.Label) f32 {
        return @as(f32, @floatFromInt(label.lines.len)) * label.line_h;
    }
};

fn metricsOf(label: labels.Label) shapes.Metrics {
    return .{
        .max_line_w = label.max_w,
        .line_count = label.lineCount(),
        .line_h = label.line_h,
    };
}

pub fn layout(arena: Allocator, m: *const model.Model, opts: Options) !scene.Scene {
    var w: Work = .{
        .arena = arena,
        .model = m,
        .opts = opts,
        .theme = opts.theme,
        .vertex_styles = &.{},
        .vertex_labels = &.{},
        .edge_styles = &.{},
        .edge_labels = &.{},
        .clusters = &.{},
        .node_parent = &.{},
        .sg_parent = &.{},
        .outer_collapsed = &.{},
        .node_has_content = &.{},
        .vertex_entity = &.{},
        .sg_entity = &.{},
        .entities = .empty,
        .pedges = .empty,
        .dummies = .empty,
        .synth_map = .empty,
    };
    try prepareStyles(&w);
    try buildContainment(&w);
    try projectGraph(&w);
    try assignRanks(&w);
    try buildOrdering(&w);
    try optimizeOrder(&w);
    try computeCoordinates(&w);
    try computeClusters(&w);
    try separateClusters(&w);
    try pushPlainNodesOutOfClusters(&w);
    try assignParallelOffsets(&w);
    return emitScene(&w);
}

fn resolveStyles(
    w: *Work,
    defaults: []const []const u8,
    classes: []const []const u8,
    extras: []const []const u8,
) !style.Style {
    var result: style.Style = .{};
    const base = w.theme.font_size;
    try style.apply(w.arena, &result, defaults, base);
    for (classes) |name| {
        if (w.model.findClassDef(name)) |def| {
            try style.apply(w.arena, &result, def.styles, base);
        }
    }
    try style.apply(w.arena, &result, extras, base);
    return result;
}

fn prepareStyles(w: *Work) !void {
    const V = w.model.vertices.len;
    w.vertex_styles = try w.arena.alloc(style.Style, V);
    w.vertex_labels = try w.arena.alloc(labels.Label, V);
    for (w.model.vertices, 0..) |v, i| {
        const resolved = try resolveStyles(w, &.{}, v.classes, v.styles);
        w.vertex_styles[i] = resolved;
        const fs = style.fontSize(w.theme, resolved);
        w.vertex_labels[i] = try labels.prepare(
            w.arena,
            v.text,
            v.label_type,
            fs,
            w.theme.label_line_height,
            w.opts.measurer,
        );
    }
    const E = w.model.edges.len;
    w.edge_styles = try w.arena.alloc(style.Style, E);
    w.edge_labels = try w.arena.alloc(labels.Label, E);
    for (w.model.edges, 0..) |e, i| {
        const resolved = try resolveStyles(w, w.model.default_link_style, e.classes, e.styles);
        w.edge_styles[i] = resolved;
        const fs = style.fontSize(w.theme, resolved);
        w.edge_labels[i] = try labels.prepare(
            w.arena,
            e.text,
            e.label_type,
            fs,
            w.theme.label_line_height,
            w.opts.measurer,
        );
    }
    const SG = w.model.subgraphs.len;
    w.clusters = try w.arena.alloc(ClusterInfo, SG);
    for (w.model.subgraphs, 0..) |sg, s| {
        const resolved = try resolveStyles(w, &.{}, sg.classes, &.{});
        const fs = style.fontSize(w.theme, resolved);
        w.clusters[s] = .{
            .label = try labels.prepare(
                w.arena,
                sg.title,
                sg.label_type,
                fs,
                w.theme.label_line_height,
                w.opts.measurer,
            ),
            .style = resolved,
        };
    }
}

fn buildContainment(w: *Work) !void {
    const V = w.model.vertices.len;
    const SG = w.model.subgraphs.len;
    w.node_parent = try w.arena.alloc(?u32, V);
    for (w.node_parent) |*slot| slot.* = null;
    w.sg_parent = try w.arena.alloc(?u32, SG);
    for (w.sg_parent) |*slot| slot.* = null;
    for (w.model.subgraphs, 0..) |sg, s| {
        for (sg.nodes) |id| {
            if (w.model.subgraph_index.get(id)) |child| {
                if (child != s) w.sg_parent[child] = @intCast(s);
            } else if (w.model.vertex_index.get(id)) |vi| {
                w.node_parent[vi] = @intCast(s);
            }
        }
    }
    w.outer_collapsed = try w.arena.alloc(?u32, SG);
    for (0..SG) |s| {
        var outer: ?u32 = null;
        var current: ?u32 = @intCast(s);
        var steps: u32 = 0;
        while (current != null and steps <= SG) : (steps += 1) {
            const idx: usize = current.?;
            if (w.model.subgraphs[idx].isCollapsed()) outer = current;
            current = w.sg_parent[idx];
        }
        w.outer_collapsed[s] = outer;
    }
}

fn addEntity(w: *Work, entity: Entity) !u32 {
    const index: u32 = @intCast(w.entities.items.len);
    try w.entities.append(w.arena, entity);
    return index;
}

fn collapsedEntity(w: *Work, s: u32) !u32 {
    if (w.sg_entity[s]) |index| return index;
    const info = w.clusters[s];
    const box = shapes.size(.collapsed_group, metricsOf(info.label));
    const index = try addEntity(w, .{
        .kind = .node,
        .drawn = true,
        .sg_index = s,
        .container = w.sg_parent[s],
        .shape = .collapsed_group,
        .style = info.style,
        .label = info.label,
        .box_w = box.w,
        .box_h = box.h,
    });
    w.sg_entity[s] = index;
    return index;
}

fn projectGraph(w: *Work) !void {
    const V = w.model.vertices.len;
    const SG = w.model.subgraphs.len;
    w.vertex_entity = try w.arena.alloc(?u32, V);
    for (w.vertex_entity) |*slot| slot.* = null;
    w.sg_entity = try w.arena.alloc(?u32, SG);
    for (w.sg_entity) |*slot| slot.* = null;

    for (w.model.vertices, 0..) |v, vi| {
        // A vertex entry that shares an id with a subgraph is the cluster
        // boundary node created for edge endpoints; the cluster proxy or
        // collapsed-group node represents it instead.
        if (w.model.subgraph_index.get(v.id) != null) continue;
        if (w.node_parent[vi]) |parent| {
            if (w.outer_collapsed[parent]) |target| {
                w.vertex_entity[vi] = try collapsedEntity(w, target);
                continue;
            }
        }
        const box = shapes.size(v.shape, metricsOf(w.vertex_labels[vi]));
        const index = try addEntity(w, .{
            .kind = .node,
            .drawn = true,
            .vertex_index = @intCast(vi),
            .container = w.node_parent[vi],
            .shape = v.shape,
            .style = w.vertex_styles[vi],
            .label = w.vertex_labels[vi],
            .box_w = box.w,
            .box_h = box.h,
        });
        w.vertex_entity[vi] = index;
    }

    w.node_has_content = try w.arena.alloc(bool, SG);
    for (w.node_has_content) |*slot| slot.* = false;
    for (0..SG) |s| {
        var has = false;
        for (w.model.subgraphs[s].nodes) |id| {
            if (w.model.subgraph_index.get(id)) |child| {
                if (child != s and !isHiddenSg(w, @intCast(child))) has = true;
            } else if (w.model.vertex_index.get(id)) |vi| {
                if (w.vertex_entity[vi]) |ent| {
                    const member = w.entities.items[ent];
                    if (member.drawn and member.container == @as(u32, @intCast(s))) {
                        has = true;
                    }
                }
            }
        }
        w.node_has_content[s] = has;
    }

    // Only clusters with an edge endpoint need a routing proxy; empty
    // clusters always need one so their title-only box participates in layout.
    const proxy_needed = try w.arena.alloc(bool, SG);
    for (proxy_needed) |*slot| slot.* = false;
    for (w.model.edges) |e| {
        for ([_][]const u8{ e.start, e.end }) |id| {
            if (w.model.subgraph_index.get(id)) |si| {
                if (w.outer_collapsed[si] == null) proxy_needed[si] = true;
            }
        }
    }
    for (0..SG) |s_usize| {
        const s: u32 = @intCast(s_usize);
        if (w.outer_collapsed[s]) |oc| {
            if (oc == s) _ = try collapsedEntity(w, s);
            continue;
        }
        if (w.model.subgraphs[s].isCollapsed()) continue;
        const empty = !w.node_has_content[s];
        if (!empty and !proxy_needed[s]) continue;
        const info = w.clusters[s];
        var box_w: f32 = 0;
        var box_h: f32 = 0;
        if (empty) {
            box_w = @max(info.label.max_w, 20.0);
            box_h = if (info.label.lines.len > 0)
                Work.labelHeight(info.label)
            else
                info.label.line_h;
        }
        const index = try addEntity(w, .{
            .kind = .proxy,
            .drawn = false,
            .sg_index = s,
            .container = s,
            .style = info.style,
            .label = info.label,
            .box_w = box_w,
            .box_h = box_h,
        });
        w.sg_entity[s] = index;
    }

    for (w.model.edges, 0..) |e, ei| {
        const start = try resolveEndpoint(w, e.start);
        const end = try resolveEndpoint(w, e.end);
        var pe: PEdge = .{
            .model_index = @intCast(ei),
            .start_entity = start,
            .end_entity = end,
            .label = w.edge_labels[ei],
        };
        if (start == end) {
            if (isCollapsedGroup(w, start)) {
                pe.dropped = true;
            } else {
                pe.self_loop = true;
            }
        }
        try w.pedges.append(w.arena, pe);
    }
}

fn isHiddenSg(w: *const Work, s: u32) bool {
    const oc = w.outer_collapsed[s] orelse return false;
    return oc != s;
}

fn isCollapsedGroup(w: *const Work, entity_index: u32) bool {
    const entity = w.entities.items[entity_index];
    const s = entity.sg_index orelse return false;
    return w.outer_collapsed[s] == s;
}

fn resolveEndpoint(w: *Work, id: []const u8) !u32 {
    if (w.model.subgraph_index.get(id)) |sub_index| {
        const s: u32 = sub_index;
        if (w.outer_collapsed[s]) |oc| {
            const entity = try collapsedEntity(w, oc);
            return entity;
        }
        if (w.sg_entity[s]) |index| return index;
    }
    if (w.model.vertex_index.get(id)) |vi| {
        if (w.vertex_entity[vi]) |index| return index;
    }
    if (w.synth_map.get(id)) |index| return index;
    const index = try synthesizeNode(w, id);
    return index;
}

fn synthesizeNode(w: *Work, id: []const u8) !u32 {
    const label = try labels.prepare(
        w.arena,
        id,
        .text,
        w.theme.font_size,
        w.theme.label_line_height,
        w.opts.measurer,
    );
    const box = shapes.size(.rect, metricsOf(label));
    const index = try addEntity(w, .{
        .kind = .node,
        .drawn = true,
        .shape = .rect,
        .label = label,
        .box_w = box.w,
        .box_h = box.h,
    });
    try w.synth_map.put(w.arena, id, index);
    return index;
}

fn edgeWeight(e: model.Edge) u32 {
    return @max(@as(u32, 1), e.length);
}

fn assignRanks(w: *Work) !void {
    const count = w.entityCount();
    if (count == 0) return;
    try breakCycles(w, count);
    try longestPathRanks(w, count);
    try insertDummies(w);
}

fn breakCycles(w: *Work, count: u32) !void {
    const active = try activeEdges(w);
    const out_deg = try w.arena.alloc(u32, count);
    for (out_deg) |*slot| slot.* = 0;
    for (active) |pe_index| {
        const pe = w.pedges.items[pe_index];
        out_deg[pe.start_entity] += 1;
    }
    const adj_start = try w.arena.alloc(u32, count + 1);
    adj_start[0] = 0;
    for (0..count) |i| adj_start[i + 1] = adj_start[i] + out_deg[i];
    const adj = try w.arena.alloc(u32, active.len);
    const cursor = try w.arena.dupe(u32, adj_start[0..count]);
    for (active) |pe_index| {
        const pe = w.pedges.items[pe_index];
        adj[cursor[pe.start_entity]] = @intCast(pe_index);
        cursor[pe.start_entity] += 1;
    }
    const state = try w.arena.alloc(u8, count);
    for (state) |*slot| slot.* = 0;
    const frames = try w.arena.alloc(Frame, count);
    for (0..count) |root_usize| {
        const root: u32 = @intCast(root_usize);
        if (state[root] != 0) continue;
        var top: usize = 1;
        frames[0] = .{ .node = root, .next = adj_start[root] };
        state[root] = 1;
        while (top > 0) {
            const frame = &frames[top - 1];
            if (frame.next >= adj_start[frame.node + 1]) {
                state[frame.node] = 2;
                top -= 1;
                continue;
            }
            const pe_index = adj[frame.next];
            frame.next += 1;
            const to = w.pedges.items[pe_index].end_entity;
            if (state[to] == 0) {
                state[to] = 1;
                frames[top] = .{ .node = to, .next = adj_start[to] };
                top += 1;
            } else if (state[to] == 1) {
                w.pedges.items[pe_index].reversed = true;
            }
        }
    }
}

const Frame = struct { node: u32, next: u32 };

/// Indices into `w.pedges` for non-dropped, non-self edges, in creation order.
fn activeEdges(w: *const Work) ![]u32 {
    var list: std.ArrayList(u32) = .empty;
    for (w.pedges.items, 0..) |pe, index| {
        if (pe.dropped or pe.self_loop) continue;
        try list.append(w.arena, @intCast(index));
    }
    const slice = try list.toOwnedSlice(w.arena);
    return slice;
}

fn longestPathRanks(w: *Work, count: u32) !void {
    const active = try activeEdges(w);
    const indeg = try w.arena.alloc(u32, count);
    for (indeg) |*slot| slot.* = 0;
    const out_deg = try w.arena.alloc(u32, count);
    for (out_deg) |*slot| slot.* = 0;
    for (active) |pe_index| {
        const pe = w.pedges.items[pe_index];
        const u = if (pe.reversed) pe.end_entity else pe.start_entity;
        const v = if (pe.reversed) pe.start_entity else pe.end_entity;
        out_deg[u] += 1;
        indeg[v] += 1;
    }
    const adj_start = try w.arena.alloc(u32, count + 1);
    adj_start[0] = 0;
    for (0..count) |i| adj_start[i + 1] = adj_start[i] + out_deg[i];
    const adj = try w.arena.alloc(u32, active.len);
    const cursor = try w.arena.dupe(u32, adj_start[0..count]);
    for (active) |pe_index| {
        const pe = w.pedges.items[pe_index];
        const u = if (pe.reversed) pe.end_entity else pe.start_entity;
        adj[cursor[u]] = @intCast(pe_index);
        cursor[u] += 1;
    }
    const ranks = try w.arena.alloc(u32, count);
    for (ranks) |*slot| slot.* = 0;
    const done = try w.arena.alloc(bool, count);
    for (done) |*slot| slot.* = false;
    const queue = try w.arena.alloc(u32, count);
    var head: u32 = 0;
    var tail: u32 = 0;
    for (0..count) |i| {
        if (indeg[i] == 0) {
            queue[tail] = @intCast(i);
            tail += 1;
        }
    }
    while (head < tail) {
        const u = queue[head];
        head += 1;
        done[u] = true;
        var i: u32 = adj_start[u];
        while (i < adj_start[u + 1]) : (i += 1) {
            const pe_index = adj[i];
            const pe = w.pedges.items[pe_index];
            const v = if (pe.reversed) pe.start_entity else pe.end_entity;
            const edge = w.model.edges[pe.model_index];
            const candidate = ranks[u] +| edgeWeight(edge);
            if (candidate > ranks[v]) ranks[v] = candidate;
            if (indeg[v] > 0) indeg[v] -= 1;
            if (indeg[v] == 0) {
                queue[tail] = v;
                tail += 1;
            }
        }
    }
    for (ranks, 0..) |rank, i| {
        if (!done[i]) ranks[i] = 0;
        _ = rank;
    }
    var max_rank: u32 = 0;
    for (ranks) |rank| max_rank = @max(max_rank, rank);
    w.max_rank = max_rank;
    for (w.entities.items, 0..) |*entity, i| entity.rank = ranks[i];
}

fn insertDummies(w: *Work) !void {
    const count = w.entityCount();
    const vertical = w.isVertical();
    for (w.pedges.items) |*pe| {
        if (pe.dropped or pe.self_loop) continue;
        const ru = w.entities.items[pe.start_entity].rank;
        const rv = w.entities.items[pe.end_entity].rank;
        if (ru == rv) continue;
        const step: i32 = if (rv > ru) 1 else -1;
        const diff: u32 = if (rv > ru) rv - ru else ru - rv;
        const total: u32 = diff - 1;
        pe.dummy_start = w.dummyCount();
        pe.dummy_count = total;
        var middle_extent: f32 = 0;
        const edge = w.model.edges[pe.model_index];
        if (pe.label.lines.len > 0 and edge.stroke != .invisible) {
            const lh = Work.labelHeight(pe.label) + 2 * label_pad_y;
            const lw = pe.label.max_w + 2 * label_pad_x;
            middle_extent = if (vertical) lw + 16.0 else lh + 16.0;
        }
        var k: u32 = 1;
        while (k <= total) : (k += 1) {
            const rank_i: i64 = @as(i64, @intCast(ru)) + @as(i64, step) * @as(i64, k);
            const rank: u32 = @intCast(@max(rank_i, 0));
            const extent: f32 = if (k - 1 == total / 2) middle_extent else 0;
            try w.dummies.append(w.arena, .{ .rank = rank, .extent = extent });
        }
    }
    w.item_count = count + w.dummyCount();
}

fn buildOrdering(w: *Work) !void {
    if (w.item_count == 0) return;
    const layer_count = w.max_rank + 1;
    const counts = try w.arena.alloc(u32, layer_count);
    for (counts) |*slot| slot.* = 0;
    for (w.entities.items) |entity| counts[entity.rank] += 1;
    for (w.dummies.items) |dummy| counts[dummy.rank] += 1;
    w.layer_start = try w.arena.alloc(u32, layer_count + 1);
    w.layer_start[0] = 0;
    for (0..layer_count) |r| w.layer_start[r + 1] = w.layer_start[r] + counts[r];
    w.order = try w.arena.alloc(u32, w.item_count);
    const cursor = try w.arena.dupe(u32, w.layer_start[0..layer_count]);
    var item: u32 = 0;
    while (item < w.item_count) : (item += 1) {
        const rank = w.itemRank(item);
        w.order[cursor[rank]] = item;
        cursor[rank] += 1;
    }
    try buildAdjacency(w);
}

fn buildAdjacency(w: *Work) !void {
    const entity_count = w.entityCount();
    var pairs: std.ArrayList(Pair) = .empty;
    for (w.pedges.items) |pe| {
        if (pe.dropped or pe.self_loop or pe.dummy_count == 0) {
            if (pe.dropped or pe.self_loop) continue;
            try appendChainPair(w, &pairs, pe.start_entity, pe.end_entity);
            continue;
        }
        var prev = pe.start_entity;
        var d: u32 = 0;
        while (d < pe.dummy_count) : (d += 1) {
            const current = entity_count + pe.dummy_start + d;
            try appendChainPair(w, &pairs, prev, current);
            prev = current;
        }
        try appendChainPair(w, &pairs, prev, pe.end_entity);
    }
    w.pairs = try pairs.toOwnedSlice(w.arena);
    const degree = try w.arena.alloc(u32, w.item_count);
    for (degree) |*slot| slot.* = 0;
    for (w.pairs) |pair| {
        degree[pair.low_item] += 1;
        degree[pair.high_item] += 1;
    }
    w.adj_start = try w.arena.alloc(u32, w.item_count + 1);
    w.adj_start[0] = 0;
    for (0..w.item_count) |i| w.adj_start[i + 1] = w.adj_start[i] + degree[i];
    w.adj_items = try w.arena.alloc(u32, 2 * w.pairs.len);
    const cursor = try w.arena.dupe(u32, w.adj_start[0..w.item_count]);
    for (w.pairs) |pair| {
        w.adj_items[cursor[pair.low_item]] = pair.high_item;
        cursor[pair.low_item] += 1;
        w.adj_items[cursor[pair.high_item]] = pair.low_item;
        cursor[pair.high_item] += 1;
    }
}

fn appendChainPair(w: *Work, pairs: *std.ArrayList(Pair), a: u32, b: u32) !void {
    const ra = w.itemRank(a);
    const rb = w.itemRank(b);
    if (ra + 1 == rb) {
        try pairs.append(w.arena, .{ .low_item = a, .high_item = b });
    } else if (rb + 1 == ra) {
        try pairs.append(w.arena, .{ .low_item = b, .high_item = a });
    }
}

fn recomputePositions(w: *Work) void {
    const layer_count = w.max_rank + 1;
    var r: u32 = 0;
    while (r < layer_count) : (r += 1) {
        const start = w.layer_start[r];
        const end = w.layer_start[r + 1];
        var i = start;
        while (i < end) : (i += 1) w.pos[w.order[i]] = i - start;
    }
}

fn optimizeOrder(w: *Work) !void {
    if (w.item_count == 0) return;
    w.pos = try w.arena.alloc(u32, w.item_count);
    recomputePositions(w);
    const best_order = try w.arena.dupe(u32, w.order);
    var best_cross = try countCrossings(w);
    const bary = try w.arena.alloc(f64, w.item_count);
    const sweeps: u32 = if (w.item_count <= sweep_item_cap) sweep_limit else 2;
    var iteration: u32 = 0;
    while (iteration < sweeps) : (iteration += 1) {
        var r: u32 = 1;
        while (r <= w.max_rank) : (r += 1) {
            try sweepLayer(w, r, r - 1, bary);
            const crossings = try countCrossings(w);
            if (crossings < best_cross) {
                best_cross = crossings;
                @memcpy(best_order, w.order);
            }
        }
        var back: i32 = @as(i32, @intCast(w.max_rank)) - 1;
        while (back >= 0) : (back -= 1) {
            const rank: u32 = @intCast(back);
            try sweepLayer(w, rank, rank + 1, bary);
            const crossings = try countCrossings(w);
            if (crossings < best_cross) {
                best_cross = crossings;
                @memcpy(best_order, w.order);
            }
        }
    }
    @memcpy(w.order, best_order);
    recomputePositions(w);
}

const BaryCtx = struct { bary: []const f64 };

fn baryLess(ctx: BaryCtx, a: u32, b: u32) bool {
    if (ctx.bary[a] != ctx.bary[b]) return ctx.bary[a] < ctx.bary[b];
    return a < b;
}

fn sweepLayer(w: *Work, rank: u32, neighbor_rank: u32, bary: []f64) !void {
    const start = w.layer_start[rank];
    const end = w.layer_start[rank + 1];
    var i = start;
    while (i < end) : (i += 1) {
        const item = w.order[i];
        var sum: f64 = 0;
        var count: f64 = 0;
        var nb: u32 = w.adj_start[item];
        while (nb < w.adj_start[item + 1]) : (nb += 1) {
            const neighbor = w.adj_items[nb];
            if (w.itemRank(neighbor) == neighbor_rank) {
                sum += @floatFromInt(w.pos[neighbor]);
                count += 1;
            }
        }
        const fallback: f64 = @floatFromInt(w.pos[item]);
        bary[item] = if (count > 0) sum / count else fallback;
    }
    const slice = w.order[start..end];
    std.sort.pdq(u32, slice, BaryCtx{ .bary = bary }, baryLess);
    var j: u32 = 0;
    while (j < slice.len) : (j += 1) w.pos[slice[j]] = j;
}

fn pairRecLess(_: void, a: PairRec, b: PairRec) bool {
    if (a.boundary != b.boundary) return a.boundary < b.boundary;
    if (a.low_pos != b.low_pos) return a.low_pos < b.low_pos;
    return a.high_pos < b.high_pos;
}

fn countCrossings(w: *Work) !f64 {
    if (w.pairs.len == 0) return 0;
    const recs = try w.arena.alloc(PairRec, w.pairs.len);
    for (w.pairs, 0..) |pair, i| {
        const boundary = w.itemRank(pair.low_item);
        recs[i] = .{
            .boundary = boundary,
            .low_pos = w.pos[pair.low_item],
            .high_pos = w.pos[pair.high_item],
        };
    }
    std.sort.pdq(PairRec, recs, {}, pairRecLess);
    var max_layer: usize = 0;
    var r: u32 = 0;
    while (r <= w.max_rank) : (r += 1) {
        const len: usize = w.layer_start[r + 1] - w.layer_start[r];
        max_layer = @max(max_layer, len);
    }
    const bit = try w.arena.alloc(u32, max_layer + 2);
    var total: f64 = 0;
    var index: usize = 0;
    while (index < recs.len) {
        const boundary = recs[index].boundary;
        const high_len: usize = w.layer_start[boundary + 2] - w.layer_start[boundary + 1];
        const bit_len = high_len + 2;
        @memset(bit[0..bit_len], 0);
        var seen: u32 = 0;
        while (index < recs.len and recs[index].boundary == boundary) : (index += 1) {
            const pos_val = recs[index].high_pos;
            var sum: u32 = 0;
            var k: usize = @as(usize, pos_val) + 1;
            while (k > 0) : (k -= k & (~k +% 1)) sum += bit[k];
            total += @floatFromInt(seen - sum);
            k = @as(usize, pos_val) + 1;
            while (k < bit_len) : (k += k & (~k +% 1)) bit[k] += 1;
            seen += 1;
        }
    }
    return total;
}

fn finalPoint(direction: model.Direction, cross: f32, rank_center: f32) Point {
    return switch (direction) {
        .TB => .{ .x = cross, .y = rank_center },
        .BT => .{ .x = cross, .y = -rank_center },
        .LR => .{ .x = rank_center, .y = cross },
        .RL => .{ .x = -rank_center, .y = cross },
    };
}

fn hasBox(entity: Entity) bool {
    return entity.box_w > 0 or entity.box_h > 0;
}

fn safeSpacing(value: f32, fallback: f32) f32 {
    return if (math.isFinite(value) and value >= 0) value else fallback;
}

fn crossExtentOf(w: *const Work, item: u32) f32 {
    const count = w.entityCount();
    if (item < count) {
        const entity = w.entities.items[item];
        return if (w.isVertical()) entity.box_w else entity.box_h;
    }
    return w.dummies.items[item - count].extent;
}

fn rankExtentOf(w: *const Work, item: u32) f32 {
    const count = w.entityCount();
    if (item < count) {
        const entity = w.entities.items[item];
        return if (w.isVertical()) entity.box_h else entity.box_w;
    }
    return 0;
}

fn gapBetween(w: *const Work, a: u32, b: u32) f32 {
    const base = safeSpacing(w.theme.node_spacing, 50.0);
    const count = w.entityCount();
    if (a >= count or b >= count) return base;
    const ea = w.entities.items[a];
    const eb = w.entities.items[b];
    if (!hasBox(ea) or !hasBox(eb)) return base;
    if (ea.container == eb.container) return base;
    if (ea.container != null and eb.container != null) return base + 2 * pad_x;
    return base + pad_x;
}

fn labelRankExtent(w: *const Work, label: labels.Label) f32 {
    if (w.isVertical()) return Work.labelHeight(label) + 2 * label_pad_y;
    return label.max_w + 2 * label_pad_x;
}

fn computeCoordinates(w: *Work) !void {
    if (w.item_count == 0) return;
    const layer_count = w.max_rank + 1;
    const rank_gap = try w.arena.alloc(f32, @max(w.max_rank, 1));
    for (rank_gap) |*slot| slot.* = safeSpacing(w.theme.rank_spacing, 50.0);
    if (w.max_rank > 0) try widenRankGaps(w, rank_gap);
    w.cross = try w.arena.alloc(f32, w.item_count);
    var r: u32 = 0;
    while (r < layer_count) : (r += 1) placeRankCross(w, r);
    const rank_max = try w.arena.alloc(f32, layer_count);
    for (rank_max) |*slot| slot.* = 0;
    var item: u32 = 0;
    while (item < w.item_count) : (item += 1) {
        const rank = w.itemRank(item);
        rank_max[rank] = @max(rank_max[rank], rankExtentOf(w, item));
    }
    w.rank_centers = try w.arena.alloc(f32, layer_count);
    w.rank_centers[0] = 0;
    var index: u32 = 1;
    while (index < layer_count) : (index += 1) {
        const gap = if (index - 1 < w.max_rank)
            rank_gap[index - 1]
        else
            safeSpacing(w.theme.rank_spacing, 50.0);
        const half_prev = rank_max[index - 1] / 2;
        const half_curr = rank_max[index] / 2;
        w.rank_centers[index] = w.rank_centers[index - 1] + half_prev + gap + half_curr;
    }
    const direction = w.model.direction;
    const count = w.entityCount();
    for (w.entities.items, 0..) |*entity, i| {
        const center = finalPoint(direction, w.cross[i], w.rank_centers[entity.rank]);
        entity.center = center;
        entity.rect = .{
            .x = center.x - entity.box_w / 2,
            .y = center.y - entity.box_h / 2,
            .w = entity.box_w,
            .h = entity.box_h,
        };
    }
    var di: u32 = 0;
    while (di < w.dummyCount()) : (di += 1) {
        const dummy = &w.dummies.items[di];
        dummy.point = finalPoint(direction, w.cross[count + di], w.rank_centers[dummy.rank]);
    }
}

fn widenRankGaps(w: *Work, rank_gap: []f32) !void {
    for (w.pedges.items) |pe| {
        if (pe.dropped or pe.self_loop) continue;
        const edge = w.model.edges[pe.model_index];
        if (edge.stroke == .invisible) continue;
        if (pe.label.lines.len == 0) continue;
        const ru = w.entities.items[pe.start_entity].rank;
        const rv = w.entities.items[pe.end_entity].rank;
        if (ru == rv) continue;
        const extent = labelRankExtent(w, pe.label);
        const diff: u32 = if (ru > rv) ru - rv else rv - ru;
        if (diff == 1) {
            const boundary: u32 = @min(ru, rv);
            if (boundary < w.max_rank) {
                rank_gap[boundary] = @max(rank_gap[boundary], extent + 20.0);
            }
            continue;
        }
        if (pe.dummy_count == 0) continue;
        const middle = w.dummies.items[pe.dummy_start + pe.dummy_count / 2];
        const required = extent / 2 + 20.0;
        if (middle.rank > 0) rank_gap[middle.rank - 1] = @max(rank_gap[middle.rank - 1], required);
        if (middle.rank < w.max_rank) rank_gap[middle.rank] = @max(rank_gap[middle.rank], required);
    }
}

fn placeRankCross(w: *Work, rank: u32) void {
    const start = w.layer_start[rank];
    const end = w.layer_start[rank + 1];
    var total: f32 = 0;
    var i = start;
    while (i < end) : (i += 1) {
        total += crossExtentOf(w, w.order[i]);
        if (i + 1 < end) total += gapBetween(w, w.order[i], w.order[i + 1]);
    }
    var cursor: f32 = -total / 2;
    i = start;
    while (i < end) : (i += 1) {
        const item = w.order[i];
        const extent = crossExtentOf(w, item);
        w.cross[item] = cursor + extent / 2;
        cursor += extent;
        if (i + 1 < end) cursor += gapBetween(w, item, w.order[i + 1]);
    }
}

fn mergeRect(target: *?Rect, r: Rect) void {
    if (!r.isFinite()) return;
    if (target.*) |current| {
        const min_x = @min(current.x, r.x);
        const min_y = @min(current.y, r.y);
        const max_x = @max(current.x + current.w, r.x + r.w);
        const max_y = @max(current.y + current.h, r.y + r.h);
        target.* = .{ .x = min_x, .y = min_y, .w = max_x - min_x, .h = max_y - min_y };
    } else {
        target.* = r;
    }
}

fn clusterTopBand(title_h: f32) f32 {
    if (title_h > 0) return @max(pad_top, title_h + 10.0);
    return pad_top;
}

fn computeClusters(w: *Work) !void {
    const SG = w.model.subgraphs.len;
    if (SG == 0) return;
    for (w.clusters) |*info| info.box = null;
    const content = try w.arena.alloc(?Rect, SG);
    for (content) |*slot| slot.* = null;
    for (w.entities.items) |entity| {
        if (!hasBox(entity)) continue;
        const container = entity.container orelse continue;
        mergeRect(&content[container], entity.rect);
    }
    var s_usize: usize = 0;
    while (s_usize < SG) : (s_usize += 1) {
        const s: u32 = @intCast(s_usize);
        if (!w.isVisibleCluster(s)) continue;
        var union_rect: ?Rect = content[s];
        for (w.model.subgraphs[s].nodes) |id| {
            const child = w.model.subgraph_index.get(id) orelse continue;
            if (child == s) continue;
            if (!w.isVisibleCluster(child)) continue;
            if (w.clusters[child].box) |child_box| mergeRect(&union_rect, child_box);
        }
        const inner = union_rect orelse Rect{ .x = -10, .y = -10, .w = 20, .h = 20 };
        const label = w.clusters[s].label;
        const title_h = Work.labelHeight(label);
        const top = clusterTopBand(title_h);
        var box: Rect = .{
            .x = inner.x - pad_x,
            .y = inner.y - top,
            .w = inner.w + 2 * pad_x,
            .h = inner.h + top + pad_bottom,
        };
        const min_w = label.max_w + 2 * pad_x;
        if (box.w < min_w) {
            const delta = (min_w - box.w) / 2;
            box.x -= delta;
            box.w = min_w;
        }
        w.clusters[s].box = box;
    }
}

fn isAncestor(w: *const Work, ancestor: u32, node: u32) bool {
    var current: ?u32 = w.sg_parent[node];
    var steps: u32 = 0;
    while (current != null and steps <= w.model.subgraphs.len) : (steps += 1) {
        const idx = current.?;
        if (idx == ancestor) return true;
        current = w.sg_parent[idx];
    }
    return false;
}

fn clustersRelated(w: *const Work, a: u32, b: u32) bool {
    return isAncestor(w, a, b) or isAncestor(w, b, a);
}

fn rectsOverlap(a: Rect, b: Rect) bool {
    if (!(a.w > 0) or !(a.h > 0) or !(b.w > 0) or !(b.h > 0)) return false;
    if (!(a.x < b.x + b.w and b.x < a.x + a.w)) return false;
    if (!(a.y < b.y + b.h and b.y < a.y + a.h)) return false;
    return true;
}

fn entityInCluster(w: *const Work, entity: Entity, cluster: u32) bool {
    var current = entity.container orelse return false;
    var steps: u32 = 0;
    while (steps <= w.model.subgraphs.len) : (steps += 1) {
        if (current == cluster) return true;
        current = w.sg_parent[current] orelse return false;
    }
    return false;
}

fn shiftSubtree(w: *Work, cluster: u32, dx: f32, dy: f32) void {
    for (w.entities.items) |*entity| {
        if (!entityInCluster(w, entity.*, cluster)) continue;
        entity.center.x += dx;
        entity.center.y += dy;
        entity.rect.x += dx;
        entity.rect.y += dy;
    }
}

fn shiftClusterAway(w: *Work, cluster: u32, own: Rect, other: Rect) !void {
    const overlap_x = @min(own.x + own.w, other.x + other.w) - @max(own.x, other.x);
    const overlap_y = @min(own.y + own.h, other.y + other.h) - @max(own.y, other.y);
    const margin: f32 = 10.0;
    const own_center = own.center();
    const other_center = other.center();
    if (overlap_x <= overlap_y) {
        const dx = (overlap_x + margin) * (if (own_center.x >= other_center.x) @as(f32, 1) else -1);
        shiftSubtree(w, cluster, dx, 0);
    } else {
        const dy = (overlap_y + margin) * (if (own_center.y >= other_center.y) @as(f32, 1) else -1);
        shiftSubtree(w, cluster, 0, dy);
    }
    try computeClusters(w);
}

/// Separate overlapping sibling clusters by moving the later-declared
/// cluster's whole subtree. Bounded rounds keep it deterministic and linear
/// enough for dense docs examples.
fn separateClusters(w: *Work) !void {
    const SG = w.model.subgraphs.len;
    if (SG < 2) return;
    var round: u32 = 0;
    while (round < 12) : (round += 1) {
        var moved = false;
        var i: usize = 0;
        while (i < SG and !moved) : (i += 1) {
            const a_idx: u32 = @intCast(i);
            if (!w.isVisibleCluster(a_idx)) continue;
            var j = i + 1;
            while (j < SG) : (j += 1) {
                const b_idx: u32 = @intCast(j);
                if (!w.isVisibleCluster(b_idx)) continue;
                if (clustersRelated(w, a_idx, b_idx)) continue;
                const a = w.clusters[a_idx].box orelse continue;
                const b = w.clusters[b_idx].box orelse continue;
                if (!rectsOverlap(a, b)) continue;
                const a_later = w.model.subgraphs[a_idx].declaration_index >
                    w.model.subgraphs[b_idx].declaration_index;
                if (a_later) {
                    try shiftClusterAway(w, a_idx, a, b);
                } else {
                    try shiftClusterAway(w, b_idx, b, a);
                }
                moved = true;
                break;
            }
        }
        if (!moved) return;
    }
}

fn clearPlainEntity(w: *Work, entity: *Entity) bool {
    const SG = w.model.subgraphs.len;
    var overlap = false;
    var s: usize = 0;
    while (s < SG) : (s += 1) {
        const s_idx: u32 = @intCast(s);
        if (!w.isVisibleCluster(s_idx)) continue;
        const box = w.clusters[s_idx].box orelse continue;
        if (rectsOverlap(entity.rect, box)) {
            overlap = true;
            break;
        }
    }
    if (!overlap) return false;
    const margin: f32 = 10.0;
    const vertical = w.isVertical();
    var low: f32 = math.inf(f32);
    var high: f32 = -math.inf(f32);
    s = 0;
    while (s < SG) : (s += 1) {
        const s_idx: u32 = @intCast(s);
        if (!w.isVisibleCluster(s_idx)) continue;
        const box = w.clusters[s_idx].box orelse continue;
        if (vertical) {
            if (!(entity.rect.y < box.y + box.h)) continue;
            if (!(box.y < entity.rect.y + entity.rect.h)) continue;
            low = @min(low, box.x);
            high = @max(high, box.x + box.w);
        } else {
            if (!(entity.rect.x < box.x + box.w)) continue;
            if (!(box.x < entity.rect.x + entity.rect.w)) continue;
            low = @min(low, box.y);
            high = @max(high, box.y + box.h);
        }
    }
    if (!math.isFinite(low) or !math.isFinite(high)) return false;
    if (vertical) {
        const right_x = high + margin;
        const left_x = low - margin - entity.rect.w;
        const new_x = if (@abs(right_x - entity.rect.x) <= @abs(left_x - entity.rect.x))
            right_x
        else
            left_x;
        const dx = new_x - entity.rect.x;
        entity.center.x += dx;
        entity.rect.x += dx;
    } else {
        const bottom_y = high + margin;
        const top_y = low - margin - entity.rect.h;
        const new_y = if (@abs(bottom_y - entity.rect.y) <= @abs(top_y - entity.rect.y))
            bottom_y
        else
            top_y;
        const dy = new_y - entity.rect.y;
        entity.center.y += dy;
        entity.rect.y += dy;
    }
    return true;
}

/// Plain nodes that share a rank with a cluster's members can fall inside the
/// cluster's union bounds. Slide them along the cross axis to the nearer free
/// side of every cluster that spans their cross band.
fn pushPlainNodesOutOfClusters(w: *Work) !void {
    if (w.model.subgraphs.len == 0) return;
    var round: u32 = 0;
    while (round < 6) : (round += 1) {
        var moved = false;
        for (w.entities.items) |*entity| {
            if (!entity.drawn or entity.container != null) continue;
            if (clearPlainEntity(w, entity)) moved = true;
        }
        if (!moved) return;
    }
}

const PairKeyRec = struct { key: u64, edge: u32 };

fn pairKeyLess(_: void, a: PairKeyRec, b: PairKeyRec) bool {
    if (a.key != b.key) return a.key < b.key;
    return a.edge < b.edge;
}

fn assignParallelOffsets(w: *Work) !void {
    var recs: std.ArrayList(PairKeyRec) = .empty;
    for (w.pedges.items, 0..) |pe, index| {
        if (pe.dropped) continue;
        const lo: u32 = @min(pe.start_entity, pe.end_entity);
        const hi: u32 = @max(pe.start_entity, pe.end_entity);
        const key: u64 = (@as(u64, lo) << 32) | @as(u64, hi);
        try recs.append(w.arena, .{ .key = key, .edge = @intCast(index) });
    }
    std.sort.pdq(PairKeyRec, recs.items, {}, pairKeyLess);
    var i: usize = 0;
    while (i < recs.items.len) {
        var end = i + 1;
        while (end < recs.items.len and recs.items[end].key == recs.items[i].key) : (end += 1) {}
        const group_len: f32 = @floatFromInt(end - i);
        var j = i;
        while (j < end) : (j += 1) {
            const position: f32 = @floatFromInt(j - i);
            const offset = (position - (group_len - 1) / 2) * parallel_gap;
            w.pedges.items[recs.items[j].edge].offset = offset;
        }
        i = end;
    }
}

fn negate(p: Point) Point {
    return .{ .x = -p.x, .y = -p.y };
}

fn normalize(p: Point) Point {
    const len = @sqrt(p.x * p.x + p.y * p.y);
    if (!(len > 1e-6)) return .{ .x = 1, .y = 0 };
    return .{ .x = p.x / len, .y = p.y / len };
}

fn perpendicular(p: Point) Point {
    return normalize(.{ .x = p.y, .y = -p.x });
}

fn anchorCenter(w: *const Work, entity_index: u32) Point {
    const entity = w.entities.items[entity_index];
    if (entity.kind == .proxy) {
        if (entity.sg_index) |s| {
            if (w.clusters[s].box) |box| return box.center();
        }
        return entity.center;
    }
    return entity.rect.center();
}

fn endpointBoundary(w: *const Work, entity_index: u32, toward: Point) Point {
    const entity = w.entities.items[entity_index];
    if (entity.kind == .proxy) {
        if (entity.sg_index) |s| {
            if (w.clusters[s].box) |box| return shapes.boundary(.rect, box, toward);
        }
        return entity.center;
    }
    return shapes.boundary(entity.shape, entity.rect, toward);
}

fn routePoints(w: *Work, pe: *const PEdge) ![]Point {
    const count: usize = pe.dummy_count;
    const pts = try w.arena.alloc(Point, count + 2);
    const start_center = anchorCenter(w, pe.start_entity);
    const end_center = anchorCenter(w, pe.end_entity);
    const first_toward = if (count > 0) w.dummies.items[pe.dummy_start].point else end_center;
    const last_toward = if (count > 0)
        w.dummies.items[pe.dummy_start + count - 1].point
    else
        start_center;
    pts[0] = endpointBoundary(w, pe.start_entity, first_toward);
    var i: usize = 0;
    while (i < count) : (i += 1) pts[i + 1] = w.dummies.items[pe.dummy_start + i].point;
    pts[count + 1] = endpointBoundary(w, pe.end_entity, last_toward);
    return pts;
}

const Curve = enum { smooth, linear, step, step_before, step_after };

const Tangents = struct { start: Point, end: Point };

fn curveKind(w: *const Work, edge: *const model.Edge) Curve {
    const name = mem.trim(u8, w.model.edgeCurve(edge) orelse "basis", " \t\r\n");
    if (std.ascii.eqlIgnoreCase(name, "linear")) return .linear;
    if (std.ascii.eqlIgnoreCase(name, "step")) return .step;
    if (std.ascii.eqlIgnoreCase(name, "stepbefore")) return .step_before;
    if (std.ascii.eqlIgnoreCase(name, "stepafter")) return .step_after;
    return .smooth;
}

fn shiftInterior(points: []Point, offset: f32) void {
    if (offset == 0 or points.len <= 2) return;
    const overall: Point = .{
        .x = points[points.len - 1].x - points[0].x,
        .y = points[points.len - 1].y - points[0].y,
    };
    const perp = perpendicular(overall);
    for (points[1 .. points.len - 1]) |*point| {
        point.x += perp.x * offset;
        point.y += perp.y * offset;
    }
}

fn buildEdgeOps(
    w: *Work,
    edge: *const model.Edge,
    points: []Point,
    ops: *std.ArrayList(PathOp),
    offset: f32,
) !Tangents {
    const kind = curveKind(w, edge);
    return switch (kind) {
        .smooth => buildSmoothOps(w, points, ops, offset),
        .linear => buildLinearOps(w, points, ops, offset),
        .step, .step_before, .step_after => buildStepOps(w, points, ops, kind, offset),
    };
}

fn buildSmoothOps(
    w: *Work,
    points: []Point,
    ops: *std.ArrayList(PathOp),
    offset: f32,
) !Tangents {
    if (points.len == 2) {
        const p0 = points[0];
        const p1 = points[1];
        const delta: Point = .{ .x = p1.x - p0.x, .y = p1.y - p0.y };
        const perp = perpendicular(delta);
        const lift = offset * (4.0 / 3.0);
        const c1: Point = .{
            .x = p0.x + delta.x / 3 + perp.x * lift,
            .y = p0.y + delta.y / 3 + perp.y * lift,
        };
        const c2: Point = .{
            .x = p0.x + delta.x * (2.0 / 3.0) + perp.x * lift,
            .y = p0.y + delta.y * (2.0 / 3.0) + perp.y * lift,
        };
        try ops.append(w.arena, .{ .move_to = p0 });
        try ops.append(w.arena, .{ .cubic_to = .{ .c1 = c1, .c2 = c2, .to = p1 } });
        return .{
            .start = .{ .x = c1.x - p0.x, .y = c1.y - p0.y },
            .end = .{ .x = p1.x - c2.x, .y = p1.y - c2.y },
        };
    }
    shiftInterior(points, offset);
    const n = points.len;
    try ops.append(w.arena, .{ .move_to = points[0] });
    var first_control = points[1];
    var last_control = points[n - 2];
    var i: usize = 0;
    while (i + 1 < n) : (i += 1) {
        const p_prev = if (i == 0) points[0] else points[i - 1];
        const p0 = points[i];
        const p1 = points[i + 1];
        const p_next = if (i + 2 < n) points[i + 2] else p1;
        const c1: Point = .{
            .x = p0.x + (p1.x - p_prev.x) / 6.0,
            .y = p0.y + (p1.y - p_prev.y) / 6.0,
        };
        const c2: Point = .{
            .x = p1.x - (p_next.x - p0.x) / 6.0,
            .y = p1.y - (p_next.y - p0.y) / 6.0,
        };
        if (i == 0) first_control = c1;
        last_control = c2;
        try ops.append(w.arena, .{ .cubic_to = .{ .c1 = c1, .c2 = c2, .to = p1 } });
    }
    return .{
        .start = .{ .x = first_control.x - points[0].x, .y = first_control.y - points[0].y },
        .end = .{ .x = points[n - 1].x - last_control.x, .y = points[n - 1].y - last_control.y },
    };
}

fn buildLinearOps(
    w: *Work,
    points: []Point,
    ops: *std.ArrayList(PathOp),
    offset: f32,
) !Tangents {
    if (points.len == 2 and offset != 0) {
        const p0 = points[0];
        const p1 = points[1];
        const perp = perpendicular(.{ .x = p1.x - p0.x, .y = p1.y - p0.y });
        const ctrl: Point = .{
            .x = (p0.x + p1.x) / 2 + perp.x * offset * 2,
            .y = (p0.y + p1.y) / 2 + perp.y * offset * 2,
        };
        try ops.append(w.arena, .{ .move_to = p0 });
        try ops.append(w.arena, .{ .quad_to = .{ .ctrl = ctrl, .to = p1 } });
        return .{
            .start = .{ .x = ctrl.x - p0.x, .y = ctrl.y - p0.y },
            .end = .{ .x = p1.x - ctrl.x, .y = p1.y - ctrl.y },
        };
    }
    shiftInterior(points, offset);
    try ops.append(w.arena, .{ .move_to = points[0] });
    var i: usize = 1;
    while (i < points.len) : (i += 1) try ops.append(w.arena, .{ .line_to = points[i] });
    const n = points.len;
    return .{
        .start = .{ .x = points[1].x - points[0].x, .y = points[1].y - points[0].y },
        .end = .{ .x = points[n - 1].x - points[n - 2].x, .y = points[n - 1].y - points[n - 2].y },
    };
}

fn appendLinePoint(
    w: *Work,
    ops: *std.ArrayList(PathOp),
    last: *Point,
    first_dir: *?Point,
    last_dir: *?Point,
    point: Point,
) !void {
    const dx = point.x - last.x;
    const dy = point.y - last.y;
    if (@abs(dx) < 1e-4 and @abs(dy) < 1e-4) return;
    const dir: Point = .{ .x = dx, .y = dy };
    if (first_dir.* == null) first_dir.* = dir;
    last_dir.* = dir;
    try ops.append(w.arena, .{ .line_to = point });
    last.* = point;
}

fn buildStepOps(
    w: *Work,
    points: []Point,
    ops: *std.ArrayList(PathOp),
    kind: Curve,
    offset: f32,
) !Tangents {
    const d: f32 = if (points.len == 2) offset else 0;
    try ops.append(w.arena, .{ .move_to = points[0] });
    var last = points[0];
    var first_dir: ?Point = null;
    var last_dir: ?Point = null;
    var i: usize = 0;
    while (i + 1 < points.len) : (i += 1) {
        const a = points[i];
        const b = points[i + 1];
        if (@abs(b.x - a.x) < 1e-4 or @abs(b.y - a.y) < 1e-4) {
            try appendLinePoint(w, ops, &last, &first_dir, &last_dir, b);
            continue;
        }
        switch (kind) {
            .step => {
                const mid_x = (a.x + b.x) / 2 + d;
                const p1: Point = .{ .x = mid_x, .y = a.y };
                const p2: Point = .{ .x = mid_x, .y = b.y };
                try appendLinePoint(w, ops, &last, &first_dir, &last_dir, p1);
                try appendLinePoint(w, ops, &last, &first_dir, &last_dir, p2);
                try appendLinePoint(w, ops, &last, &first_dir, &last_dir, b);
            },
            .step_before => {
                const p1: Point = .{ .x = a.x + d, .y = a.y };
                const p2: Point = .{ .x = a.x + d, .y = b.y };
                try appendLinePoint(w, ops, &last, &first_dir, &last_dir, p1);
                try appendLinePoint(w, ops, &last, &first_dir, &last_dir, p2);
                try appendLinePoint(w, ops, &last, &first_dir, &last_dir, b);
            },
            .step_after => {
                const p1: Point = .{ .x = a.x, .y = a.y + d };
                const p2: Point = .{ .x = b.x, .y = a.y + d };
                try appendLinePoint(w, ops, &last, &first_dir, &last_dir, p1);
                try appendLinePoint(w, ops, &last, &first_dir, &last_dir, p2);
                try appendLinePoint(w, ops, &last, &first_dir, &last_dir, b);
            },
            else => {},
        }
    }
    const fallback: Point = .{
        .x = points[points.len - 1].x - points[0].x,
        .y = points[points.len - 1].y - points[0].y,
    };
    return .{
        .start = first_dir orelse fallback,
        .end = last_dir orelse fallback,
    };
}

const Midpoint = struct { mid: Point, dir: Point };

fn polylineMidpoint(points: []const Point) Midpoint {
    if (points.len == 0) return .{ .mid = .{ .x = 0, .y = 0 }, .dir = .{ .x = 1, .y = 0 } };
    if (points.len == 1) return .{ .mid = points[0], .dir = .{ .x = 1, .y = 0 } };
    var total: f32 = 0;
    var i: usize = 0;
    while (i + 1 < points.len) : (i += 1) {
        total += @sqrt(distSquared(points[i], points[i + 1]));
    }
    if (!(total > 1e-6)) {
        const dir: Point = .{
            .x = points[1].x - points[0].x,
            .y = points[1].y - points[0].y,
        };
        return .{ .mid = points[0], .dir = dir };
    }
    const target = total / 2;
    var acc: f32 = 0;
    i = 0;
    while (i + 1 < points.len) : (i += 1) {
        const seg = points[i + 1];
        const len = @sqrt(distSquared(points[i], seg));
        if (acc + len >= target and len > 1e-6) {
            const t = (target - acc) / len;
            return .{
                .mid = .{
                    .x = points[i].x + (seg.x - points[i].x) * t,
                    .y = points[i].y + (seg.y - points[i].y) * t,
                },
                .dir = .{ .x = seg.x - points[i].x, .y = seg.y - points[i].y },
            };
        }
        acc += len;
    }
    const n = points.len;
    return .{
        .mid = points[n - 1],
        .dir = .{ .x = points[n - 1].x - points[n - 2].x, .y = points[n - 1].y - points[n - 2].y },
    };
}

fn distSquared(a: Point, b: Point) f32 {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    return dx * dx + dy * dy;
}

fn pushPath(
    w: *Work,
    items: *std.ArrayList(scene.Item),
    ops: *std.ArrayList(PathOp),
    paint: scene.Paint,
) ![]const PathOp {
    const owned = try ops.toOwnedSlice(w.arena);
    ops.* = .empty;
    try items.append(w.arena, .{ .path = .{ .ops = owned, .paint = paint } });
    return owned;
}

const HeadKind = enum { point, cross, circle };

fn emitHead(
    w: *Work,
    items: *std.ArrayList(scene.Item),
    kind: HeadKind,
    tip: Point,
    incoming: Point,
    color: Color,
    bounds: *Bounds,
) !void {
    const dir = normalize(incoming);
    const perp: Point = .{ .x = -dir.y, .y = dir.x };
    switch (kind) {
        .point => {
            const base: Point = .{ .x = tip.x - dir.x * arrow_len, .y = tip.y - dir.y * arrow_len };
            const b1: Point = .{
                .x = base.x + perp.x * arrow_half,
                .y = base.y + perp.y * arrow_half,
            };
            const b2: Point = .{
                .x = base.x - perp.x * arrow_half,
                .y = base.y - perp.y * arrow_half,
            };
            var ops: std.ArrayList(PathOp) = .empty;
            try ops.append(w.arena, .{ .move_to = tip });
            try ops.append(w.arena, .{ .line_to = b1 });
            try ops.append(w.arena, .{ .line_to = b2 });
            try ops.append(w.arena, .close);
            const paint: scene.Paint = .{
                .fill = color,
                .stroke = color,
                .stroke_width = 1.0,
                .line_join = .miter,
            };
            const owned = try pushPath(w, items, &ops, paint);
            bounds.addOps(owned);
        },
        .cross => {
            const center: Point = .{
                .x = tip.x - dir.x * head_circle_r,
                .y = tip.y - dir.y * head_circle_r,
            };
            const half: f32 = 5.0;
            const u: Point = .{
                .x = dir.x * half + perp.x * half,
                .y = dir.y * half + perp.y * half,
            };
            const v: Point = .{
                .x = dir.x * half - perp.x * half,
                .y = dir.y * half - perp.y * half,
            };
            var ops: std.ArrayList(PathOp) = .empty;
            try ops.append(w.arena, .{ .move_to = .{ .x = center.x + u.x, .y = center.y + u.y } });
            try ops.append(w.arena, .{ .line_to = .{ .x = center.x - u.x, .y = center.y - u.y } });
            try ops.append(w.arena, .{ .move_to = .{ .x = center.x + v.x, .y = center.y + v.y } });
            try ops.append(w.arena, .{ .line_to = .{ .x = center.x - v.x, .y = center.y - v.y } });
            const paint: scene.Paint = .{
                .fill = null,
                .stroke = color,
                .stroke_width = 2.0,
                .line_cap = .round,
            };
            const owned = try pushPath(w, items, &ops, paint);
            bounds.addOps(owned);
        },
        .circle => {
            const center: Point = .{
                .x = tip.x - dir.x * head_circle_r,
                .y = tip.y - dir.y * head_circle_r,
            };
            const rect: Rect = .{
                .x = center.x - head_circle_r,
                .y = center.y - head_circle_r,
                .w = 2 * head_circle_r,
                .h = 2 * head_circle_r,
            };
            const paint: scene.Paint = .{
                .fill = color,
                .stroke = color,
                .stroke_width = 1.0,
            };
            try items.append(w.arena, .{ .ellipse = .{ .rect = rect, .paint = paint } });
            bounds.addRect(rect);
        },
    }
}

fn endHead(kind: model.ArrowKind) ?HeadKind {
    return switch (kind) {
        .arrow_point, .double_arrow_point => .point,
        .arrow_cross, .double_arrow_cross => .cross,
        .arrow_circle, .double_arrow_circle => .circle,
        .arrow_open => null,
    };
}

fn startHead(kind: model.ArrowKind) ?HeadKind {
    return switch (kind) {
        .double_arrow_point => .point,
        .double_arrow_cross => .cross,
        .double_arrow_circle => .circle,
        else => null,
    };
}

fn emitEdgeLabel(
    w: *Work,
    label: labels.Label,
    center: Point,
    color: Color,
    items: *std.ArrayList(scene.Item),
    bounds: *Bounds,
) !void {
    if (label.lines.len == 0) return;
    const width = label.max_w + 2 * label_pad_x;
    const height = Work.labelHeight(label) + 2 * label_pad_y;
    const rect: Rect = .{
        .x = center.x - width / 2,
        .y = center.y - height / 2,
        .w = width,
        .h = height,
    };
    const box_paint: scene.Paint = .{
        .fill = w.theme.label_background,
        .stroke = null,
        .stroke_width = 0.0,
    };
    try items.append(w.arena, .{ .rect = .{ .rect = rect, .radius = 3.0, .paint = box_paint } });
    bounds.addRect(rect);
    const first_y = center.y - (@as(f32, @floatFromInt(label.lines.len - 1)) * label.line_h) / 2;
    for (label.lines, 0..) |line, index| {
        if (line.len == 0) continue;
        const y = first_y + @as(f32, @floatFromInt(index)) * label.line_h;
        try items.append(w.arena, .{ .text = .{
            .pos = .{ .x = center.x, .y = y },
            .text = line,
            .size = label.font_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = color,
        } });
    }
}

fn emitEdge(
    w: *Work,
    pe: *const PEdge,
    edge_items: *std.ArrayList(scene.Item),
    label_items: *std.ArrayList(scene.Item),
    bounds: *Bounds,
) !void {
    if (pe.dropped) return;
    const edge = &w.model.edges[pe.model_index];
    if (edge.stroke == .invisible) return;
    const st = w.edge_styles[pe.model_index];
    const color: ?Color = if (st.stroke_none) null else (st.stroke orelse w.theme.line_color);
    var width = st.stroke_width orelse if (edge.stroke == .thick) 3.5 else w.theme.stroke_width;
    if (!math.isFinite(width) or width < 0) width = 1.0;
    const dash: []const f32 = st.dash orelse if (edge.stroke == .dotted) &dotted_dash else &.{};
    const paint: scene.Paint = .{
        .fill = null,
        .stroke = color,
        .stroke_width = width,
        .dash = dash,
        .opacity = st.opacity orelse 1.0,
        .line_join = .round,
    };
    const label_color = style.textColor(st, w.theme.text_color);
    if (pe.self_loop) {
        try emitSelfLoop(w, pe, paint, color, label_color, edge_items, label_items, bounds);
        return;
    }
    const points = try routePoints(w, pe);
    var ops: std.ArrayList(PathOp) = .empty;
    const tangents = try buildEdgeOps(w, edge, points, &ops, pe.offset);
    if (color) |stroke_color| {
        const owned = try pushPath(w, edge_items, &ops, paint);
        bounds.addOps(owned);
        if (endHead(edge.kind)) |kind| {
            const tip = points[points.len - 1];
            try emitHead(w, edge_items, kind, tip, tangents.end, stroke_color, bounds);
        }
        if (startHead(edge.kind)) |kind| {
            const incoming = negate(tangents.start);
            try emitHead(w, edge_items, kind, points[0], incoming, stroke_color, bounds);
        }
    }
    if (pe.label.lines.len > 0) {
        const midpoint = polylineMidpoint(points);
        const perp = perpendicular(midpoint.dir);
        const height = Work.labelHeight(pe.label) + 2 * label_pad_y;
        // Parallel edges need room for their label boxes, not just for their
        // curves; spread labels on the same side by height + gap.
        const parallel_rank = pe.offset / parallel_gap;
        const label_shift = parallel_rank * (height + 6.0);
        const offset = height / 2 + label_line_gap + label_shift;
        const center: Point = .{
            .x = midpoint.mid.x + perp.x * offset,
            .y = midpoint.mid.y + perp.y * offset,
        };
        try emitEdgeLabel(w, pe.label, center, label_color, label_items, bounds);
    }
}

fn emitSelfLoop(
    w: *Work,
    pe: *const PEdge,
    paint: scene.Paint,
    color: ?Color,
    label_color: Color,
    edge_items: *std.ArrayList(scene.Item),
    label_items: *std.ArrayList(scene.Item),
    bounds: *Bounds,
) !void {
    const entity = w.entities.items[pe.start_entity];
    var box = entity.rect;
    if (entity.kind == .proxy) {
        if (entity.sg_index) |s| {
            if (w.clusters[s].box) |cluster_box| box = cluster_box;
        }
    }
    if (!(box.w > 0) or !(box.h > 0)) box = .{ .x = box.x - 20, .y = box.y - 15, .w = 40, .h = 30 };
    const center = box.center();
    const out: f32 = @max(16.0, 36.0 + pe.offset * 2);
    const toward_start: Point = .{
        .x = box.x + box.w + out,
        .y = center.y - box.h * 0.22,
    };
    const toward_end: Point = .{
        .x = box.x + box.w + out,
        .y = center.y + box.h * 0.22,
    };
    const start = endpointBoundary(w, pe.start_entity, toward_start);
    const end = endpointBoundary(w, pe.end_entity, toward_end);
    const c1: Point = .{ .x = box.x + box.w + out, .y = center.y - box.h * 0.65 - pe.offset * 0.5 };
    const c2: Point = .{ .x = box.x + box.w + out, .y = center.y + box.h * 0.65 + pe.offset * 0.5 };
    var ops: std.ArrayList(PathOp) = .empty;
    try ops.append(w.arena, .{ .move_to = start });
    try ops.append(w.arena, .{ .cubic_to = .{ .c1 = c1, .c2 = c2, .to = end } });
    const tangents: Tangents = .{
        .start = .{ .x = c1.x - start.x, .y = c1.y - start.y },
        .end = .{ .x = end.x - c2.x, .y = end.y - c2.y },
    };
    if (color) |stroke_color| {
        const owned = try pushPath(w, edge_items, &ops, paint);
        bounds.addOps(owned);
        const edge = &w.model.edges[pe.model_index];
        if (endHead(edge.kind)) |kind| {
            try emitHead(w, edge_items, kind, end, tangents.end, stroke_color, bounds);
        }
        if (startHead(edge.kind)) |kind| {
            try emitHead(w, edge_items, kind, start, negate(tangents.start), stroke_color, bounds);
        }
    }
    if (pe.label.lines.len > 0) {
        const width = pe.label.max_w + 2 * label_pad_x;
        const label_center: Point = .{
            .x = box.x + box.w + out + 8 + width / 2,
            .y = center.y,
        };
        try emitEdgeLabel(w, pe.label, label_center, label_color, label_items, bounds);
    }
}

fn emitNode(
    w: *Work,
    entity: *const Entity,
    items: *std.ArrayList(scene.Item),
    bounds: *Bounds,
) !void {
    const collapsed = entity.shape == .collapsed_group;
    const paint = if (collapsed)
        style.clusterPaint(w.theme, entity.style)
    else
        style.nodePaint(w.theme, entity.style);
    try shapes.emit(w.arena, items, entity.shape, entity.rect, paint, w.theme.radius);
    bounds.addRect(entity.rect);
    const default_text = if (collapsed) w.theme.text_color else w.theme.primary_text;
    const color = style.textColor(entity.style, default_text);
    const label = entity.label;
    if (label.lines.len == 0) return;
    const center = entity.rect.center();
    const first_y = center.y - (@as(f32, @floatFromInt(label.lines.len - 1)) * label.line_h) / 2;
    for (label.lines, 0..) |line, index| {
        if (line.len == 0) continue;
        try items.append(w.arena, .{ .text = .{
            .pos = .{ .x = center.x, .y = first_y + @as(f32, @floatFromInt(index)) * label.line_h },
            .text = line,
            .size = label.font_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = color,
        } });
    }
}

fn emitCluster(
    w: *Work,
    s: u32,
    box: Rect,
    items: *std.ArrayList(scene.Item),
    bounds: *Bounds,
) !void {
    const info = w.clusters[s];
    const paint = style.clusterPaint(w.theme, info.style);
    try items.append(w.arena, .{ .rect = .{ .rect = box, .radius = 0, .paint = paint } });
    bounds.addRect(box);
    const label = info.label;
    if (label.lines.len == 0) return;
    const color = style.textColor(info.style, w.theme.text_color);
    const title_h = Work.labelHeight(label);
    const top = clusterTopBand(title_h);
    const first_y = box.y + (top - title_h) / 2 + label.line_h / 2;
    const center_x = box.x + box.w / 2;
    for (label.lines, 0..) |line, index| {
        if (line.len == 0) continue;
        try items.append(w.arena, .{ .text = .{
            .pos = .{
                .x = center_x,
                .y = first_y + @as(f32, @floatFromInt(index)) * label.line_h,
            },
            .text = line,
            .size = label.font_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = color,
        } });
    }
}

fn emitScene(w: *Work) !scene.Scene {
    var cluster_items: std.ArrayList(scene.Item) = .empty;
    var edge_items: std.ArrayList(scene.Item) = .empty;
    var node_items: std.ArrayList(scene.Item) = .empty;
    var label_items: std.ArrayList(scene.Item) = .empty;
    var bounds: Bounds = .{};

    const SG = w.model.subgraphs.len;
    var s_back: i32 = @as(i32, @intCast(SG)) - 1;
    while (s_back >= 0) : (s_back -= 1) {
        const s: u32 = @intCast(s_back);
        if (!w.isVisibleCluster(s)) continue;
        const box = w.clusters[s].box orelse continue;
        try emitCluster(w, s, box, &cluster_items, &bounds);
    }
    for (w.pedges.items) |*pe| {
        try emitEdge(w, pe, &edge_items, &label_items, &bounds);
    }
    for (w.entities.items) |*entity| {
        if (!entity.drawn) continue;
        try emitNode(w, entity, &node_items, &bounds);
    }

    const total = cluster_items.items.len + edge_items.items.len +
        node_items.items.len + label_items.items.len;
    const items = try w.arena.alloc(scene.Item, total);
    var cursor: usize = 0;
    const parts = [_][]const scene.Item{
        cluster_items.items,
        edge_items.items,
        node_items.items,
        label_items.items,
    };
    for (parts) |part| {
        @memcpy(items[cursor .. cursor + part.len], part);
        cursor += part.len;
    }

    const padding_raw = w.theme.diagram_padding;
    const padding: f32 = if (math.isFinite(padding_raw) and padding_raw >= 0) padding_raw else 8.0;
    var view_box: Rect = .{ .x = 0, .y = 0, .w = 2 * padding, .h = 2 * padding };
    if (bounds.any) {
        const dx = padding - bounds.min_x;
        const dy = padding - bounds.min_y;
        translateItems(items, dx, dy);
        const vw = (bounds.max_x - bounds.min_x) + 2 * padding;
        const vh = (bounds.max_y - bounds.min_y) + 2 * padding;
        view_box = .{ .x = 0, .y = 0, .w = @max(vw, 1.0), .h = @max(vh, 1.0) };
    }
    try validateScene(items, view_box);
    return .{
        .view_box = view_box,
        .items = items,
        .background = w.theme.background,
        .font_family = w.theme.font_family,
        .title = w.model.acc_title,
        .desc = w.model.acc_description,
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

fn paintFinite(paint: scene.Paint) bool {
    if (!math.isFinite(paint.stroke_width) or !math.isFinite(paint.opacity)) return false;
    if (paint.fill) |fill| if (!math.isFinite(fill.a)) return false;
    if (paint.stroke) |stroke| if (!math.isFinite(stroke.a)) return false;
    for (paint.dash) |value| if (!math.isFinite(value)) return false;
    return true;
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
