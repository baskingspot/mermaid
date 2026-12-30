//! Deterministic layered graph layout primitive.
//!
//! Callers pass node sizes and directed edges; `layout` returns top-left node
//! placements and edge polylines in final coordinates. The engine is free of
//! `scene`/`svg` knowledge and every allocation comes from the caller's arena.
//! All slices in `Result` are owned by that arena and stay valid until it is
//! deinitialized; the input slices are only read during the call.
//!
//! Pipeline: break cycles with an iterative DFS in input order, contract
//! `rank_group` hints into super nodes, assign ranks with longest paths and
//! `min_len` edge spans, insert zero-sized dummy nodes for spans above one,
//! order each rank with barycenter sweeps, assign cross coordinates, and route
//! each original edge through clipped boundary points and dummy positions.
//! The canonical layout runs downward with rank on y; `Direction` swaps
//! and/or flips axes when coordinates are emitted. Routes stay inside the
//! returned `width`/`height` box.
//!
//! Rank-group conflicts: nodes in the same `rank_group` always share a rank.
//! If grouping contradicts edge directions (a cycle after contraction), the
//! quotient cycle is broken deterministically in input order and the affected
//! edge is routed as a backward or same-rank edge, so `min_len` is only
//! guaranteed for edges whose endpoint groups do not conflict. Intra-group
//! edges have rank span zero and are routed as detours.
//!
//! Routing summary: self-loops are one point at the node center; adjacent
//! ranks get a two-point center-to-center segment clipped at both node rects;
//! longer edges (including back edges) get one point per intermediate dummy
//! rank; same-rank edges get a deterministic three-point detour below the rank
//! row. Parallel edges shift cross coordinates by a small deterministic step.
//! Memory is O(V + E + D), where D is the total number of inserted dummy nodes
//! (the sum of edge rank spans minus one).

const std = @import("std");
const assert = std.debug.assert;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

pub const Size = struct { w: f32, h: f32 };

pub const NodeInput = struct {
    size: Size,
    /// Optional same-rank/group hint: nodes with equal `rank_group` share a
    /// rank when constraints allow it; null leaves the node free.
    rank_group: ?u32 = null,
};

pub const EdgeInput = struct {
    from: u32,
    to: u32,
    /// Minimum rank span. Zero is clamped to one.
    min_len: u8,
};

pub const Direction = enum { TB, BT, LR, RL };

// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Options = struct {
    direction: Direction = .TB,
    node_spacing: f32 = 50,
    rank_spacing: f32 = 50,
    max_sweeps: u8 = 8,
};

pub const NodePlacement = struct { x: f32, y: f32, w: f32, h: f32 };

pub const Point = struct { x: f32, y: f32 };

pub const Route = struct {
    /// Polyline from near the source boundary to near the target boundary.
    /// Self-loops carry a single point at the node center.
    points: []const Point,
};

pub const Result = struct {
    nodes: []NodePlacement,
    routes: []Route,
    width: f32,
    height: f32,
};

pub const Error = error{
    InvalidEdgeIndex,
    InvalidNodeSize,
    InvalidOptions,
    InvalidGeometry,
    GraphTooLarge,
    OutOfMemory,
};

const parallel_step: f32 = 6.0;
const detour_offset_min: f32 = 8.0;

const RawEdge = struct {
    from: u32,
    to: u32,
    len: u32,
};

const Spacing = struct {
    node: f32,
    rank: f32,
};

const SuperMap = struct {
    node_to_super: []u32,
    count: u32,
};

const CanonPoint = struct { c: f32, r: f32 };

const Bounds = struct {
    min_x: f32 = math.inf(f32),
    min_y: f32 = math.inf(f32),
    max_x: f32 = -math.inf(f32),
    max_y: f32 = -math.inf(f32),

    fn includePoint(self: *Bounds, p: Point) void {
        self.min_x = @min(self.min_x, p.x);
        self.min_y = @min(self.min_y, p.y);
        self.max_x = @max(self.max_x, p.x);
        self.max_y = @max(self.max_y, p.y);
    }

    fn includePlacement(self: *Bounds, place: NodePlacement) void {
        self.includePoint(.{ .x = place.x, .y = place.y });
        self.includePoint(.{ .x = place.x + place.w, .y = place.y + place.h });
    }
};

const GroupOrder = struct {
    first: []const u32,

    fn lessThan(ctx: GroupOrder, a: u32, b: u32) bool {
        if (ctx.first[a] != ctx.first[b]) return ctx.first[a] < ctx.first[b];
        return a < b;
    }
};

const BaryOrder = struct {
    bary: []const f32,

    fn lessThan(ctx: BaryOrder, a: u32, b: u32) bool {
        const ba = ctx.bary[a];
        const bb = ctx.bary[b];
        if (ba < bb) return true;
        if (ba > bb) return false;
        return a < b;
    }
};

const SweepPass = enum { down, up };

const Engine = struct {
    arena: Allocator,
    nodes: []const NodeInput,
    raw: []RawEdge,
    dir: Direction,
    node_spacing: f32,
    rank_spacing: f32,
    max_sweeps: u8,
    node_count: u32,
    dup_index: []u32 = &.{},
    rank: []u32 = &.{},
    max_rank: u32 = 0,
    dummy_start: []u32 = &.{},
    dummy_count: []u32 = &.{},
    total_items: u32 = 0,
    item_rank: []u32 = &.{},
    cross_size: []f32 = &.{},
    rank_size: []f32 = &.{},
    rank_start: []u32 = &.{},
    rank_count: []u32 = &.{},
    order: []u32 = &.{},
    pos: []u32 = &.{},
    adj_start: []u32 = &.{},
    adj: []u32 = &.{},
    rank_extent: []f32 = &.{},
    rank_pos: []f32 = &.{},
    cross_pos: []f32 = &.{},
};

/// Lay out a layered graph. All returned slices are arena-owned.
pub fn layout(
    arena: Allocator,
    nodes: []const NodeInput,
    edges: []const EdgeInput,
    opts: Options,
) Error!Result {
    const spacing: Spacing = try validateOptions(opts);
    const node_count: u32 = try validateInputs(nodes, edges);
    if (node_count == 0) {
        return .{ .nodes = &.{}, .routes = &.{}, .width = 0, .height = 0 };
    }
    const raw: []RawEdge = try arena.alloc(RawEdge, edges.len);
    for (edges, 0..) |edge, i| {
        raw[i] = .{
            .from = edge.from,
            .to = edge.to,
            .len = @max(@as(u32, edge.min_len), 1),
        };
    }
    var engine: Engine = .{
        .arena = arena,
        .nodes = nodes,
        .raw = raw,
        .dir = opts.direction,
        .node_spacing = spacing.node,
        .rank_spacing = spacing.rank,
        .max_sweeps = opts.max_sweeps,
        .node_count = node_count,
    };
    try rankNodes(&engine);
    try buildItems(&engine);
    try buildAdjacency(&engine);
    try buildInitialOrder(&engine);
    try optimizeOrder(&engine);
    try assignCoordinates(&engine);
    return emit(&engine);
}

fn validateOptions(opts: Options) Error!Spacing {
    if (!math.isFinite(opts.node_spacing)) return error.InvalidOptions;
    if (!math.isFinite(opts.rank_spacing)) return error.InvalidOptions;
    return .{
        .node = @max(opts.node_spacing, 0.0),
        .rank = @max(opts.rank_spacing, 0.0),
    };
}

fn validateInputs(nodes: []const NodeInput, edges: []const EdgeInput) Error!u32 {
    if (nodes.len > math.maxInt(u32)) return error.GraphTooLarge;
    if (edges.len > math.maxInt(u32)) return error.GraphTooLarge;
    const node_count: u32 = @intCast(nodes.len);
    for (nodes) |node| {
        if (!math.isFinite(node.size.w)) return error.InvalidNodeSize;
        if (!math.isFinite(node.size.h)) return error.InvalidNodeSize;
        if (node.size.w < 0.0) return error.InvalidNodeSize;
        if (node.size.h < 0.0) return error.InvalidNodeSize;
    }
    for (edges) |edge| {
        if (edge.from >= node_count) return error.InvalidEdgeIndex;
        if (edge.to >= node_count) return error.InvalidEdgeIndex;
    }
    return node_count;
}

fn hasRankGroups(nodes: []const NodeInput) bool {
    for (nodes) |node| {
        if (node.rank_group != null) return true;
    }
    return false;
}

fn rankSpan(a: u32, b: u32) u32 {
    return @max(a, b) - @min(a, b);
}

/// Iterative DFS in node/edge input order; marks back edges for reversal.
fn breakCycles(arena: Allocator, node_count: u32, raw: []const RawEdge) Error![]bool {
    const n: usize = node_count;
    const m = raw.len;
    const none: u32 = math.maxInt(u32);
    const reversed: []bool = try arena.alloc(bool, m);
    @memset(reversed, false);
    if (m == 0 or n == 0) return reversed;
    const head: []u32 = try arena.alloc(u32, n);
    @memset(head, none);
    const next: []u32 = try arena.alloc(u32, m);
    var i: usize = m;
    while (i > 0) {
        i -= 1;
        const e: u32 = @intCast(i);
        if (raw[e].from == raw[e].to) continue;
        next[e] = head[raw[e].from];
        head[raw[e].from] = e;
    }
    const Color = enum(u8) { white, gray, black };
    const color: []Color = try arena.alloc(Color, n);
    @memset(color, .white);
    const cursor: []u32 = try arena.alloc(u32, n);
    const stack: []u32 = try arena.alloc(u32, n);
    var root: u32 = 0;
    while (root < node_count) : (root += 1) {
        if (color[root] != .white) continue;
        stack[0] = root;
        var top: usize = 1;
        color[root] = .gray;
        cursor[root] = head[root];
        while (top > 0) {
            const u = stack[top - 1];
            const e = cursor[u];
            if (e == none) {
                color[u] = .black;
                top -= 1;
                continue;
            }
            cursor[u] = next[e];
            const v = raw[e].to;
            switch (color[v]) {
                .white => {
                    color[v] = .gray;
                    cursor[v] = head[v];
                    stack[top] = v;
                    top += 1;
                },
                .gray => reversed[e] = true,
                .black => {},
            }
        }
    }
    return reversed;
}

fn assignSupers(arena: Allocator, nodes: []const NodeInput) Error!SuperMap {
    const map: []u32 = try arena.alloc(u32, nodes.len);
    if (!hasRankGroups(nodes)) {
        for (map, 0..) |*slot, i| slot.* = @intCast(i);
        return .{ .node_to_super = map, .count = @intCast(nodes.len) };
    }
    var groups: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    var count: u32 = 0;
    for (nodes, 0..) |node, i| {
        if (node.rank_group) |group| {
            const entry = try groups.getOrPut(arena, group);
            if (!entry.found_existing) {
                entry.value_ptr.* = count;
                count += 1;
            }
            map[i] = entry.value_ptr.*;
        } else {
            map[i] = count;
            count += 1;
        }
    }
    return .{ .node_to_super = map, .count = count };
}

/// Longest path over a DAG; `reversed` flips the ranking orientation of edges.
fn longestPath(
    arena: Allocator,
    node_count: u32,
    raw: []const RawEdge,
    reversed: []const bool,
) Error![]u32 {
    const n: usize = node_count;
    const m = raw.len;
    const ranks: []u32 = try arena.alloc(u32, n);
    @memset(ranks, 0);
    if (m == 0) return ranks;
    const none: u32 = math.maxInt(u32);
    const head: []u32 = try arena.alloc(u32, n);
    @memset(head, none);
    const next: []u32 = try arena.alloc(u32, m);
    const indegree: []u32 = try arena.alloc(u32, n);
    @memset(indegree, 0);
    var i: usize = m;
    while (i > 0) {
        i -= 1;
        const u = if (reversed[i]) raw[i].to else raw[i].from;
        const v = if (reversed[i]) raw[i].from else raw[i].to;
        next[i] = head[u];
        head[u] = @intCast(i);
        indegree[v] += 1;
    }
    const queue: []u32 = try arena.alloc(u32, n);
    var q_head: usize = 0;
    var q_tail: usize = 0;
    for (0..n) |node| {
        if (indegree[node] == 0) {
            queue[q_tail] = @intCast(node);
            q_tail += 1;
        }
    }
    while (q_head < q_tail) {
        const u = queue[q_head];
        q_head += 1;
        var cur = head[u];
        while (cur != none) {
            const edge_index: usize = cur;
            const v = if (reversed[edge_index]) raw[edge_index].from else raw[edge_index].to;
            const candidate = ranks[u] + raw[edge_index].len;
            if (candidate > ranks[v]) ranks[v] = candidate;
            indegree[v] -= 1;
            if (indegree[v] == 0) {
                queue[q_tail] = v;
                q_tail += 1;
            }
            cur = next[edge_index];
        }
    }
    assert(q_tail == n);
    return ranks;
}

fn computeDuplicateIndices(self: *Engine) Error!void {
    self.dup_index = try self.arena.alloc(u32, self.raw.len);
    var counts: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    for (self.raw, 0..) |edge, i| {
        const lo: u64 = @min(edge.from, edge.to);
        const hi: u64 = @max(edge.from, edge.to);
        const key: u64 = (lo << 32) | hi;
        const entry = try counts.getOrPut(self.arena, key);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        self.dup_index[i] = entry.value_ptr.*;
        entry.value_ptr.* += 1;
    }
}

fn chainItem(self: *const Engine, edge_index: usize, span: u32, pos: u32) u32 {
    if (pos == 0 or pos == span) {
        const edge = self.raw[edge_index];
        const ascending = self.rank[edge.from] <= self.rank[edge.to];
        if (pos == 0) return if (ascending) edge.from else edge.to;
        return if (ascending) edge.to else edge.from;
    }
    return self.dummy_start[edge_index] + (pos - 1);
}

fn buildAdjacency(self: *Engine) Error!void {
    const total: usize = self.total_items;
    self.adj_start = try self.arena.alloc(u32, total + 1);
    const cursor: []u32 = try self.arena.alloc(u32, total);
    @memset(cursor, 0);
    for (self.raw, 0..) |edge, i| {
        if (edge.from == edge.to) continue;
        const span = rankSpan(self.rank[edge.from], self.rank[edge.to]);
        var p: u32 = 0;
        while (p < span) : (p += 1) {
            const a = chainItem(self, i, span, p);
            const b = chainItem(self, i, span, p + 1);
            cursor[a] += 1;
            cursor[b] += 1;
        }
    }
    var sum: u64 = 0;
    for (cursor, 0..) |degree, i| {
        self.adj_start[i] = @intCast(sum);
        cursor[i] = @intCast(sum);
        sum += degree;
        if (sum > math.maxInt(u32)) return error.GraphTooLarge;
    }
    self.adj_start[total] = @intCast(sum);
    self.adj = try self.arena.alloc(u32, @intCast(sum));
    for (self.raw, 0..) |edge, i| {
        if (edge.from == edge.to) continue;
        const span = rankSpan(self.rank[edge.from], self.rank[edge.to]);
        var p: u32 = 0;
        while (p < span) : (p += 1) {
            const a = chainItem(self, i, span, p);
            const b = chainItem(self, i, span, p + 1);
            self.adj[cursor[a]] = b;
            cursor[a] += 1;
            self.adj[cursor[b]] = a;
            cursor[b] += 1;
        }
    }
}

fn allocateRankBuckets(self: *Engine, rank_len: usize) Error!void {
    self.rank_count = try self.arena.alloc(u32, rank_len);
    @memset(self.rank_count, 0);
    for (0..self.total_items) |item| self.rank_count[self.item_rank[item]] += 1;
    self.rank_start = try self.arena.alloc(u32, rank_len + 1);
    var sum: u32 = 0;
    for (0..rank_len) |r| {
        self.rank_start[r] = sum;
        sum += self.rank_count[r];
    }
    self.rank_start[rank_len] = sum;
}

fn groupFirstIndices(arena: Allocator, nodes: []const NodeInput) Error![]u32 {
    const first: []u32 = try arena.alloc(u32, nodes.len);
    var groups: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    for (nodes, 0..) |node, i| {
        if (node.rank_group) |group| {
            const entry = try groups.getOrPut(arena, group);
            if (!entry.found_existing) entry.value_ptr.* = @intCast(i);
            first[i] = entry.value_ptr.*;
        } else {
            first[i] = @intCast(i);
        }
    }
    return first;
}

fn sortGroupedSegments(self: *Engine, rank_len: usize) Error!void {
    const first: []u32 = try groupFirstIndices(self.arena, self.nodes);
    const real_count: []u32 = try self.arena.alloc(u32, rank_len);
    @memset(real_count, 0);
    for (self.rank) |r| real_count[r] += 1;
    for (0..rank_len) |r| {
        const start = self.rank_start[r];
        const end = start + real_count[r];
        const context: GroupOrder = .{ .first = first };
        mem.sortUnstable(u32, self.order[start..end], context, GroupOrder.lessThan);
    }
}

fn refreshRankPositions(self: *Engine, rank: usize) void {
    const start = self.rank_start[rank];
    const count = self.rank_count[rank];
    for (0..count) |idx| {
        self.pos[self.order[start + idx]] = @intCast(idx);
    }
}

fn refreshAllPositions(self: *Engine) void {
    const rank_len: usize = @intCast(self.max_rank + 1);
    for (0..rank_len) |r| refreshRankPositions(self, r);
}

fn buildInitialOrder(self: *Engine) Error!void {
    const rank_len: usize = @intCast(self.max_rank + 1);
    try allocateRankBuckets(self, rank_len);
    self.order = try self.arena.alloc(u32, self.total_items);
    self.pos = try self.arena.alloc(u32, self.total_items);
    const cursor: []u32 = try self.arena.alloc(u32, rank_len);
    @memcpy(cursor, self.rank_start[0..rank_len]);
    var i: u32 = 0;
    while (i < self.node_count) : (i += 1) {
        const r = self.rank[i];
        self.order[cursor[r]] = i;
        cursor[r] += 1;
    }
    if (hasRankGroups(self.nodes)) try sortGroupedSegments(self, rank_len);
    var d: u32 = self.node_count;
    while (d < self.total_items) : (d += 1) {
        const r = self.item_rank[d];
        self.order[cursor[r]] = d;
        cursor[r] += 1;
    }
    refreshAllPositions(self);
}

fn maxRankCount(self: *const Engine) u32 {
    var max_count: u32 = 0;
    for (self.rank_count) |count| {
        if (count > max_count) max_count = count;
    }
    return max_count;
}

fn optimizeOrder(self: *Engine) Error!void {
    if (self.max_sweeps == 0) return;
    const bit: []u32 = try self.arena.alloc(u32, maxRankCount(self) + 1);
    const initial = totalCrossings(self, bit);
    if (initial == 0) return;
    const best: []u32 = try self.arena.alloc(u32, self.order.len);
    @memcpy(best, self.order);
    const bary: []f32 = try self.arena.alloc(f32, self.order.len);
    var best_crossings: u64 = initial;
    var sweep: u8 = 0;
    while (sweep < self.max_sweeps) : (sweep += 1) {
        barycenterPass(self, .down, bary);
        best_crossings = considerOrder(self, bit, best, best_crossings);
        if (best_crossings == 0) break;
        barycenterPass(self, .up, bary);
        best_crossings = considerOrder(self, bit, best, best_crossings);
        if (best_crossings == 0) break;
    }
    @memcpy(self.order, best);
}

fn considerOrder(self: *Engine, bit: []u32, best: []u32, best_crossings: u64) u64 {
    const count = totalCrossings(self, bit);
    if (count < best_crossings) {
        @memcpy(best, self.order);
        return count;
    }
    return best_crossings;
}

fn barycenterPass(self: *Engine, pass: SweepPass, bary: []f32) void {
    const rank_len: usize = @intCast(self.max_rank + 1);
    if (pass == .down) {
        var r: usize = 1;
        while (r < rank_len) : (r += 1) sortRankByBarycenter(self, r, r - 1, bary);
    } else {
        var r: usize = rank_len;
        while (r > 1) {
            r -= 1;
            sortRankByBarycenter(self, r - 1, r, bary);
        }
    }
}

fn sortRankByBarycenter(self: *Engine, rank: usize, neighbor_rank: usize, bary: []f32) void {
    const start = self.rank_start[rank];
    const count = self.rank_count[rank];
    if (count == 0) return;
    const slice = self.order[start .. start + count];
    const neighbor: u32 = @intCast(neighbor_rank);
    for (slice, 0..) |item, idx| {
        var sum: f32 = 0.0;
        var neighbors: u32 = 0;
        var ai = self.adj_start[item];
        const end = self.adj_start[item + 1];
        while (ai < end) : (ai += 1) {
            const other = self.adj[ai];
            if (self.item_rank[other] != neighbor) continue;
            sum += @floatFromInt(self.pos[other]);
            neighbors += 1;
        }
        if (neighbors > 0) {
            const neighbors_f: f32 = @floatFromInt(neighbors);
            bary[item] = sum / neighbors_f;
        } else {
            bary[item] = @floatFromInt(idx);
        }
    }
    const context: BaryOrder = .{ .bary = bary };
    mem.sortUnstable(u32, slice, context, BaryOrder.lessThan);
    for (slice, 0..) |item, idx| self.pos[item] = @intCast(idx);
}

fn totalCrossings(self: *const Engine, bit: []u32) u64 {
    const rank_len: usize = @intCast(self.max_rank + 1);
    if (rank_len < 2) return 0;
    var total: u64 = 0;
    var r: usize = 0;
    while (r + 1 < rank_len) : (r += 1) total += crossingsBetween(self, r, bit);
    return total;
}

fn crossingsBetween(self: *const Engine, rank: usize, bit: []u32) u64 {
    const lower_count = self.rank_count[rank + 1];
    @memset(bit[0 .. lower_count + 1], 0);
    var inserted: u64 = 0;
    var total: u64 = 0;
    const upper_start = self.rank_start[rank];
    const upper_count = self.rank_count[rank];
    const lower_rank: u32 = @intCast(rank + 1);
    var ui: u32 = 0;
    while (ui < upper_count) : (ui += 1) {
        const upper = self.order[upper_start + ui];
        const first = self.adj_start[upper];
        const last = self.adj_start[upper + 1];
        var ai = first;
        while (ai < last) : (ai += 1) {
            const lower = self.adj[ai];
            if (self.item_rank[lower] != lower_rank) continue;
            const before_or_at = fenwickSum(bit, self.pos[lower] + 1);
            total += inserted - before_or_at;
        }
        ai = first;
        while (ai < last) : (ai += 1) {
            const lower = self.adj[ai];
            if (self.item_rank[lower] != lower_rank) continue;
            fenwickAdd(bit, self.pos[lower] + 1, lower_count);
            inserted += 1;
        }
    }
    return total;
}

fn fenwickAdd(bit: []u32, start_index: u32, size: u32) void {
    var idx = start_index;
    while (idx <= size) {
        bit[idx] += 1;
        const low = idx & (0 -% idx);
        if (low > size - idx) break;
        idx += low;
    }
}

fn fenwickSum(bit: []const u32, start_index: u32) u32 {
    var idx = start_index;
    var sum: u32 = 0;
    while (idx > 0) {
        sum += bit[idx];
        idx -= idx & (0 -% idx);
    }
    return sum;
}

fn layoutRankCross(self: *Engine, rank: usize) void {
    const start = self.rank_start[rank];
    const count = self.rank_count[rank];
    if (count == 0) return;
    const slice = self.order[start .. start + count];
    var cursor: f32 = 0.0;
    for (slice) |item| {
        self.cross_pos[item] = cursor;
        cursor += self.cross_size[item] + self.node_spacing;
    }
    const total_width = cursor - self.node_spacing;
    const shift = -total_width * 0.5;
    for (slice) |item| self.cross_pos[item] += shift;
}

fn assignCoordinates(self: *Engine) Error!void {
    const rank_len: usize = @intCast(self.max_rank + 1);
    self.rank_extent = try self.arena.alloc(f32, rank_len);
    @memset(self.rank_extent, 0.0);
    self.rank_pos = try self.arena.alloc(f32, rank_len);
    self.cross_pos = try self.arena.alloc(f32, self.total_items);
    for (0..self.total_items) |item| {
        const r = self.item_rank[item];
        if (self.rank_size[item] > self.rank_extent[r]) self.rank_extent[r] = self.rank_size[item];
    }
    var cursor: f32 = 0.0;
    for (0..rank_len) |r| {
        self.rank_pos[r] = cursor;
        cursor += self.rank_extent[r] + self.rank_spacing;
    }
    for (0..rank_len) |r| layoutRankCross(self, r);
}

fn mapPoint(dir: Direction, p: CanonPoint) Point {
    return switch (dir) {
        .TB => .{ .x = p.c, .y = p.r },
        .BT => .{ .x = p.c, .y = -p.r },
        .LR => .{ .x = p.r, .y = p.c },
        .RL => .{ .x = -p.r, .y = p.c },
    };
}

fn mapNode(dir: Direction, c: f32, r: f32, cs: f32, rs: f32) NodePlacement {
    return switch (dir) {
        .TB => .{ .x = c, .y = r, .w = cs, .h = rs },
        .BT => .{ .x = c, .y = -(r + rs), .w = cs, .h = rs },
        .LR => .{ .x = r, .y = c, .w = rs, .h = cs },
        .RL => .{ .x = -(r + rs), .y = c, .w = rs, .h = cs },
    };
}

fn nodeCenter(self: *const Engine, item: u32) CanonPoint {
    const r = self.item_rank[item];
    return .{
        .c = self.cross_pos[item] + self.cross_size[item] * 0.5,
        .r = self.rank_pos[r] + self.rank_size[item] * 0.5,
    };
}

fn dummyCenter(self: *const Engine, item: u32) CanonPoint {
    const r = self.item_rank[item];
    return .{
        .c = self.cross_pos[item],
        .r = self.rank_pos[r] + self.rank_extent[r] * 0.5,
    };
}

fn clipToward(self: *const Engine, item: u32, target: CanonPoint) CanonPoint {
    const center = nodeCenter(self, item);
    const dx = target.c - center.c;
    const dy = target.r - center.r;
    if (dx == 0.0 and dy == 0.0) return center;
    const half_c = self.cross_size[item] * 0.5;
    const half_r = self.rank_size[item] * 0.5;
    var t: f32 = math.inf(f32);
    if (dx != 0.0) t = @min(t, half_c / @abs(dx));
    if (dy != 0.0) t = @min(t, half_r / @abs(dy));
    return .{ .c = center.c + dx * t, .r = center.r + dy * t };
}

fn parallelDelta(dup_index: u32) f32 {
    if (dup_index == 0) return 0.0;
    const half = (dup_index >> 1) + (dup_index & 1);
    const magnitude: f32 = @floatFromInt(half);
    const delta = magnitude * parallel_step;
    return if ((dup_index & 1) == 1) delta else -delta;
}

fn shiftCross(p: CanonPoint, delta: f32) CanonPoint {
    return .{ .c = p.c + delta, .r = p.r };
}

fn routePointCount(span: u32) usize {
    if (span == 0) return 3;
    if (span == 1) return 2;
    return @as(usize, span) + 1;
}

fn totalRoutePoints(self: *const Engine) usize {
    var total: usize = 0;
    for (self.raw) |edge| {
        if (edge.from == edge.to) {
            total += 1;
            continue;
        }
        total += routePointCount(rankSpan(self.rank[edge.from], self.rank[edge.to]));
    }
    return total;
}

fn writePoints(
    self: *const Engine,
    points: []const CanonPoint,
    pool: []Point,
    start: usize,
    bounds: *Bounds,
) usize {
    var out = start;
    for (points) |canonical| {
        const mapped = mapPoint(self.dir, canonical);
        pool[out] = mapped;
        bounds.includePoint(mapped);
        out += 1;
    }
    return out;
}

fn fillSelfLoop(
    self: *const Engine,
    edge: RawEdge,
    pool: []Point,
    start: usize,
    bounds: *Bounds,
) usize {
    const mapped = mapPoint(self.dir, nodeCenter(self, edge.from));
    pool[start] = mapped;
    bounds.includePoint(mapped);
    return start + 1;
}

fn fillAdjacent(
    self: *const Engine,
    edge_index: usize,
    edge: RawEdge,
    pool: []Point,
    start: usize,
    bounds: *Bounds,
) usize {
    const src = clipToward(self, edge.from, nodeCenter(self, edge.to));
    const dst = clipToward(self, edge.to, nodeCenter(self, edge.from));
    const delta = parallelDelta(self.dup_index[edge_index]);
    const points: [2]CanonPoint = .{
        .{ .c = src.c + delta, .r = src.r },
        .{ .c = dst.c + delta, .r = dst.r },
    };
    return writePoints(self, points[0..], pool, start, bounds);
}

fn fillSameRank(
    self: *const Engine,
    edge_index: usize,
    edge: RawEdge,
    rank: u32,
    pool: []Point,
    start: usize,
    bounds: *Bounds,
) usize {
    const src_center = nodeCenter(self, edge.from);
    const dst_center = nodeCenter(self, edge.to);
    const row_bottom = self.rank_pos[rank] + self.rank_extent[rank];
    const offset: f32 = if (self.rank_spacing > 0.0)
        self.rank_spacing * 0.5
    else
        detour_offset_min;
    const delta = parallelDelta(self.dup_index[edge_index]);
    const waypoint: CanonPoint = .{
        .c = (src_center.c + dst_center.c) * 0.5 + delta,
        .r = row_bottom + offset,
    };
    const src = clipToward(self, edge.from, waypoint);
    const dst = clipToward(self, edge.to, waypoint);
    const points: [3]CanonPoint = .{ src, waypoint, dst };
    return writePoints(self, points[0..], pool, start, bounds);
}

fn fillLong(
    self: *const Engine,
    edge_index: usize,
    edge: RawEdge,
    span: u32,
    pool: []Point,
    start: usize,
    bounds: *Bounds,
) usize {
    const dcount = span - 1;
    assert(self.dummy_count[edge_index] == dcount);
    const base = self.dummy_start[edge_index];
    const forward = self.rank[edge.to] > self.rank[edge.from];
    const delta = parallelDelta(self.dup_index[edge_index]);
    const first_id = if (forward) base else base + dcount - 1;
    const last_id = if (forward) base + dcount - 1 else base;
    const first_center = shiftCross(dummyCenter(self, first_id), delta);
    const last_center = shiftCross(dummyCenter(self, last_id), delta);
    const src = clipToward(self, edge.from, first_center);
    const dst = clipToward(self, edge.to, last_center);
    var out = start;
    const src_point = mapPoint(self.dir, src);
    pool[out] = src_point;
    bounds.includePoint(src_point);
    out += 1;
    var k: u32 = 0;
    while (k < dcount) : (k += 1) {
        const offset = if (forward) k else dcount - 1 - k;
        const center = shiftCross(dummyCenter(self, base + offset), delta);
        const mapped = mapPoint(self.dir, center);
        pool[out] = mapped;
        bounds.includePoint(mapped);
        out += 1;
    }
    const dst_point = mapPoint(self.dir, dst);
    pool[out] = dst_point;
    bounds.includePoint(dst_point);
    return out + 1;
}

fn fillRoute(
    self: *Engine,
    edge_index: usize,
    pool: []Point,
    start: usize,
    bounds: *Bounds,
) usize {
    const edge = self.raw[edge_index];
    if (edge.from == edge.to) return fillSelfLoop(self, edge, pool, start, bounds);
    const ra = self.rank[edge.from];
    const rb = self.rank[edge.to];
    const span = rankSpan(ra, rb);
    if (span == 0) {
        const rank = @min(ra, rb);
        return fillSameRank(self, edge_index, edge, rank, pool, start, bounds);
    }
    if (span == 1) return fillAdjacent(self, edge_index, edge, pool, start, bounds);
    return fillLong(self, edge_index, edge, span, pool, start, bounds);
}

fn shifted(value: f32, min: f32) f32 {
    const result = value - min;
    return if (result == 0.0) 0.0 else result;
}

fn positiveZero(value: f32) f32 {
    return if (value == 0.0) 0.0 else value;
}

fn pointFinite(p: Point) bool {
    return math.isFinite(p.x) and math.isFinite(p.y);
}

fn placementFinite(p: NodePlacement) bool {
    return math.isFinite(p.x) and math.isFinite(p.y) and
        math.isFinite(p.w) and math.isFinite(p.h);
}

fn finish(
    placements: []NodePlacement,
    routes: []Route,
    pool: []Point,
    bounds: Bounds,
) Error!Result {
    const min_x = bounds.min_x;
    const min_y = bounds.min_y;
    const width = bounds.max_x - min_x;
    const height = bounds.max_y - min_y;
    if (!math.isFinite(width)) return error.InvalidGeometry;
    if (!math.isFinite(height)) return error.InvalidGeometry;
    if (width < 0.0 or height < 0.0) return error.InvalidGeometry;
    for (placements) |*place| {
        if (!placementFinite(place.*)) return error.InvalidGeometry;
        place.x = shifted(place.x, min_x);
        place.y = shifted(place.y, min_y);
        place.w = positiveZero(place.w);
        place.h = positiveZero(place.h);
    }
    for (pool) |*p| {
        if (!pointFinite(p.*)) return error.InvalidGeometry;
        p.x = shifted(p.x, min_x);
        p.y = shifted(p.y, min_y);
    }
    return .{
        .nodes = placements,
        .routes = routes,
        .width = positiveZero(width),
        .height = positiveZero(height),
    };
}

fn emit(self: *Engine) Error!Result {
    const n: usize = self.node_count;
    const placements: []NodePlacement = try self.arena.alloc(NodePlacement, n);
    var bounds: Bounds = .{};
    for (0..n) |item| {
        const r = self.item_rank[item];
        const place = mapNode(
            self.dir,
            self.cross_pos[item],
            self.rank_pos[r],
            self.cross_size[item],
            self.rank_size[item],
        );
        placements[item] = place;
        bounds.includePlacement(place);
    }
    const point_total = totalRoutePoints(self);
    const pool: []Point = try self.arena.alloc(Point, point_total);
    const routes: []Route = try self.arena.alloc(Route, self.raw.len);
    var out: usize = 0;
    for (self.raw, 0..) |_, i| {
        const start = out;
        out = fillRoute(self, i, pool, out, &bounds);
        routes[i] = .{ .points = pool[start..out] };
    }
    return finish(placements, routes, pool, bounds);
}

// ---------------------------------------------------------------------------
// Engine phases
// ---------------------------------------------------------------------------

fn rankNodes(self: *Engine) Error!void {
    const reversed_orig: []bool = try breakCycles(self.arena, self.node_count, self.raw);
    const supers: SuperMap = try assignSupers(self.arena, self.nodes);
    const q_edges: []RawEdge = try self.arena.alloc(RawEdge, self.raw.len);
    var q_count: u32 = 0;
    for (self.raw, 0..) |edge, i| {
        const a = if (reversed_orig[i]) edge.to else edge.from;
        const b = if (reversed_orig[i]) edge.from else edge.to;
        const su = supers.node_to_super[a];
        const sv = supers.node_to_super[b];
        if (su == sv) continue;
        q_edges[q_count] = .{ .from = su, .to = sv, .len = edge.len };
        q_count += 1;
    }
    const q_slice = q_edges[0..q_count];
    const q_reversed: []bool = try breakCycles(self.arena, supers.count, q_slice);
    const super_rank: []u32 = try longestPath(self.arena, supers.count, q_slice, q_reversed);
    self.rank = try self.arena.alloc(u32, self.node_count);
    self.max_rank = 0;
    for (self.rank, 0..) |*slot, i| {
        const r = super_rank[supers.node_to_super[i]];
        slot.* = r;
        if (r > self.max_rank) self.max_rank = r;
    }
}

fn fillItemSizes(self: *Engine) void {
    const horizontal = self.dir == .LR or self.dir == .RL;
    for (self.nodes, 0..) |node, i| {
        self.item_rank[i] = self.rank[i];
        self.cross_size[i] = if (horizontal) node.size.h else node.size.w;
        self.rank_size[i] = if (horizontal) node.size.w else node.size.h;
    }
}

fn fillDummyItems(self: *Engine) void {
    var next_id: u32 = self.node_count;
    for (self.raw, 0..) |edge, i| {
        if (edge.from == edge.to) continue;
        const ra = self.rank[edge.from];
        const rb = self.rank[edge.to];
        const span = rankSpan(ra, rb);
        if (span <= 1) continue;
        const lo = @min(ra, rb);
        var k: u32 = 1;
        while (k < span) : (k += 1) {
            self.item_rank[next_id] = lo + k;
            self.cross_size[next_id] = 0.0;
            self.rank_size[next_id] = 0.0;
            next_id += 1;
        }
        assert(next_id == self.dummy_start[i] + self.dummy_count[i]);
    }
    assert(next_id == self.total_items);
}

fn buildItems(self: *Engine) Error!void {
    const n: usize = self.node_count;
    const m = self.raw.len;
    self.dummy_start = try self.arena.alloc(u32, m);
    self.dummy_count = try self.arena.alloc(u32, m);
    @memset(self.dummy_start, 0);
    @memset(self.dummy_count, 0);
    var dummy_total: u64 = 0;
    for (self.raw, 0..) |edge, i| {
        if (edge.from == edge.to) continue;
        const span = rankSpan(self.rank[edge.from], self.rank[edge.to]);
        if (span <= 1) continue;
        const start = @as(u64, n) + dummy_total;
        if (start > math.maxInt(u32)) return error.GraphTooLarge;
        self.dummy_start[i] = @intCast(start);
        self.dummy_count[i] = span - 1;
        dummy_total += span - 1;
    }
    const total64 = @as(u64, n) + dummy_total;
    if (total64 > math.maxInt(u32)) return error.GraphTooLarge;
    self.total_items = @intCast(total64);
    const total: usize = @intCast(self.total_items);
    self.item_rank = try self.arena.alloc(u32, total);
    self.cross_size = try self.arena.alloc(f32, total);
    self.rank_size = try self.arena.alloc(f32, total);
    fillItemSizes(self);
    fillDummyItems(self);
    try computeDuplicateIndices(self);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const TestArena = struct {
    state: std.heap.ArenaAllocator,

    fn init() TestArena {
        return .{ .state = .init(testing.allocator) };
    }

    fn deinit(self: *TestArena) void {
        self.state.deinit();
        self.* = undefined;
    }

    fn allocator(self: *TestArena) Allocator {
        return self.state.allocator();
    }
};

fn pointNearRect(p: Point, place: NodePlacement, tolerance: f32) bool {
    const left = place.x;
    const right = place.x + place.w;
    const top = place.y;
    const bottom = place.y + place.h;
    const dx: f32 = if (p.x < left) left - p.x else if (p.x > right) p.x - right else 0.0;
    const dy: f32 = if (p.y < top) top - p.y else if (p.y > bottom) p.y - bottom else 0.0;
    return dx <= tolerance and dy <= tolerance;
}

fn expectValid(result: Result, node_count: usize, edge_count: usize) !void {
    try testing.expectEqual(node_count, result.nodes.len);
    try testing.expectEqual(edge_count, result.routes.len);
    try testing.expect(math.isFinite(result.width));
    try testing.expect(math.isFinite(result.height));
    try testing.expect(result.width >= 0.0);
    try testing.expect(result.height >= 0.0);
    const eps: f32 = 1e-3;
    for (result.nodes) |place| {
        try testing.expect(placementFinite(place));
        try testing.expect(place.w >= 0.0);
        try testing.expect(place.h >= 0.0);
        try testing.expect(place.x >= -eps);
        try testing.expect(place.y >= -eps);
        try testing.expect(place.x + place.w <= result.width + eps);
        try testing.expect(place.y + place.h <= result.height + eps);
    }
    for (result.routes) |route| {
        try testing.expect(route.points.len >= 1);
        for (route.points) |p| {
            try testing.expect(pointFinite(p));
            try testing.expect(p.x >= -eps);
            try testing.expect(p.y >= -eps);
            try testing.expect(p.x <= result.width + eps);
            try testing.expect(p.y <= result.height + eps);
        }
    }
}

fn expectConnects(result: Result, edges: []const EdgeInput, tolerance: f32) !void {
    for (edges, 0..) |edge, i| {
        const route = result.routes[i];
        const first = route.points[0];
        const last = route.points[route.points.len - 1];
        try testing.expect(pointNearRect(first, result.nodes[edge.from], tolerance));
        try testing.expect(pointNearRect(last, result.nodes[edge.to], tolerance));
    }
}

fn expectSameLayout(a: Result, b: Result) !void {
    try testing.expectEqual(a.width, b.width);
    try testing.expectEqual(a.height, b.height);
    try testing.expectEqual(a.nodes.len, b.nodes.len);
    try testing.expectEqual(a.routes.len, b.routes.len);
    for (a.nodes, b.nodes) |left, right| {
        try testing.expectEqual(left.x, right.x);
        try testing.expectEqual(left.y, right.y);
        try testing.expectEqual(left.w, right.w);
        try testing.expectEqual(left.h, right.h);
    }
    for (a.routes, b.routes) |left, right| {
        try testing.expectEqual(left.points.len, right.points.len);
        for (left.points, right.points) |lp, rp| {
            try testing.expectEqual(lp.x, rp.x);
            try testing.expectEqual(lp.y, rp.y);
        }
    }
}

test "empty graph" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const result: Result = try layout(arena.allocator(), &.{}, &.{}, .{});
    try testing.expectEqual(@as(usize, 0), result.nodes.len);
    try testing.expectEqual(@as(usize, 0), result.routes.len);
    try testing.expectEqual(@as(f32, 0.0), result.width);
    try testing.expectEqual(@as(f32, 0.0), result.height);
}

test "single node and invalid inputs" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{.{ .size = .{ .w = 100, .h = 40 } }};
    const result: Result = try layout(arena.allocator(), &nodes, &.{}, .{});
    try expectValid(result, 1, 0);
    try testing.expectEqual(@as(f32, 100), result.width);
    try testing.expectEqual(@as(f32, 40), result.height);
    try testing.expectEqual(@as(f32, 0), result.nodes[0].x);
    try testing.expectEqual(@as(f32, 0), result.nodes[0].y);
    try testing.expectError(error.InvalidEdgeIndex, layout(arena.allocator(), &nodes, &.{
        .{ .from = 0, .to = 1, .min_len = 1 },
    }, .{}));
    const bad_nodes = [_]NodeInput{.{ .size = .{ .w = -1, .h = 10 } }};
    try testing.expectError(
        error.InvalidNodeSize,
        layout(arena.allocator(), &bad_nodes, &.{}, .{}),
    );
    const nan_nodes = [_]NodeInput{.{ .size = .{ .w = math.nan(f32), .h = 10 } }};
    try testing.expectError(
        error.InvalidNodeSize,
        layout(arena.allocator(), &nan_nodes, &.{}, .{}),
    );
    try testing.expectError(
        error.InvalidOptions,
        layout(arena.allocator(), &nodes, &.{}, .{ .node_spacing = math.inf(f32) }),
    );
}

test "disconnected nodes share a rank" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 80, .h = 40 } },
        .{ .size = .{ .w = 120, .h = 60 } },
        .{ .size = .{ .w = 60, .h = 30 } },
    };
    const result: Result = try layout(arena.allocator(), &nodes, &.{}, .{});
    try expectValid(result, 3, 0);
    try testing.expectEqual(@as(f32, 60), result.height);
    try testing.expectEqual(@as(f32, 80 + 50 + 120 + 50 + 60), result.width);
    try testing.expectEqual(@as(f32, 0), result.nodes[0].y);
    try testing.expectEqual(@as(f32, 0), result.nodes[1].y);
    try testing.expectEqual(@as(f32, 0), result.nodes[2].y);
    try testing.expectEqual(@as(f32, 0), result.nodes[0].x);
    try testing.expectEqual(@as(f32, 130), result.nodes[1].x);
    try testing.expectEqual(@as(f32, 300), result.nodes[2].x);
}

test "chain routes clip at node boundaries" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 100, .h = 40 } },
        .{ .size = .{ .w = 60, .h = 30 } },
        .{ .size = .{ .w = 80, .h = 20 } },
    };
    const edges = [_]EdgeInput{
        .{ .from = 0, .to = 1, .min_len = 1 },
        .{ .from = 1, .to = 2, .min_len = 1 },
    };
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, 3, 2);
    try expectConnects(result, &edges, 1e-3);
    try testing.expectEqual(@as(f32, 90), result.nodes[1].y);
    try testing.expectEqual(@as(f32, 170), result.nodes[2].y);
    try testing.expectEqual(@as(f32, 0), result.nodes[0].x);
    try testing.expectEqual(@as(f32, 20), result.nodes[1].x);
    try testing.expectEqual(@as(f32, 10), result.nodes[2].x);
    try testing.expectEqual(@as(f32, 100), result.width);
    try testing.expectEqual(@as(f32, 190), result.height);
    try testing.expectEqual(@as(usize, 2), result.routes[0].points.len);
    try testing.expectEqual(@as(f32, 50), result.routes[0].points[0].x);
    try testing.expectEqual(@as(f32, 40), result.routes[0].points[0].y);
    try testing.expectEqual(@as(f32, 50), result.routes[0].points[1].x);
    try testing.expectEqual(@as(f32, 90), result.routes[0].points[1].y);
}

test "branch keeps sibling order and spacing" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 60, .h = 30 } },
        .{ .size = .{ .w = 80, .h = 40 } },
        .{ .size = .{ .w = 80, .h = 40 } },
    };
    const edges = [_]EdgeInput{
        .{ .from = 0, .to = 1, .min_len = 1 },
        .{ .from = 0, .to = 2, .min_len = 1 },
    };
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, 3, 2);
    try expectConnects(result, &edges, 1e-3);
    try testing.expectEqual(@as(f32, 80), result.nodes[1].y);
    try testing.expectEqual(@as(f32, 80), result.nodes[2].y);
    try testing.expectEqual(@as(f32, 0), result.nodes[1].x);
    try testing.expectEqual(@as(f32, 130), result.nodes[2].x);
    try testing.expectEqual(@as(f32, 210), result.width);
    try testing.expectEqual(@as(f32, 120), result.height);
}

test "cycle reverses a back edge for ranking but routes original direction" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 60, .h = 30 } },
        .{ .size = .{ .w = 60, .h = 30 } },
        .{ .size = .{ .w = 60, .h = 30 } },
    };
    const edges = [_]EdgeInput{
        .{ .from = 0, .to = 1, .min_len = 1 },
        .{ .from = 1, .to = 2, .min_len = 1 },
        .{ .from = 2, .to = 0, .min_len = 1 },
    };
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, 3, 3);
    try expectConnects(result, &edges, 1e-3);
    try testing.expect(result.nodes[0].y < result.nodes[1].y);
    try testing.expect(result.nodes[1].y < result.nodes[2].y);
    try testing.expectEqual(@as(usize, 2), result.routes[0].points.len);
    try testing.expectEqual(@as(usize, 2), result.routes[1].points.len);
    try testing.expectEqual(@as(usize, 3), result.routes[2].points.len);
    const back = result.routes[2].points;
    try testing.expect(back[0].y > back[1].y);
    try testing.expect(back[1].y > back[2].y);
    try testing.expectEqual(@as(f32, 30 + 50 + 30 + 50), result.nodes[2].y);
}

test "self loop is one center point" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{.{ .size = .{ .w = 80, .h = 40 } }};
    const edges = [_]EdgeInput{.{ .from = 0, .to = 0, .min_len = 1 }};
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, 1, 1);
    try testing.expectEqual(@as(usize, 1), result.routes[0].points.len);
    try testing.expectEqual(@as(f32, 40), result.routes[0].points[0].x);
    try testing.expectEqual(@as(f32, 20), result.routes[0].points[0].y);
    try testing.expectEqual(@as(f32, 80), result.width);
    try testing.expectEqual(@as(f32, 40), result.height);
}

test "parallel edges are offset deterministically" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 80, .h = 40 } },
        .{ .size = .{ .w = 80, .h = 40 } },
    };
    const edges = [_]EdgeInput{
        .{ .from = 0, .to = 1, .min_len = 1 },
        .{ .from = 0, .to = 1, .min_len = 1 },
        .{ .from = 1, .to = 0, .min_len = 1 },
    };
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, 2, 3);
    try expectConnects(result, &edges, 8.0);
    try testing.expect(result.routes[0].points[0].x != result.routes[1].points[0].x);
    try testing.expect(result.routes[0].points[0].x != result.routes[2].points[0].x);
    try testing.expect(result.routes[1].points[0].x != result.routes[2].points[0].x);
    for (result.routes) |route| try testing.expectEqual(@as(usize, 2), route.points.len);
}

test "long edge min_len 3 inserts intermediate points" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 70, .h = 30 } },
        .{ .size = .{ .w = 90, .h = 40 } },
    };
    const edges = [_]EdgeInput{.{ .from = 0, .to = 1, .min_len = 3 }};
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, 2, 1);
    try expectConnects(result, &edges, 1e-3);
    try testing.expectEqual(@as(f32, 30 + 3 * 50), result.nodes[1].y);
    try testing.expectEqual(@as(f32, 30 + 3 * 50 + 40), result.height);
    try testing.expectEqual(@as(f32, 90), result.width);
    const route = result.routes[0].points;
    try testing.expectEqual(@as(usize, 4), route.len);
    try testing.expectEqual(@as(f32, 30), route[0].y);
    try testing.expectEqual(@as(f32, 80), route[1].y);
    try testing.expectEqual(@as(f32, 130), route[2].y);
    try testing.expectEqual(@as(f32, 180), route[3].y);
    try testing.expectEqual(@as(f32, 45), route[0].x);
    try testing.expectEqual(@as(f32, 45), route[1].x);
    try testing.expectEqual(@as(f32, 45), route[2].x);
    try testing.expectEqual(@as(f32, 45), route[3].x);
}

test "long edge with min_len 0 clamps and zero spacing is allowed" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 40, .h = 20 } },
        .{ .size = .{ .w = 40, .h = 20 } },
    };
    const edges = [_]EdgeInput{.{ .from = 0, .to = 1, .min_len = 0 }};
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{
        .node_spacing = 0,
        .rank_spacing = 0,
    });
    try expectValid(result, 2, 1);
    try expectConnects(result, &edges, 1e-3);
    try testing.expectEqual(@as(f32, 40), result.height);
    try testing.expectEqual(@as(usize, 2), result.routes[0].points.len);
}

test "rank_group shares a rank and keeps members adjacent" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 60, .h = 30 }, .rank_group = 7 },
        .{ .size = .{ .w = 60, .h = 30 } },
        .{ .size = .{ .w = 60, .h = 30 }, .rank_group = 7 },
    };
    const edges = [_]EdgeInput{.{ .from = 0, .to = 1, .min_len = 1 }};
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, 3, 1);
    try expectConnects(result, &edges, 1e-3);
    try testing.expectEqual(@as(f32, 0), result.nodes[0].y);
    try testing.expectEqual(@as(f32, 0), result.nodes[2].y);
    try testing.expectEqual(@as(f32, 80), result.nodes[1].y);
    try testing.expect(result.nodes[0].x < result.nodes[2].x);
}

test "rank_group raises members to the group longest path rank" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 60, .h = 30 }, .rank_group = 1 },
        .{ .size = .{ .w = 60, .h = 30 } },
        .{ .size = .{ .w = 60, .h = 30 }, .rank_group = 1 },
    };
    const edges = [_]EdgeInput{.{ .from = 1, .to = 2, .min_len = 1 }};
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, 3, 1);
    try expectConnects(result, &edges, 1e-3);
    try testing.expectEqual(result.nodes[0].y, result.nodes[2].y);
    try testing.expectEqual(result.nodes[0].y, 30 + 50);
    try testing.expectEqual(result.nodes[1].y, 0);
}

test "rank_group conflict keeps equality and routes edge backward" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 60, .h = 30 }, .rank_group = 3 },
        .{ .size = .{ .w = 60, .h = 30 } },
        .{ .size = .{ .w = 60, .h = 30 }, .rank_group = 3 },
    };
    const edges = [_]EdgeInput{
        .{ .from = 0, .to = 1, .min_len = 1 },
        .{ .from = 1, .to = 2, .min_len = 1 },
    };
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, 3, 2);
    try expectConnects(result, &edges, 1e-3);
    try testing.expectEqual(result.nodes[0].y, result.nodes[2].y);
    try testing.expect(result.nodes[1].y > result.nodes[0].y);
    try testing.expectEqual(@as(usize, 2), result.routes[0].points.len);
    try testing.expectEqual(@as(usize, 2), result.routes[1].points.len);
    const back = result.routes[1].points;
    try testing.expect(back[0].y > back[1].y);
}

test "rank_group same-rank and intra-group edges detour below the row" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 80, .h = 40 }, .rank_group = 9 },
        .{ .size = .{ .w = 80, .h = 40 }, .rank_group = 9 },
    };
    const edges = [_]EdgeInput{
        .{ .from = 0, .to = 1, .min_len = 1 },
        .{ .from = 0, .to = 1, .min_len = 1 },
    };
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, 2, 2);
    try expectConnects(result, &edges, 8.0);
    try testing.expectEqual(@as(usize, 3), result.routes[0].points.len);
    try testing.expectEqual(@as(usize, 3), result.routes[1].points.len);
    try testing.expectEqual(@as(f32, 40 + 25), result.height);
    try testing.expectEqual(result.nodes[0].y, result.nodes[1].y);
    try testing.expect(result.routes[0].points[1].y > result.nodes[0].y + 40);
    try testing.expect(result.routes[0].points[1].x != result.routes[1].points[1].x);
}

test "all four directions map axes and sizes consistently" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 100, .h = 40 } },
        .{ .size = .{ .w = 60, .h = 30 } },
    };
    const edges = [_]EdgeInput{.{ .from = 0, .to = 1, .min_len = 1 }};
    const expected = [_]Direction{ .TB, .BT, .LR, .RL };
    for (expected) |dir| {
        const result: Result = try layout(arena.allocator(), &nodes, &edges, .{ .direction = dir });
        try expectValid(result, 2, 1);
        try expectConnects(result, &edges, 1e-3);
        try testing.expectEqual(@as(f32, 100), result.nodes[0].w);
        try testing.expectEqual(@as(f32, 40), result.nodes[0].h);
        try testing.expectEqual(@as(f32, 60), result.nodes[1].w);
        try testing.expectEqual(@as(f32, 30), result.nodes[1].h);
        switch (dir) {
            .TB => {
                try testing.expect(result.nodes[0].y < result.nodes[1].y);
                try testing.expectEqual(@as(f32, 100), result.width);
                try testing.expectEqual(@as(f32, 40 + 50 + 30), result.height);
                try testing.expectEqual(@as(f32, 0), result.nodes[0].x);
                try testing.expectEqual(@as(f32, 20), result.nodes[1].x);
            },
            .BT => {
                try testing.expect(result.nodes[1].y < result.nodes[0].y);
                try testing.expectEqual(@as(f32, 100), result.width);
                try testing.expectEqual(@as(f32, 40 + 50 + 30), result.height);
                try testing.expectEqual(@as(f32, 0), result.nodes[0].x);
                try testing.expectEqual(@as(f32, 20), result.nodes[1].x);
            },
            .LR => {
                try testing.expect(result.nodes[0].x < result.nodes[1].x);
                try testing.expectEqual(@as(f32, 100 + 50 + 60), result.width);
                try testing.expectEqual(@as(f32, 40), result.height);
                try testing.expectEqual(@as(f32, 0), result.nodes[0].y);
                try testing.expectEqual(@as(f32, 5), result.nodes[1].y);
            },
            .RL => {
                try testing.expect(result.nodes[1].x < result.nodes[0].x);
                try testing.expectEqual(@as(f32, 100 + 50 + 60), result.width);
                try testing.expectEqual(@as(f32, 40), result.height);
                try testing.expectEqual(@as(f32, 0), result.nodes[0].y);
                try testing.expectEqual(@as(f32, 5), result.nodes[1].y);
            },
        }
    }
}

test "disconnected nodes in LR stack vertically" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 100, .h = 40 } },
        .{ .size = .{ .w = 60, .h = 30 } },
    };
    const result: Result = try layout(arena.allocator(), &nodes, &.{}, .{ .direction = .LR });
    try expectValid(result, 2, 0);
    try testing.expectEqual(@as(f32, 100), result.width);
    try testing.expectEqual(@as(f32, 40 + 50 + 30), result.height);
    try testing.expectEqual(@as(f32, 0), result.nodes[0].x);
    try testing.expectEqual(@as(f32, 0), result.nodes[1].x);
    try testing.expectEqual(@as(f32, 0), result.nodes[0].y);
    try testing.expectEqual(@as(f32, 40 + 50), result.nodes[1].y);
}

test "determinism across repeated runs" {
    var arena_a: TestArena = .init();
    defer arena_a.deinit();
    var arena_b: TestArena = .init();
    defer arena_b.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 80, .h = 40 }, .rank_group = 2 },
        .{ .size = .{ .w = 60, .h = 30 } },
        .{ .size = .{ .w = 90, .h = 50 }, .rank_group = 2 },
        .{ .size = .{ .w = 70, .h = 35 } },
        .{ .size = .{ .w = 50, .h = 25 } },
        .{ .size = .{ .w = 65, .h = 45 } },
    };
    const edges = [_]EdgeInput{
        .{ .from = 0, .to = 1, .min_len = 1 },
        .{ .from = 1, .to = 2, .min_len = 1 },
        .{ .from = 2, .to = 3, .min_len = 2 },
        .{ .from = 3, .to = 4, .min_len = 1 },
        .{ .from = 4, .to = 1, .min_len = 1 },
        .{ .from = 5, .to = 3, .min_len = 1 },
        .{ .from = 0, .to = 5, .min_len = 1 },
        .{ .from = 5, .to = 5, .min_len = 1 },
        .{ .from = 1, .to = 1, .min_len = 1 },
        .{ .from = 2, .to = 4, .min_len = 3 },
    };
    const opts: Options = .{
        .direction = .LR,
        .node_spacing = 37,
        .rank_spacing = 23,
        .max_sweeps = 6,
    };
    const first: Result = try layout(arena_a.allocator(), &nodes, &edges, opts);
    const second: Result = try layout(arena_b.allocator(), &nodes, &edges, opts);
    try expectValid(first, nodes.len, edges.len);
    try expectSameLayout(first, second);
    try expectConnects(first, &edges, 8.0);
}

test "barycenter sweeps remove adjacent rank crossings" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 40, .h = 20 } },
        .{ .size = .{ .w = 40, .h = 20 } },
        .{ .size = .{ .w = 40, .h = 20 } },
        .{ .size = .{ .w = 40, .h = 20 } },
    };
    const edges = [_]EdgeInput{
        .{ .from = 0, .to = 3, .min_len = 1 },
        .{ .from = 1, .to = 2, .min_len = 1 },
    };
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, 4, 2);
    try expectConnects(result, &edges, 1e-3);
    try testing.expect(result.nodes[0].x < result.nodes[1].x);
    try testing.expect(result.nodes[3].x < result.nodes[2].x);
    const frozen: Result = try layout(arena.allocator(), &nodes, &edges, .{ .max_sweeps = 0 });
    try expectValid(frozen, 4, 2);
    try testing.expect(frozen.nodes[0].x < frozen.nodes[1].x);
    try testing.expect(frozen.nodes[2].x < frozen.nodes[3].x);
}

test "barycenter sweeps include dummy nodes in crossing counts" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 40, .h = 20 } },
        .{ .size = .{ .w = 40, .h = 20 } },
        .{ .size = .{ .w = 40, .h = 20 } },
        .{ .size = .{ .w = 40, .h = 20 } },
    };
    const edges = [_]EdgeInput{
        .{ .from = 0, .to = 3, .min_len = 2 },
        .{ .from = 1, .to = 2, .min_len = 2 },
    };
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, 4, 2);
    try expectConnects(result, &edges, 1e-3);
    try testing.expectEqual(@as(usize, 3), result.routes[0].points.len);
    try testing.expectEqual(@as(usize, 3), result.routes[1].points.len);
    try testing.expect(result.nodes[3].x < result.nodes[2].x);
    try testing.expect(result.routes[0].points[1].y > result.nodes[0].y);
    try testing.expect(result.routes[0].points[1].y < result.nodes[3].y);
}

test "parallel long edges take distinct intermediate points" {
    var arena: TestArena = .init();
    defer arena.deinit();
    const nodes = [_]NodeInput{
        .{ .size = .{ .w = 60, .h = 30 } },
        .{ .size = .{ .w = 60, .h = 30 } },
    };
    const edges = [_]EdgeInput{
        .{ .from = 0, .to = 1, .min_len = 3 },
        .{ .from = 0, .to = 1, .min_len = 3 },
    };
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, 2, 2);
    try expectConnects(result, &edges, 8.0);
    try testing.expectEqual(@as(usize, 4), result.routes[0].points.len);
    try testing.expectEqual(@as(usize, 4), result.routes[1].points.len);
    try testing.expect(result.routes[0].points[1].x != result.routes[1].points[1].x);
    try testing.expect(result.routes[0].points[2].x != result.routes[1].points[2].x);
    try testing.expectEqual(result.routes[0].points[1].y, result.routes[1].points[1].y);
    try testing.expectEqual(result.routes[0].points[2].y, result.routes[1].points[2].y);
}

test "empty graph rejects edges" {
    var arena: TestArena = .init();
    defer arena.deinit();
    try testing.expectError(error.InvalidEdgeIndex, layout(arena.allocator(), &.{}, &.{
        .{ .from = 0, .to = 0, .min_len = 1 },
    }, .{}));
}

test "generated 500 nodes and 500 edges" {
    var arena: TestArena = .init();
    defer arena.deinit();
    var nodes: [500]NodeInput = undefined;
    for (&nodes, 0..) |*node, i| {
        node.* = .{
            .size = .{
                .w = 60.0 + @as(f32, @floatFromInt(i % 7)) * 10.0,
                .h = 30.0 + @as(f32, @floatFromInt(i % 5)) * 6.0,
            },
            .rank_group = if (i % 11 == 0) @as(u32, @intCast((i / 11) % 7)) else null,
        };
    }
    var edges: [500]EdgeInput = undefined;
    for (&edges, 0..) |*edge, i| {
        edge.* = .{
            .from = @intCast(i),
            .to = @intCast((i * 7 + 3) % 500),
            .min_len = @intCast(1 + (i % 3)),
        };
    }
    const result: Result = try layout(arena.allocator(), &nodes, &edges, .{});
    try expectValid(result, nodes.len, edges.len);
    try expectConnects(result, &edges, 8.0);
    try testing.expect(result.width > 0.0);
    try testing.expect(result.height > 0.0);
}
