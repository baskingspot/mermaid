//! Sequence diagram layout: `model.Model` plus `Options` to `scene.Scene`.
//!
//! Four phases, all linear in the actor and statement count:
//! 1. Prepare actor labels and box sizes, plus box and diagram titles.
//! 2. Flatten the statement tree into draw ops in walk order, assigning
//!    sequence numbers and collecting horizontal width requirements.
//! 3. Solve column positions from the base actor gaps and requirements.
//! 4. Walk the ops vertically, emitting layered scene items (group boxes,
//!    frames, lifelines, activations, message lines and heads, notes, labels,
//!    actor boxes, title) and finally the `Scene`.
//!
//! Lifetimes: every allocated string, path op slice, and item array lives in
//! the caller's `arena`. The model must outlive the call. No global state, no
//! hash-map iteration in output, and every coordinate is finite.

const std = @import("std");
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const options = @import("../../options.zig");
const Options = options.Options;
const scene = @import("../../scene.zig");
const Color = scene.Color;
const FontWeight = scene.FontWeight;
const Item = scene.Item;
const Paint = scene.Paint;
const PathOp = scene.PathOp;
const Point = scene.Point;
const Rect = scene.Rect;
const TextAnchor = scene.TextAnchor;
const theme_mod = @import("../../theme.zig");
const Theme = theme_mod.Theme;
const color = @import("color.zig");
const model = @import("model.zig");
const text = @import("text.zig");

// Diagram margins and minimum view box, in CSS pixels.
const margin_x: f32 = 50;
const margin_y: f32 = 10;
const min_view_width: f32 = 100;
const min_view_height: f32 = 40;

// Actor boxes and group boxes.
const actor_pad_x: f32 = 16;
const actor_pad_y: f32 = 10;
const glyph_band: f32 = 32;
const glyph_extra: f32 = 14;
const box_pad: f32 = 10;
const box_radius: f32 = 3;

// Vertical rhythm and message geometry.
const msg_row: f32 = 44;
const msg_pad: f32 = 12;
const label_gap: f32 = 10;
const self_w: f32 = 28;
const self_h: f32 = 22;
const act_w: f32 = 10;
const act_step: f32 = 4;
const act_min_h: f32 = 12;
const arrow_len: f32 = 10;
const arrow_half: f32 = 5;
const head_half: f32 = 4.5;
const central_r: f32 = 4;
const badge_h: f32 = 16;
const badge_min_w: f32 = 16;
const badge_text_size: f32 = 12;
const note_pad_x: f32 = 10;
const note_pad_y: f32 = 8;
const note_over: f32 = 16;
const destroy_offset: f32 = 16;
const destroy_half: f32 = 6;

// Frames and tabs.
const frame_pad_x: f32 = 15;
const frame_pad_bottom: f32 = 10;
const frame_header_gap: f32 = 12;
const frame_radius: f32 = 3;
const tab_w_min: f32 = 50;
const tab_h: f32 = 20;
const tab_chamfer: f32 = 8.4;
const tab_kind_size: f32 = 14;

// Text limits and title.
const wrap_width: f32 = 250;
const title_size: f32 = 18;
const title_gap: f32 = 16;

const frame_dash: []const f32 = &.{ 2, 2 };
const divider_dash: []const f32 = &.{ 3, 3 };
const message_dash: []const f32 = &.{ 3, 3 };

fn exceedsEdgeLimit(stmts: []const model.Stmt, limit: usize, total: *usize) bool {
    for (stmts) |stmt| switch (stmt) {
        .message => {
            if (total.* >= limit) return true;
            total.* += 1;
        },
        .frame => |frame| {
            if (exceedsEdgeLimit(frame.body, limit, total)) return true;
        },
        else => {},
    };
    return false;
}

pub fn layout(arena: Allocator, m: *const model.Model, opts: Options) !scene.Scene {
    var messages: usize = 0;
    if (exceedsEdgeLimit(m.stmts, opts.limits.max_edges, &messages)) {
        return error.TooManyEdges;
    }
    const th = opts.theme;
    const count = m.actors.len;

    const cols = try arena.alloc(Column, count);
    var row_h: f32 = if (count > 0) th.actor_height else 0;
    try prepareColumns(arena, opts, m, cols, &row_h);

    const box_titles = try prepareBoxTitles(arena, opts, m);
    const title = try prepareTitle(arena, opts, m.title);
    const collected = try collectOps(arena, opts, m, cols);

    try placeColumns(arena, opts, m, cols, collected.reqs, box_titles);

    var walker: Walker = try .init(
        arena,
        opts,
        m,
        cols,
        collected.ops,
        collected.frames,
        box_titles,
        row_h,
    );
    try walker.run();
    return walker.finish(title);
}

// ---------------------------------------------------------------------------
// Data types

const Column = struct {
    actor_id: model.ActorId,
    label: text.PreparedText,
    box_w: f32,
    box_h: f32,
    x: f32 = 0,
    create_y: ?f32 = null,
    destroy_y: ?f32 = null,
};

const Req = struct {
    lo: model.ActorId,
    hi: model.ActorId,
    need: f32,
};

const DividerOut = struct {
    label: text.PreparedText,
    line_y: f32 = 0,
};

const FrameMeta = struct {
    kind: model.FrameKind,
    label: text.PreparedText = .empty,
    color: ?[]const u8 = null,
    tab_w: f32 = 0,
    actor_lo: u32 = math.maxInt(u32),
    actor_hi: u32 = 0,
    has_actor: bool = false,
    // Runtime state filled by the vertical walk.
    top: f32 = 0,
    bottom: f32 = 0,
    left: f32 = 0,
    right: f32 = 0,
    header_h: f32 = 0,
    bg_slot: u32 = 0,
    content_bottom: f32 = 0,
    x_min: f32 = math.inf(f32),
    x_max: f32 = -math.inf(f32),
    divider_label_w: f32 = 0,
    dividers: std.ArrayList(DividerOut) = .empty,
};

const MessageOp = struct {
    from: model.ActorId,
    to: model.ActorId,
    arrow: model.Arrow,
    label: text.PreparedText,
    activate: bool,
    deactivate: bool,
    central: model.CentralConnection,
    shown: bool,
    number_text: ?[]const u8,
    badge_w: f32,
    created_actor: ?model.ActorId,
    destroy_actor: ?model.ActorId,
};

const NoteOp = struct {
    placement: model.NotePlacement,
    from: model.ActorId,
    to: model.ActorId,
    label: text.PreparedText,
};

const DividerOp = struct {
    frame: u32,
    label: text.PreparedText,
};

const Op = union(enum) {
    message: MessageOp,
    note: NoteOp,
    activate: model.ActorId,
    deactivate: model.ActorId,
    frame_open: u32,
    frame_close: u32,
    divider: DividerOp,
};

const Collected = struct {
    ops: []Op,
    reqs: []Req,
    frames: []FrameMeta,
};

// ---------------------------------------------------------------------------
// Phase 1: labels and box sizes

fn prepareColumns(
    arena: Allocator,
    opts: Options,
    m: *const model.Model,
    cols: []Column,
    row_h: *f32,
) !void {
    const th = opts.theme;
    const actor_wrap = @max(th.actor_width - 2 * actor_pad_x, 40);
    for (m.actors, 0..) |actor, i| {
        const wrap = model.Model.resolveWrap(actor.wrap, false);
        const label = try text.prepare(arena, opts.measurer, actor.label, .{
            .size = th.font_size,
            .line_height_factor = th.label_line_height,
        }, if (wrap) actor_wrap else 0);
        const extra: f32 = if (actor.kind == .participant) 0 else glyph_extra;
        const box_h = @max(th.actor_height, label.height + 2 * actor_pad_y + extra);
        const box_w = @max(th.actor_width, label.width + 2 * actor_pad_x);
        cols[i] = .{
            .actor_id = @intCast(i),
            .label = label,
            .box_w = box_w,
            .box_h = box_h,
        };
        row_h.* = @max(row_h.*, box_h);
    }
}

fn prepareBoxTitles(arena: Allocator, opts: Options, m: *const model.Model) ![]text.PreparedText {
    const th = opts.theme;
    const titles = try arena.alloc(text.PreparedText, m.boxes.len);
    for (m.boxes, 0..) |box, i| {
        const name = box.name orelse {
            titles[i] = .empty;
            continue;
        };
        const wrap = model.Model.resolveWrap(box.wrap, false);
        titles[i] = try text.prepare(arena, opts.measurer, name, .{
            .size = th.font_size,
            .line_height_factor = th.label_line_height,
        }, if (wrap) wrap_width else 0);
    }
    return titles;
}

fn prepareTitle(arena: Allocator, opts: Options, raw: ?[]const u8) !?text.PreparedText {
    const source = raw orelse return null;
    const th = opts.theme;
    const prepared = try text.prepare(arena, opts.measurer, source, .{
        .size = title_size,
        .line_height_factor = th.label_line_height,
        .bold = true,
    }, 0);
    return prepared;
}

// ---------------------------------------------------------------------------
// Phase 2: collect draw ops, numbering, and horizontal requirements

fn collectOps(
    arena: Allocator,
    opts: Options,
    m: *const model.Model,
    cols: []const Column,
) !Collected {
    var collector: Collector = .{
        .arena = arena,
        .measurer = opts.measurer,
        .th = opts.theme,
        .m = m,
        .cols = cols,
        .number = m.autonumber.start,
        .step = m.autonumber.step,
        .visible = false,
    };
    try collector.walk(m.stmts);
    return .{
        .ops = try collector.ops.toOwnedSlice(arena),
        .reqs = try collector.reqs.toOwnedSlice(arena),
        .frames = try collector.frames.toOwnedSlice(arena),
    };
}

const Collector = struct {
    arena: Allocator,
    measurer: text.TextMeasurer,
    th: Theme,
    m: *const model.Model,
    cols: []const Column,
    ops: std.ArrayList(Op) = .empty,
    reqs: std.ArrayList(Req) = .empty,
    frames: std.ArrayList(FrameMeta) = .empty,
    frame_stack: std.ArrayList(u32) = .empty,
    number: model.Number,
    step: model.Number,
    visible: bool,
    pending_create: ?model.ActorId = null,
    pending_destroy: ?model.ActorId = null,

    fn prepare(
        self: *Collector,
        raw: []const u8,
        wrap: ?bool,
        size: f32,
        bold: bool,
    ) !text.PreparedText {
        const wrap_on = model.Model.resolveWrap(wrap, false);
        return text.prepare(self.arena, self.measurer, raw, .{
            .size = size,
            .line_height_factor = self.th.label_line_height,
            .bold = bold,
        }, if (wrap_on) wrap_width else 0);
    }

    fn walk(self: *Collector, stmts: []const model.Stmt) Allocator.Error!void {
        for (stmts) |*stmt| try self.statement(stmt);
    }

    fn statement(self: *Collector, stmt: *const model.Stmt) Allocator.Error!void {
        switch (stmt.*) {
            .participant => |p| {
                if (p.create) self.pending_create = p.actor;
            },
            .destroy => |d| self.pending_destroy = d.actor,
            .message => |msg| try self.addMessage(&msg),
            .note => |note| try self.addNote(&note),
            .activate => |a| try self.ops.append(self.arena, .{ .activate = a.actor }),
            .deactivate => |a| try self.ops.append(self.arena, .{ .deactivate = a.actor }),
            .autonumber => |a| self.applyAutonumber(a),
            .frame => |frame| try self.addFrame(&frame),
            .divider => |d| try self.addDivider(&d),
            .title,
            .acc_title,
            .acc_descr,
            .link,
            .links,
            .properties,
            .details,
            => {},
        }
    }

    fn applyAutonumber(self: *Collector, stmt: model.AutonumberStmt) void {
        if (stmt.start) |start| self.number = start;
        if (stmt.step) |step| self.step = step;
        self.visible = stmt.visible;
    }

    fn pushReq(self: *Collector, lo: model.ActorId, hi: model.ActorId, need: f32) !void {
        if (hi <= lo or need <= 0) return;
        try self.reqs.append(self.arena, .{ .lo = lo, .hi = hi, .need = need });
    }

    fn touchFrameActors(self: *Collector, lo: model.ActorId, hi: model.ActorId) void {
        if (self.frame_stack.items.len == 0) return;
        const slot = self.frame_stack.items[self.frame_stack.items.len - 1];
        const frame = &self.frames.items[slot];
        frame.actor_lo = @min(frame.actor_lo, lo);
        frame.actor_hi = @max(frame.actor_hi, hi);
        frame.has_actor = true;
    }

    fn addMessage(self: *Collector, msg: *const model.Message) !void {
        const label = try self.prepare(msg.text, msg.wrap, self.th.font_size, false);
        const current = self.number;
        const shown = self.visible;
        self.number = self.number.add(self.step);
        var number_text: ?[]const u8 = null;
        var badge_w: f32 = 0;
        if (shown) {
            const bytes = try formatNumber(self.arena, current);
            number_text = bytes;
            const tw = self.measurer.width(bytes, badge_text_size, .{});
            badge_w = @max(badge_min_w, tw + 8);
        }
        const created_actor = self.pending_create;
        self.pending_create = null;
        const pending_destroy = self.pending_destroy;
        self.pending_destroy = null;
        const destroy_actor: ?model.ActorId = if (pending_destroy) |actor|
            (if (actor == msg.from or actor == msg.to) actor else null)
        else
            null;
        try self.messageReqs(msg, label, badge_w, created_actor);
        self.touchFrameActors(@min(msg.from, msg.to), @max(msg.from, msg.to));
        try self.ops.append(self.arena, .{ .message = .{
            .from = msg.from,
            .to = msg.to,
            .arrow = msg.arrow,
            .label = label,
            .activate = msg.activate,
            .deactivate = msg.deactivate,
            .central = msg.central,
            .shown = shown and badge_w > 0,
            .number_text = number_text,
            .badge_w = badge_w,
            .created_actor = created_actor,
            .destroy_actor = destroy_actor,
        } });
    }

    fn messageReqs(
        self: *Collector,
        msg: *const model.Message,
        label: text.PreparedText,
        badge_w: f32,
        created_actor: ?model.ActorId,
    ) !void {
        if (msg.from == msg.to) {
            if (@as(usize, msg.from) + 1 < self.cols.len) {
                const need = self_w + 8 + label.width + 16 + act_w + badge_w;
                try self.pushReq(msg.from, msg.from + 1, need);
            }
            return;
        }
        const lo = @min(msg.from, msg.to);
        const hi = @max(msg.from, msg.to);
        const central_extra: f32 = if (msg.central == .none) 0 else 4 * central_r;
        const created_half: f32 = if (created_actor) |actor| self.cols[actor].box_w / 2 else 0;
        const need = label.width + 2 * msg_pad + act_w + badge_w + central_extra + created_half;
        try self.pushReq(lo, hi, need);
    }

    fn addNote(self: *Collector, note_stmt: *const model.Note) !void {
        const label = try self.prepare(note_stmt.text, note_stmt.wrap, self.th.font_size, false);
        const w = label.width + 2 * note_pad_x;
        const margin = self.th.note_margin;
        switch (note_stmt.placement) {
            .left_of => {
                if (note_stmt.from > 0) {
                    try self.pushReq(note_stmt.from - 1, note_stmt.from, w + 2 * margin + act_w);
                }
            },
            .right_of => {
                if (@as(usize, note_stmt.from) + 1 < self.cols.len) {
                    try self.pushReq(note_stmt.from, note_stmt.from + 1, w + 2 * margin + act_w);
                }
            },
            .over => {
                const lo = @min(note_stmt.from, note_stmt.to);
                const hi = @max(note_stmt.from, note_stmt.to);
                if (lo == hi) {
                    if (lo > 0) try self.pushReq(lo - 1, lo, w / 2 + margin);
                    if (@as(usize, lo) + 1 < self.cols.len) {
                        try self.pushReq(lo, lo + 1, w / 2 + margin);
                    }
                } else {
                    try self.pushReq(lo, hi, w - 2 * note_over);
                }
            },
        }
        self.touchFrameActors(
            @min(note_stmt.from, note_stmt.to),
            @max(note_stmt.from, note_stmt.to),
        );
        try self.ops.append(self.arena, .{ .note = .{
            .placement = note_stmt.placement,
            .from = note_stmt.from,
            .to = note_stmt.to,
            .label = label,
        } });
    }

    fn addFrame(self: *Collector, frame_stmt: *const model.Frame) Allocator.Error!void {
        const slot: u32 = @intCast(self.frames.items.len);
        var meta: FrameMeta = .{
            .kind = frame_stmt.kind,
            .color = if (frame_stmt.kind == .rect)
                frame_stmt.color orelse frame_stmt.label
            else
                null,
        };
        if (frame_stmt.kind != .rect) {
            const kind_name = frameKindName(frame_stmt.kind);
            const kind_w = self.measurer.width(kind_name, tab_kind_size, .{ .bold = true });
            meta.tab_w = @max(tab_w_min, kind_w + 16);
            if (frame_stmt.label.len > 0) {
                const display = try self.arena.print("[{s}]", .{frame_stmt.label});
                meta.label = try self.prepare(display, frame_stmt.wrap, self.th.font_size, false);
            }
        }
        try self.frames.append(self.arena, meta);
        try self.frame_stack.append(self.arena, slot);
        try self.ops.append(self.arena, .{ .frame_open = slot });
        try self.walk(frame_stmt.body);
        _ = self.frame_stack.pop();
        const frame = &self.frames.items[slot];
        if (frame.has_actor and frame.kind != .rect and frame.label.width > 0 and
            frame.actor_hi > frame.actor_lo)
        {
            const need = frame.tab_w + 8 + frame.label.width + 10 - 2 * frame_pad_x;
            try self.pushReq(frame.actor_lo, frame.actor_hi, need);
        }
        if (self.frame_stack.items.len > 0) {
            const parent_slot = self.frame_stack.items[self.frame_stack.items.len - 1];
            const parent = &self.frames.items[parent_slot];
            if (frame.has_actor) {
                parent.actor_lo = @min(parent.actor_lo, frame.actor_lo);
                parent.actor_hi = @max(parent.actor_hi, frame.actor_hi);
                parent.has_actor = true;
            }
        }
        try self.ops.append(self.arena, .{ .frame_close = slot });
    }

    fn addDivider(self: *Collector, div: *const model.Divider) !void {
        if (self.frame_stack.items.len == 0) return;
        const slot = self.frame_stack.items[self.frame_stack.items.len - 1];
        var label: text.PreparedText = .empty;
        if (div.label.len > 0) {
            const display = try self.arena.print("[{s}]", .{div.label});
            label = try self.prepare(display, div.wrap, self.th.font_size, false);
        }
        try self.ops.append(self.arena, .{ .divider = .{ .frame = slot, .label = label } });
    }
};

fn formatNumber(arena: Allocator, value: model.Number) Allocator.Error![]const u8 {
    const whole = value.hundredths / 100;
    const frac = value.hundredths % 100;
    if (frac == 0) return arena.print("{d}", .{whole});
    if (frac % 10 == 0) return arena.print("{d}.{d}", .{ whole, frac / 10 });
    return arena.print("{d}.{d:0>2}", .{ whole, frac });
}

fn frameKindName(kind: model.FrameKind) []const u8 {
    return switch (kind) {
        .loop => "loop",
        .alt => "alt",
        .opt => "opt",
        .par, .par_over => "par",
        .critical => "critical",
        .@"break" => "break",
        .rect => "rect",
    };
}

// ---------------------------------------------------------------------------
// Phase 3: column positions

fn placeColumns(
    arena: Allocator,
    opts: Options,
    m: *const model.Model,
    cols: []Column,
    reqs: []const Req,
    box_titles: []const text.PreparedText,
) !void {
    const th = opts.theme;
    const count = cols.len;
    if (count == 0) return;
    const gaps = try arena.alloc(f32, if (count > 1) count - 1 else 0);
    for (0..gaps.len) |i| {
        gaps[i] = cols[i].box_w / 2 + cols[i + 1].box_w / 2 + th.actor_margin;
    }
    const box_extra = try arena.alloc(f32, m.boxes.len);
    for (m.boxes, 0..) |box, bi| {
        box_extra[bi] = 0;
        if (box.actor_ids.len != 1 or box_titles[bi].width <= 0) continue;
        const member: usize = box.actor_ids[0];
        box_extra[bi] = @max(0, box_titles[bi].width - cols[member].box_w) / 2;
    }
    // Adjacent boxes keep `box_pad` clearance plus any single-actor title
    // overhang, so box rectangles never overlap.
    for (0..gaps.len) |i| {
        const left_box: ?u32 = m.actors[i].box;
        const right_box: ?u32 = m.actors[i + 1].box;
        if (left_box != null and left_box == right_box) continue;
        var pad: f32 = 0;
        if (left_box) |bi| pad += box_pad + box_extra[bi];
        if (right_box) |bi| pad += box_pad + box_extra[bi];
        gaps[i] = @max(
            gaps[i],
            cols[i].box_w / 2 + cols[i + 1].box_w / 2 + th.actor_margin + pad,
        );
    }
    for (reqs) |req| {
        if (req.hi - req.lo != 1) continue;
        const gap_index: usize = req.lo;
        if (gap_index < gaps.len) gaps[gap_index] = @max(gaps[gap_index], req.need);
    }
    for (m.boxes, 0..) |box, bi| {
        if (box.actor_ids.len < 2 or box_titles[bi].width <= 0) continue;
        var lo: usize = math.maxInt(usize);
        var hi: usize = 0;
        for (box.actor_ids) |id| {
            lo = @min(lo, @as(usize, id));
            hi = @max(hi, @as(usize, id));
        }
        if (hi <= lo) continue;
        const need = box_titles[bi].width - (cols[lo].box_w + cols[hi].box_w) / 2;
        widenSpan(gaps, lo, hi, need);
    }
    for (reqs) |req| {
        if (req.hi - req.lo <= 1) continue;
        const lo: usize = req.lo;
        const hi: usize = req.hi;
        widenSpan(gaps, lo, hi, req.need);
    }
    cols[0].x = cols[0].box_w / 2;
    for (1..count) |i| cols[i].x = cols[i - 1].x + gaps[i - 1];
}

fn widenSpan(gaps: []f32, lo: usize, hi: usize, need: f32) void {
    if (hi <= lo or hi > gaps.len) return;
    var total: f32 = 0;
    for (lo..hi) |gap_index| total += gaps[gap_index];
    if (total >= need) return;
    const share = (need - total) / @as(f32, @floatFromInt(hi - lo));
    for (lo..hi) |gap_index| gaps[gap_index] += share;
}

// ---------------------------------------------------------------------------
// Bounds and layered canvas

const Bounds = struct {
    min_x: f32 = math.inf(f32),
    min_y: f32 = math.inf(f32),
    max_x: f32 = -math.inf(f32),
    max_y: f32 = -math.inf(f32),

    fn isEmpty(self: *const Bounds) bool {
        return self.min_x > self.max_x or self.min_y > self.max_y;
    }

    fn expandPoint(self: *Bounds, x: f32, y: f32) void {
        self.min_x = @min(self.min_x, x);
        self.min_y = @min(self.min_y, y);
        self.max_x = @max(self.max_x, x);
        self.max_y = @max(self.max_y, y);
    }

    fn expandRect(self: *Bounds, r: Rect) void {
        self.expandPoint(r.x, r.y);
        self.expandPoint(r.x + r.w, r.y + r.h);
    }

    fn expandText(
        self: *Bounds,
        pos: Point,
        width: f32,
        size: f32,
        anchor: TextAnchor,
    ) void {
        const x0: f32 = switch (anchor) {
            .start => pos.x,
            .middle => pos.x - width / 2,
            .end => pos.x - width,
        };
        self.expandPoint(x0, pos.y - size / 2);
        self.expandPoint(x0 + width, pos.y + size / 2);
    }
};

const Canvas = struct {
    arena: Allocator,
    bounds: Bounds = .{},
    boxes: std.ArrayList(Item) = .empty,
    frames: std.ArrayList(Item) = .empty,
    decor: std.ArrayList(Item) = .empty,
    lifelines: std.ArrayList(Item) = .empty,
    activations: std.ArrayList(Item) = .empty,
    mid: std.ArrayList(Item) = .empty,
    notes: std.ArrayList(Item) = .empty,
    labels: std.ArrayList(Item) = .empty,
    actors: std.ArrayList(Item) = .empty,
    title: std.ArrayList(Item) = .empty,

    fn addRect(
        self: *Canvas,
        list: *std.ArrayList(Item),
        rect: Rect,
        radius: f32,
        paint: Paint,
    ) !void {
        try list.append(self.arena, .{ .rect = .{
            .rect = rect,
            .radius = radius,
            .paint = paint,
        } });
        self.bounds.expandRect(rect);
    }

    fn addEllipse(
        self: *Canvas,
        list: *std.ArrayList(Item),
        rect: Rect,
        paint: Paint,
    ) !void {
        try list.append(self.arena, .{ .ellipse = .{ .rect = rect, .paint = paint } });
        self.bounds.expandRect(rect);
    }

    fn addLine(
        self: *Canvas,
        list: *std.ArrayList(Item),
        from: Point,
        to: Point,
        paint: Paint,
    ) !void {
        const ops = try self.arena.alloc(PathOp, 2);
        ops[0] = .{ .move_to = from };
        ops[1] = .{ .line_to = to };
        try list.append(self.arena, .{ .path = .{ .ops = ops, .paint = paint } });
        self.bounds.expandPoint(from.x, from.y);
        self.bounds.expandPoint(to.x, to.y);
    }

    fn addPolyline(
        self: *Canvas,
        list: *std.ArrayList(Item),
        points: []const Point,
        closed: bool,
        paint: Paint,
    ) !void {
        if (points.len == 0) return;
        const extra: usize = if (closed) 1 else 0;
        const ops = try self.arena.alloc(PathOp, points.len + extra);
        for (points, 0..) |point, i| {
            ops[i] = if (i == 0) .{ .move_to = point } else .{ .line_to = point };
            self.bounds.expandPoint(point.x, point.y);
        }
        if (closed) ops[points.len] = .close;
        try list.append(self.arena, .{ .path = .{ .ops = ops, .paint = paint } });
    }

    fn addText(
        self: *Canvas,
        list: *std.ArrayList(Item),
        pos: Point,
        bytes: []const u8,
        width: f32,
        size: f32,
        anchor: TextAnchor,
        weight: FontWeight,
        fill: Color,
    ) !void {
        if (bytes.len == 0) return;
        try list.append(self.arena, .{ .text = .{
            .pos = pos,
            .text = bytes,
            .size = size,
            .anchor = anchor,
            .baseline = .middle,
            .weight = weight,
            .color = fill,
        } });
        self.bounds.expandText(pos, width, size, anchor);
    }

    fn appendAll(self: *const Canvas, arena: Allocator) ![]Item {
        const lists = [_]*const std.ArrayList(Item){
            &self.boxes,
            &self.frames,
            &self.decor,
            &self.lifelines,
            &self.activations,
            &self.mid,
            &self.notes,
            &self.labels,
            &self.actors,
            &self.title,
        };
        var total: usize = 0;
        for (lists) |list| total += list.items.len;
        const items = try arena.alloc(Item, total);
        var offset: usize = 0;
        for (lists) |list| {
            for (list.items, 0..) |item, i| items[offset + i] = item;
            offset += list.items.len;
        }
        return items;
    }
};

// ---------------------------------------------------------------------------
// Arrows

const Head = enum { none, filled, open, cross, half_solid, half_stick };

const ArrowStyle = struct {
    dotted: bool = false,
    head: Head = .none,
    at_sender: bool = false,
    at_receiver: bool = false,
    bottom: bool = false,
};

fn arrowStyle(arrow: model.Arrow) ArrowStyle {
    const dotted = arrow.isDotted();
    return switch (arrow) {
        .solid, .dotted => .{ .dotted = dotted, .head = .filled, .at_receiver = true },
        .solid_open, .dotted_open => .{ .dotted = dotted, .head = .none, .at_receiver = true },
        .solid_cross, .dotted_cross => .{ .dotted = dotted, .head = .cross, .at_receiver = true },
        .solid_point, .dotted_point => .{ .dotted = dotted, .head = .open, .at_receiver = true },
        .bidir_solid, .bidir_dotted => .{
            .dotted = dotted,
            .head = .filled,
            .at_sender = true,
            .at_receiver = true,
        },
        .solid_top,
        .solid_bottom,
        .solid_top_dotted,
        .solid_bottom_dotted,
        .solid_top_reverse,
        .solid_bottom_reverse,
        .solid_top_reverse_dotted,
        .solid_bottom_reverse_dotted,
        => .{
            .dotted = dotted,
            .head = .half_solid,
            .at_sender = arrow.isReverse(),
            .at_receiver = !arrow.isReverse(),
            .bottom = arrow.lineType() % 2 == 0,
        },
        .stick_top,
        .stick_bottom,
        .stick_top_dotted,
        .stick_bottom_dotted,
        .stick_top_reverse,
        .stick_bottom_reverse,
        .stick_top_reverse_dotted,
        .stick_bottom_reverse_dotted,
        => .{
            .dotted = dotted,
            .head = .half_stick,
            .at_sender = arrow.isReverse(),
            .at_receiver = !arrow.isReverse(),
            .bottom = arrow.lineType() % 2 == 0,
        },
    };
}

fn headTrim(head: Head) f32 {
    return switch (head) {
        .filled => arrow_len - 1,
        .cross => 4,
        .none, .open, .half_solid, .half_stick => 0,
    };
}

fn leftEdgeX(x: f32, depth: u32) f32 {
    return if (depth > 0) x - act_w / 2 else x;
}

fn rightEdgeX(x: f32, depth: u32) f32 {
    if (depth == 0) return x;
    return x + act_w / 2 + @as(f32, @floatFromInt(depth - 1)) * act_step;
}

fn placeholderItem() Item {
    return .{ .rect = .{ .rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 }, .radius = 0 } };
}

// ---------------------------------------------------------------------------
// Phase 4: vertical walk and item emission

const ActivationOpen = struct {
    y: f32,
    slot: u32,
};

const ActivationOut = struct {
    actor: model.ActorId,
    top: f32,
    bottom: f32,
    depth: u32,
};

const Walker = struct {
    arena: Allocator,
    opts: Options,
    th: Theme,
    m: *const model.Model,
    cols: []Column,
    ops: []const Op,
    frames: []FrameMeta,
    box_titles: []const text.PreparedText,
    canvas: Canvas,
    row_h: f32,
    head_bottom: f32,
    top_row_y: f32 = 0,
    bottom_row_y: f32 = 0,
    cursor: f32,
    anchor_y: f32,
    content_bottom: f32,
    frame_stack: std.ArrayList(u32) = .empty,
    activations: std.ArrayList(ActivationOut) = .empty,
    act_stacks: []std.ArrayList(ActivationOpen),

    fn init(
        arena: Allocator,
        opts: Options,
        m: *const model.Model,
        cols: []Column,
        ops: []const Op,
        frames: []FrameMeta,
        box_titles: []const text.PreparedText,
        row_h: f32,
    ) !Walker {
        const has_top = hasTopBox(m);
        const head_bottom: f32 = if (has_top) row_h else 0;
        const act_stacks = try arena.alloc(std.ArrayList(ActivationOpen), m.actors.len);
        for (act_stacks) |*stack| stack.* = .empty;
        return .{
            .arena = arena,
            .opts = opts,
            .th = opts.theme,
            .m = m,
            .cols = cols,
            .ops = ops,
            .frames = frames,
            .box_titles = box_titles,
            .canvas = .{ .arena = arena },
            .row_h = row_h,
            .head_bottom = head_bottom,
            .cursor = head_bottom + msg_row,
            .anchor_y = head_bottom + 12,
            .content_bottom = head_bottom,
            .act_stacks = act_stacks,
        };
    }

    fn run(self: *Walker) !void {
        for (self.ops) |*op| try self.runOp(op);
        self.finishStatements();
        try self.emitActivations();
        try self.emitLifelines();
        try self.emitActorBoxes();
        try self.emitGroupBoxes();
    }

    fn runOp(self: *Walker, op: *const Op) !void {
        switch (op.*) {
            .message => |msg| try self.walkMessage(&msg),
            .note => |note| try self.walkNote(&note),
            .activate => |actor| try self.startActivation(actor, self.anchor_y),
            .deactivate => |actor| self.endActivation(actor, self.anchor_y),
            .frame_open => |slot| try self.openFrame(slot),
            .frame_close => |slot| try self.closeFrame(slot),
            .divider => |div| try self.walkDivider(div.frame, div.label),
        }
    }

    // -- messages ----------------------------------------------------------

    fn walkMessage(self: *Walker, msg: *const MessageOp) !void {
        if (msg.from == msg.to) return self.walkSelfMessage(msg);
        self.alignMessageCursor(msg.label.height);
        const line_y = self.cursor;
        const from_col = self.cols[msg.from];
        const to_col = self.cols[msg.to];
        const dir: f32 = if (to_col.x > from_col.x) 1 else -1;
        const style = arrowStyle(msg.arrow);
        const from_depth: u32 = @intCast(self.act_stacks[msg.from].items.len);
        const to_depth: u32 = @intCast(self.act_stacks[msg.to].items.len);
        const activate_extra: u32 = if (msg.central == .none and msg.activate) 1 else 0;
        var sender_x = if (dir > 0)
            rightEdgeX(from_col.x, from_depth)
        else
            leftEdgeX(from_col.x, from_depth);
        var receiver_x = if (dir > 0)
            leftEdgeX(to_col.x, to_depth + activate_extra)
        else
            rightEdgeX(to_col.x, to_depth + activate_extra);
        const label_cx = (sender_x + receiver_x) / 2;
        const circle_from = msg.central.hasSenderCircle();
        const circle_to = msg.central.hasReceiverCircle();
        if (circle_from) sender_x = from_col.x + dir * central_r;
        if (circle_to) receiver_x = to_col.x - dir * central_r;
        var badge_cx: f32 = 0;
        try self.placeBadge(
            msg,
            style,
            circle_from,
            circle_to,
            dir,
            &sender_x,
            &receiver_x,
            &badge_cx,
        );
        try self.emitMessageLine(sender_x, receiver_x, line_y, style);
        try self.emitCentralCircles(msg, line_y, circle_from, circle_to);
        const label_cy = line_y - label_gap - msg.label.height / 2;
        if (msg.label.width > 0) try self.emitMessageLabel(label_cx, label_cy, msg.label);
        if (msg.shown and msg.number_text != null) {
            try self.emitBadge(badge_cx, line_y, msg.badge_w, msg.number_text.?);
        }
        var min_x = @min(from_col.x, to_col.x) - 4;
        var max_x = @max(from_col.x, to_col.x) + 4;
        if (msg.label.width > 0) {
            min_x = @min(min_x, label_cx - msg.label.width / 2);
            max_x = @max(max_x, label_cx + msg.label.width / 2);
        }
        if (msg.shown) {
            min_x = @min(min_x, badge_cx - msg.badge_w / 2);
            max_x = @max(max_x, badge_cx + msg.badge_w / 2);
        }
        var advance: f32 = @max(msg_row, msg.label.height + 20);
        var bottom: f32 = line_y + 10;
        try self.applyEvents(msg, line_y, &advance, &bottom, &min_x, &max_x);
        self.cursor = line_y + advance;
        self.anchor_y = line_y;
        self.content_bottom = @max(self.content_bottom, bottom);
        self.touchFrame(min_x, max_x, bottom);
        try self.applyShorthand(msg, line_y);
    }

    /// Inside a frame, a tall message label must stay below the header.
    fn alignMessageCursor(self: *Walker, label_height: f32) void {
        if (self.frame_stack.items.len == 0) return;
        const slot = self.frame_stack.items[self.frame_stack.items.len - 1];
        const frame = &self.frames[slot];
        const min_line = frame.top + frame.header_h + label_gap + label_height + 4;
        self.cursor = @max(self.cursor, min_line);
    }

    fn placeBadge(
        self: *Walker,
        msg: *const MessageOp,
        style: ArrowStyle,
        circle_from: bool,
        circle_to: bool,
        dir: f32,
        sender_x: *f32,
        receiver_x: *f32,
        badge_cx: *f32,
    ) !void {
        _ = self;
        if (!msg.shown or msg.badge_w <= 0) return;
        const tail_at_receiver = style.at_sender and !style.at_receiver;
        if (tail_at_receiver) {
            badge_cx.* = if (circle_to)
                receiver_x.* - dir * (msg.badge_w / 2 + 2)
            else
                receiver_x.*;
            receiver_x.* = badge_cx.* - dir * msg.badge_w / 2;
        } else {
            badge_cx.* = if (circle_from) sender_x.* + dir * (msg.badge_w / 2 + 2) else sender_x.*;
            sender_x.* = badge_cx.* + dir * msg.badge_w / 2;
        }
    }

    fn emitMessageLine(
        self: *Walker,
        x0: f32,
        x1: f32,
        y: f32,
        style: ArrowStyle,
    ) !void {
        const paint: Paint = .{
            .stroke = self.th.line_color,
            .stroke_width = 1.5,
            .dash = if (style.dotted) message_dash else &.{},
            .line_cap = .round,
            .line_join = .round,
        };
        const dir: f32 = if (x1 >= x0) 1 else -1;
        const trim = headTrim(style.head);
        const line_x0 = x0 + (if (style.head != .none and style.at_sender) dir * trim else 0);
        const line_x1 = x1 - (if (style.head != .none and style.at_receiver) dir * trim else 0);
        if (line_x1 != line_x0) {
            try self.canvas.addLine(
                &self.canvas.mid,
                .{ .x = line_x0, .y = y },
                .{ .x = line_x1, .y = y },
                paint,
            );
        }
        if (style.at_receiver) try self.emitHead(style, x1, y, dir);
        if (style.at_sender) try self.emitHead(style, x0, y, -dir);
    }

    fn emitHead(self: *Walker, style: ArrowStyle, x: f32, y: f32, dir: f32) !void {
        const line_color = self.th.line_color;
        const stroke_paint: Paint = .{
            .stroke = line_color,
            .stroke_width = 1.8,
            .line_cap = .round,
            .line_join = .round,
        };
        const fill_paint: Paint = .{ .fill = line_color };
        switch (style.head) {
            .none => {},
            .filled => {
                const bx = x - dir * arrow_len;
                try self.canvas.addPolyline(&self.canvas.mid, &.{
                    .{ .x = x, .y = y },
                    .{ .x = bx, .y = y - arrow_half },
                    .{ .x = bx, .y = y + arrow_half },
                }, true, fill_paint);
            },
            .cross => {
                const cx = x - dir * 4;
                try self.canvas.addLine(
                    &self.canvas.mid,
                    .{ .x = cx - 5, .y = y - 5 },
                    .{ .x = cx + 5, .y = y + 5 },
                    stroke_paint,
                );
                try self.canvas.addLine(
                    &self.canvas.mid,
                    .{ .x = cx + 5, .y = y - 5 },
                    .{ .x = cx - 5, .y = y + 5 },
                    stroke_paint,
                );
            },
            .open => {
                const bx = x - dir * arrow_len;
                try self.canvas.addPolyline(&self.canvas.mid, &.{
                    .{ .x = bx, .y = y - arrow_half },
                    .{ .x = x, .y = y },
                    .{ .x = bx, .y = y + arrow_half },
                }, false, stroke_paint);
            },
            .half_solid => {
                const side: f32 = if (style.bottom) 1 else -1;
                const up = side * dir;
                const bx = x - dir * arrow_len;
                try self.canvas.addPolyline(&self.canvas.mid, &.{
                    .{ .x = x, .y = y },
                    .{ .x = bx, .y = y + up * head_half },
                    .{ .x = bx, .y = y },
                }, true, fill_paint);
            },
            .half_stick => {
                const side: f32 = if (style.bottom) 1 else -1;
                const up = side * dir;
                const bx = x - dir * arrow_len;
                try self.canvas.addLine(
                    &self.canvas.mid,
                    .{ .x = x, .y = y },
                    .{ .x = bx, .y = y + up * 5 },
                    stroke_paint,
                );
            },
        }
    }

    fn emitCentralCircles(
        self: *Walker,
        msg: *const MessageOp,
        line_y: f32,
        circle_from: bool,
        circle_to: bool,
    ) !void {
        if (circle_from) try self.emitCircle(self.cols[msg.from].x, line_y);
        if (circle_to) try self.emitCircle(self.cols[msg.to].x, line_y);
    }

    fn emitCircle(self: *Walker, cx: f32, cy: f32) !void {
        try self.canvas.addEllipse(&self.canvas.mid, .{
            .x = cx - central_r,
            .y = cy - central_r,
            .w = 2 * central_r,
            .h = 2 * central_r,
        }, .{ .fill = self.th.line_color });
    }

    fn applyEvents(
        self: *Walker,
        msg: *const MessageOp,
        line_y: f32,
        advance: *f32,
        bottom: *f32,
        min_x: *f32,
        max_x: *f32,
    ) !void {
        if (msg.created_actor) |actor| {
            const ccol = self.cols[actor];
            const box_y = line_y + 6;
            self.cols[actor].create_y = box_y;
            min_x.* = @min(min_x.*, ccol.x - ccol.box_w / 2);
            max_x.* = @max(max_x.*, ccol.x + ccol.box_w / 2);
            bottom.* = @max(bottom.*, box_y + self.row_h);
            advance.* = @max(advance.*, 6 + self.row_h + 16);
        }
        if (msg.destroy_actor) |actor| {
            const cx = self.cols[actor].x;
            const destroy_y = line_y + destroy_offset;
            self.cols[actor].destroy_y = destroy_y;
            try self.emitDestroyX(cx, destroy_y);
            min_x.* = @min(min_x.*, cx - destroy_half);
            max_x.* = @max(max_x.*, cx + destroy_half);
            bottom.* = @max(bottom.*, destroy_y + destroy_half);
            advance.* = @max(advance.*, destroy_offset + destroy_half + 24);
        }
    }

    fn applyShorthand(self: *Walker, msg: *const MessageOp, line_y: f32) !void {
        if (msg.central != .none) return;
        if (msg.activate) try self.startActivation(msg.to, line_y);
        if (msg.deactivate) self.endActivation(msg.from, line_y);
    }

    fn walkSelfMessage(self: *Walker, msg: *const MessageOp) !void {
        const col = self.cols[msg.from];
        const line_y = self.cursor;
        const top = line_y;
        const bottom = line_y + self_h;
        const style = arrowStyle(msg.arrow);
        const depth: u32 = @intCast(self.act_stacks[msg.from].items.len);
        const extra: u32 = if (msg.central == .none and msg.activate) 1 else 0;
        const circle_from = msg.central.hasSenderCircle();
        const circle_to = msg.central.hasReceiverCircle();
        var x0 = if (circle_from) col.x + central_r else rightEdgeX(col.x, depth);
        var x1 = if (circle_to) col.x + central_r else rightEdgeX(col.x, depth + extra);
        const tail_at_receiver = style.at_sender and !style.at_receiver;
        var badge_cx: f32 = 0;
        var badge_cy: f32 = top;
        var badge_on = false;
        if (msg.shown and msg.badge_w > 0) {
            badge_on = true;
            if (tail_at_receiver) {
                badge_cx = x1;
                badge_cy = bottom;
                x1 += msg.badge_w / 2;
            } else {
                badge_cx = x0;
                badge_cy = top;
                x0 += msg.badge_w / 2;
            }
        }
        const out_x = @max(x0, x1) + self_w;
        const trim = headTrim(style.head);
        const start_x = x0 + (if (style.at_sender) trim else 0);
        const end_x = x1 + (if (style.at_receiver) trim else 0);
        const line_paint: Paint = .{
            .stroke = self.th.line_color,
            .stroke_width = 1.5,
            .dash = if (style.dotted) message_dash else &.{},
            .line_cap = .round,
            .line_join = .round,
        };
        try self.canvas.addPolyline(&self.canvas.mid, &.{
            .{ .x = start_x, .y = top },
            .{ .x = out_x, .y = top },
            .{ .x = out_x, .y = bottom },
            .{ .x = end_x, .y = bottom },
        }, false, line_paint);
        if (style.at_receiver) try self.emitHead(style, x1, bottom, -1);
        if (style.at_sender) try self.emitHead(style, x0, top, -1);
        if (circle_from) try self.emitCircle(col.x, top);
        if (circle_to) try self.emitCircle(col.x, bottom);
        if (badge_on and msg.number_text != null) {
            try self.emitBadge(badge_cx, badge_cy, msg.badge_w, msg.number_text.?);
        }
        const label_cy = top + self_h / 2;
        const label_cx = out_x + 8 + msg.label.width / 2;
        if (msg.label.width > 0) try self.emitMessageLabel(label_cx, label_cy, msg.label);
        var min_x = col.x - 4;
        var max_x = out_x + 4;
        if (msg.label.width > 0) {
            max_x = @max(max_x, label_cx + msg.label.width / 2);
        }
        if (badge_on) {
            min_x = @min(min_x, badge_cx - msg.badge_w / 2);
            max_x = @max(max_x, badge_cx + msg.badge_w / 2);
        }
        const label_bottom = if (msg.label.width > 0) label_cy + msg.label.height / 2 else top;
        const extent_bottom: f32 = @max(bottom, label_bottom);
        var advance: f32 = @max(msg_row, extent_bottom - line_y + 40);
        var frame_bottom: f32 = extent_bottom + 6;
        try self.applyEvents(msg, line_y, &advance, &frame_bottom, &min_x, &max_x);
        self.cursor = line_y + advance;
        self.anchor_y = line_y;
        self.content_bottom = @max(self.content_bottom, frame_bottom);
        self.touchFrame(min_x, max_x, frame_bottom);
        try self.applyShorthand(msg, line_y);
    }

    fn emitDestroyX(self: *Walker, cx: f32, cy: f32) !void {
        const paint: Paint = .{
            .stroke = self.th.line_color,
            .stroke_width = 1.5,
            .line_cap = .round,
        };
        try self.canvas.addLine(
            &self.canvas.mid,
            .{ .x = cx - destroy_half, .y = cy - destroy_half },
            .{ .x = cx + destroy_half, .y = cy + destroy_half },
            paint,
        );
        try self.canvas.addLine(
            &self.canvas.mid,
            .{ .x = cx + destroy_half, .y = cy - destroy_half },
            .{ .x = cx - destroy_half, .y = cy + destroy_half },
            paint,
        );
    }

    fn emitMessageLabel(
        self: *Walker,
        cx: f32,
        cy: f32,
        label: text.PreparedText,
    ) !void {
        if (label.width <= 0 or label.lines.len == 0) return;
        const lx = cx - label.width / 2;
        if (self.crossesLifeline(lx, lx + label.width)) {
            const plate: Rect = .{
                .x = lx - 3,
                .y = cy - label.height / 2 + 2,
                .w = label.width + 6,
                .h = label.height - 4,
            };
            try self.canvas.addRect(
                &self.canvas.labels,
                plate,
                3,
                .{ .fill = self.th.label_background },
            );
        }
        try self.emitTextLines(
            &self.canvas.labels,
            cx,
            cy,
            label,
            .middle,
            .normal,
            self.th.text_color,
        );
    }

    fn crossesLifeline(self: *const Walker, left: f32, right: f32) bool {
        for (self.cols) |col| {
            if (col.x > left and col.x < right) return true;
        }
        return false;
    }

    fn emitBadge(
        self: *Walker,
        cx: f32,
        cy: f32,
        width: f32,
        bytes: []const u8,
    ) !void {
        const rect: Rect = .{
            .x = cx - width / 2,
            .y = cy - badge_h / 2,
            .w = width,
            .h = badge_h,
        };
        try self.canvas.addRect(
            &self.canvas.labels,
            rect,
            badge_h / 2,
            .{ .fill = self.th.line_color },
        );
        const text_w = self.opts.measurer.width(bytes, badge_text_size, .{});
        try self.canvas.addText(
            &self.canvas.labels,
            .{ .x = cx, .y = cy },
            bytes,
            text_w,
            badge_text_size,
            .middle,
            .normal,
            self.th.sequence_number_color,
        );
    }

    // -- notes -------------------------------------------------------------

    fn walkNote(self: *Walker, note: *const NoteOp) !void {
        const from = self.cols[note.from];
        const to = self.cols[note.to];
        const w = note.label.width + 2 * note_pad_x;
        const h = note.label.height + 2 * note_pad_y;
        const top = self.cursor - 24;
        const from_depth: u32 = @intCast(self.act_stacks[note.from].items.len);
        var rect: Rect = .{ .x = 0, .y = top, .w = w, .h = h };
        switch (note.placement) {
            .left_of => rect.x = leftEdgeX(from.x, from_depth) - self.th.note_margin - w,
            .right_of => rect.x = rightEdgeX(from.x, from_depth) + self.th.note_margin,
            .over => {
                if (note.from == note.to) {
                    rect.x = from.x - w / 2;
                } else {
                    const lo = @min(from.x, to.x) - note_over;
                    const hi = @max(from.x, to.x) + note_over;
                    rect.w = @max(w, hi - lo);
                    rect.x = (lo + hi - rect.w) / 2;
                }
            },
        }
        try self.canvas.addRect(&self.canvas.notes, rect, 3, .{
            .fill = self.th.note_bkg,
            .stroke = self.th.note_border,
            .stroke_width = 1,
        });
        const cy = rect.y + rect.h / 2;
        try self.emitTextLines(
            &self.canvas.notes,
            rect.x + rect.w / 2,
            cy,
            note.label,
            .middle,
            .normal,
            self.th.actor_text,
        );
        const bottom = rect.y + rect.h;
        self.cursor = bottom + 20;
        self.anchor_y = bottom;
        self.content_bottom = @max(self.content_bottom, bottom);
        self.touchFrame(rect.x, rect.x + rect.w, bottom);
    }

    // -- frames ------------------------------------------------------------

    fn openFrame(self: *Walker, slot: u32) !void {
        const frame = &self.frames[slot];
        const header_h: f32 = if (frame.kind == .rect)
            8
        else
            @max(tab_h, frame.label.height) + frame_header_gap;
        const top = self.cursor - 16;
        frame.top = top;
        frame.header_h = header_h;
        frame.bottom = top;
        frame.content_bottom = top + header_h;
        frame.x_min = math.inf(f32);
        frame.x_max = -math.inf(f32);
        frame.bg_slot = @intCast(self.canvas.frames.items.len);
        try self.canvas.frames.append(self.arena, placeholderItem());
        try self.frame_stack.append(self.arena, slot);
        self.cursor = top + header_h + 38;
        self.anchor_y = top + header_h;
    }

    fn closeFrame(self: *Walker, slot: u32) !void {
        _ = self.frame_stack.pop();
        const frame = &self.frames[slot];
        var left: f32 = 0;
        var right: f32 = 0;
        if (frame.x_min <= frame.x_max) {
            left = frame.x_min - frame_pad_x;
            right = frame.x_max + frame_pad_x;
        } else if (self.cols.len > 0) {
            left = self.cols[0].x - 25;
            right = self.cols[self.cols.len - 1].x + 25;
        } else {
            left = 0;
            right = 120;
        }
        if (frame.kind != .rect) {
            if (frame.label.width > 0 or frame.tab_w > 0) {
                right = @max(right, left + frame.tab_w + 8 + frame.label.width + 10);
            }
            if (frame.divider_label_w > 0) {
                right = @max(right, left + 12 + frame.divider_label_w + 8);
            }
        }
        right = @max(right, left + 60);
        const bottom = @max(
            frame.top + frame.header_h + 12,
            frame.content_bottom + frame_pad_bottom,
        );
        frame.left = left;
        frame.right = right;
        frame.bottom = bottom;
        const rect: Rect = .{
            .x = left,
            .y = frame.top,
            .w = right - left,
            .h = bottom - frame.top,
        };
        try self.emitFrameRect(frame, rect);
        if (frame.kind != .rect) try self.emitFrameDecor(frame);
        self.content_bottom = @max(self.content_bottom, bottom);
        self.cursor = bottom + 44;
        self.anchor_y = bottom;
        self.touchFrame(left, right, bottom);
    }

    fn emitFrameRect(self: *Walker, frame: *const FrameMeta, rect: Rect) !void {
        var paint: Paint = .{};
        if (frame.kind == .rect) {
            var fill = if (frame.color) |color_text|
                color.parse(color_text) orelse self.th.alt_background
            else
                self.th.alt_background;
            fill.a = 0.35;
            paint.fill = fill;
        } else {
            paint.stroke = self.th.actor_line;
            paint.stroke_width = 1.5;
            paint.dash = frame_dash;
        }
        const item: Item = .{ .rect = .{ .rect = rect, .radius = frame_radius, .paint = paint } };
        self.canvas.frames.items[frame.bg_slot] = item;
        self.canvas.bounds.expandRect(rect);
    }

    fn emitFrameDecor(self: *Walker, frame: *const FrameMeta) !void {
        const top = frame.top;
        const left = frame.left;
        const tab_points = [_]Point{
            .{ .x = left, .y = top },
            .{ .x = left + frame.tab_w, .y = top },
            .{ .x = left + frame.tab_w, .y = top + tab_h - 7 },
            .{ .x = left + frame.tab_w - tab_chamfer, .y = top + tab_h },
            .{ .x = left, .y = top + tab_h },
        };
        try self.canvas.addPolyline(&self.canvas.decor, &tab_points, true, .{
            .fill = self.th.actor_bkg,
            .stroke = self.th.actor_line,
            .stroke_width = 1,
        });
        const kind_name = frameKindName(frame.kind);
        const kind_w = self.opts.measurer.width(kind_name, tab_kind_size, .{ .bold = true });
        try self.canvas.addText(
            &self.canvas.decor,
            .{ .x = left + frame.tab_w / 2, .y = top + tab_h / 2 },
            kind_name,
            kind_w,
            tab_kind_size,
            .middle,
            .bold,
            self.th.actor_text,
        );
        if (frame.label.width > 0) {
            const label_x = left + frame.tab_w + 8;
            const cy = top + @max(tab_h, frame.label.height) / 2;
            try self.emitTextLines(
                &self.canvas.decor,
                label_x,
                cy,
                frame.label,
                .start,
                .normal,
                self.th.text_color,
            );
        }
        const line_paint: Paint = .{
            .stroke = self.th.actor_line,
            .stroke_width = 1.5,
            .dash = divider_dash,
        };
        for (frame.dividers.items) |div| {
            try self.canvas.addLine(
                &self.canvas.decor,
                .{ .x = left, .y = div.line_y },
                .{ .x = frame.right, .y = div.line_y },
                line_paint,
            );
            if (div.label.width > 0) {
                const cy = div.line_y + 2 + div.label.height / 2;
                try self.emitTextLines(
                    &self.canvas.decor,
                    left + 12,
                    cy,
                    div.label,
                    .start,
                    .normal,
                    self.th.text_color,
                );
            }
        }
    }

    fn walkDivider(self: *Walker, slot: u32, label: text.PreparedText) !void {
        const frame = &self.frames[slot];
        const line_y = self.cursor - 16;
        try frame.dividers.append(self.arena, .{ .label = label, .line_y = line_y });
        frame.divider_label_w = @max(frame.divider_label_w, label.width);
        const label_bottom: f32 = if (label.height > 0)
            @max(line_y + 6, line_y + 2 + label.height)
        else
            line_y + 6;
        frame.content_bottom = @max(frame.content_bottom, label_bottom);
        self.content_bottom = @max(self.content_bottom, label_bottom);
        self.cursor = line_y + 54 + label.height / 2;
        self.anchor_y = line_y;
    }

    // -- activations -------------------------------------------------------

    fn startActivation(self: *Walker, actor: model.ActorId, y: f32) !void {
        const stack = &self.act_stacks[actor];
        const depth: u32 = @intCast(stack.items.len);
        const slot: u32 = @intCast(self.activations.items.len);
        try self.activations.append(self.arena, .{
            .actor = actor,
            .top = y,
            .bottom = y,
            .depth = depth,
        });
        try stack.append(self.arena, .{ .y = y, .slot = slot });
    }

    fn endActivation(self: *Walker, actor: model.ActorId, y: f32) void {
        const stack = &self.act_stacks[actor];
        const open = stack.pop() orelse return;
        const entry = &self.activations.items[open.slot];
        entry.bottom = @max(y, entry.top + act_min_h);
    }

    fn emitActivations(self: *Walker) !void {
        for (self.activations.items) |act| {
            const col = self.cols[act.actor];
            const x = col.x - act_w / 2 + @as(f32, @floatFromInt(act.depth)) * act_step;
            const height = @max(act.bottom - act.top, act_min_h);
            const rect: Rect = .{ .x = x, .y = act.top, .w = act_w, .h = height };
            try self.canvas.addRect(&self.canvas.activations, rect, 2, .{
                .fill = self.th.activation_bkg,
                .stroke = self.th.activation_border,
                .stroke_width = 1,
            });
        }
    }

    // -- bottom row, lifelines, actor boxes, group boxes -------------------

    fn finishStatements(self: *Walker) void {
        self.bottom_row_y = self.content_bottom + 24;
        for (self.cols, 0..) |col, i| {
            const close_y: f32 = if (col.destroy_y) |dy| dy else self.bottom_row_y;
            while (self.act_stacks[i].items.len > 0) {
                self.endActivation(@intCast(i), close_y);
            }
        }
    }

    fn emitLifelines(self: *Walker) !void {
        const paint: Paint = .{ .stroke = self.th.actor_line, .stroke_width = 1 };
        for (self.cols) |col| {
            const actor = self.m.actor(col.actor_id);
            const start: f32 = if (actor.created)
                (if (col.create_y) |y| y + self.row_h else self.head_bottom)
            else
                self.head_bottom;
            const end: f32 = if (actor.destroyed)
                (col.destroy_y orelse self.bottom_row_y)
            else
                self.bottom_row_y;
            if (end > start) {
                try self.canvas.addLine(
                    &self.canvas.lifelines,
                    .{ .x = col.x, .y = start },
                    .{ .x = col.x, .y = end },
                    paint,
                );
            }
        }
    }

    fn emitActorBoxes(self: *Walker) !void {
        for (self.cols) |col| {
            const actor = self.m.actor(col.actor_id);
            if (!actor.destroyed) try self.emitActorBox(col.actor_id, self.bottom_row_y);
        }
        for (self.cols) |col| {
            if (col.create_y) |y| try self.emitActorBox(col.actor_id, y);
        }
        for (self.cols) |col| {
            const actor = self.m.actor(col.actor_id);
            if (!actor.created) try self.emitActorBox(col.actor_id, self.top_row_y);
        }
    }

    fn emitActorBox(self: *Walker, actor_id: model.ActorId, top_y: f32) !void {
        const col = self.cols[actor_id];
        const actor = self.m.actor(actor_id);
        const rect: Rect = .{
            .x = col.x - col.box_w / 2,
            .y = top_y,
            .w = col.box_w,
            .h = self.row_h,
        };
        try self.canvas.addRect(&self.canvas.actors, rect, box_radius, .{
            .fill = self.th.actor_bkg,
            .stroke = self.th.actor_border,
            .stroke_width = self.th.stroke_width,
        });
        var label_cy = top_y + self.row_h / 2;
        if (actor.kind != .participant) {
            try self.emitGlyph(actor.kind, col.x, top_y);
            label_cy = top_y + glyph_band + (self.row_h - glyph_band) / 2;
        }
        try self.emitTextLines(
            &self.canvas.actors,
            col.x,
            label_cy,
            col.label,
            .middle,
            .normal,
            self.th.actor_text,
        );
    }

    fn emitGlyph(self: *Walker, kind: model.ActorKind, cx: f32, top_y: f32) !void {
        const line_paint: Paint = .{
            .stroke = self.th.actor_line,
            .stroke_width = 1.2,
            .line_cap = .round,
            .line_join = .round,
        };
        const shape_paint: Paint = .{
            .fill = self.th.actor_bkg,
            .stroke = self.th.actor_line,
            .stroke_width = 1.2,
        };
        switch (kind) {
            .participant => {},
            .actor => try self.emitActorGlyph(cx, top_y, line_paint, shape_paint),
            .database => try self.emitDatabaseGlyph(cx, top_y, line_paint, shape_paint),
            .boundary => try self.emitBoundaryGlyph(cx, top_y, line_paint, shape_paint),
            .control => try self.emitControlGlyph(cx, top_y, line_paint, shape_paint),
            .entity => try self.emitEntityGlyph(cx, top_y, line_paint, shape_paint),
            .collections => try self.emitCollectionsGlyph(cx, top_y, line_paint),
            .queue => try self.emitQueueGlyph(cx, top_y, line_paint),
        }
    }

    fn actorLine(
        self: *Walker,
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        paint: Paint,
    ) !void {
        try self.canvas.addLine(
            &self.canvas.actors,
            .{ .x = x0, .y = y0 },
            .{ .x = x1, .y = y1 },
            paint,
        );
    }

    fn emitActorGlyph(
        self: *Walker,
        cx: f32,
        top: f32,
        line: Paint,
        shape: Paint,
    ) !void {
        try self.canvas.addEllipse(&self.canvas.actors, .{
            .x = cx - 4,
            .y = top + 5,
            .w = 8,
            .h = 8,
        }, shape);
        try self.actorLine(cx, top + 13, cx, top + 21, line);
        try self.actorLine(cx - 7, top + 16, cx + 7, top + 16, line);
        try self.actorLine(cx, top + 21, cx - 5, top + 28, line);
        try self.actorLine(cx, top + 21, cx + 5, top + 28, line);
    }

    fn emitDatabaseGlyph(
        self: *Walker,
        cx: f32,
        top: f32,
        line: Paint,
        shape: Paint,
    ) !void {
        try self.canvas.addEllipse(&self.canvas.actors, .{
            .x = cx - 12,
            .y = top + 20,
            .w = 24,
            .h = 8,
        }, shape);
        try self.canvas.addEllipse(&self.canvas.actors, .{
            .x = cx - 12,
            .y = top + 5,
            .w = 24,
            .h = 8,
        }, shape);
        try self.actorLine(cx - 12, top + 9, cx - 12, top + 24, line);
        try self.actorLine(cx + 12, top + 9, cx + 12, top + 24, line);
    }

    fn emitBoundaryGlyph(
        self: *Walker,
        cx: f32,
        top: f32,
        line: Paint,
        shape: Paint,
    ) !void {
        try self.actorLine(cx - 14, top + 6, cx - 14, top + 26, line);
        try self.actorLine(cx - 14, top + 16, cx - 6, top + 16, line);
        try self.canvas.addEllipse(&self.canvas.actors, .{
            .x = cx - 5,
            .y = top + 8,
            .w = 16,
            .h = 16,
        }, shape);
    }

    fn emitControlGlyph(
        self: *Walker,
        cx: f32,
        top: f32,
        line: Paint,
        shape: Paint,
    ) !void {
        try self.canvas.addEllipse(&self.canvas.actors, .{
            .x = cx - 9,
            .y = top + 7,
            .w = 18,
            .h = 18,
        }, shape);
        try self.canvas.addPolyline(&self.canvas.actors, &.{
            .{ .x = cx + 5, .y = top + 4 },
            .{ .x = cx - 1, .y = top + 9 },
            .{ .x = cx + 5, .y = top + 14 },
        }, false, line);
    }

    fn emitEntityGlyph(
        self: *Walker,
        cx: f32,
        top: f32,
        line: Paint,
        shape: Paint,
    ) !void {
        try self.canvas.addEllipse(&self.canvas.actors, .{
            .x = cx - 8,
            .y = top + 6,
            .w = 16,
            .h = 16,
        }, shape);
        try self.actorLine(cx - 9, top + 26, cx + 9, top + 26, line);
    }

    fn emitCollectionsGlyph(
        self: *Walker,
        cx: f32,
        top: f32,
        line: Paint,
    ) !void {
        try self.canvas.addRect(&self.canvas.actors, .{
            .x = cx - 12,
            .y = top + 6,
            .w = 22,
            .h = 16,
        }, 2, line);
        var front = line;
        front.fill = self.th.actor_bkg;
        try self.canvas.addRect(&self.canvas.actors, .{
            .x = cx - 7,
            .y = top + 11,
            .w = 22,
            .h = 16,
        }, 2, front);
    }

    fn emitQueueGlyph(self: *Walker, cx: f32, top: f32, line: Paint) !void {
        try self.canvas.addRect(&self.canvas.actors, .{
            .x = cx - 14,
            .y = top + 8,
            .w = 28,
            .h = 16,
        }, 8, line);
        try self.actorLine(cx + 9, top + 8, cx + 9, top + 24, line);
    }

    fn emitGroupBoxes(self: *Walker) !void {
        if (self.cols.len == 0) return;
        const bottom_extent = self.bottom_row_y +
            (if (hasBottomBox(self.m)) self.row_h else 0);
        for (self.m.boxes, 0..) |box, bi| {
            if (box.actor_ids.len == 0) continue;
            var lo: usize = math.maxInt(usize);
            var hi: usize = 0;
            for (box.actor_ids) |id| {
                lo = @min(lo, @as(usize, id));
                hi = @max(hi, @as(usize, id));
            }
            const title = self.box_titles[bi];
            var x0 = self.cols[lo].x - self.cols[lo].box_w / 2 - box_pad;
            var x1 = self.cols[hi].x + self.cols[hi].box_w / 2 + box_pad;
            const min_w = title.width + 2 * box_pad;
            if (x1 - x0 < min_w) {
                const extra = (min_w - (x1 - x0)) / 2;
                x0 -= extra;
                x1 += extra;
            }
            const title_space: f32 = if (title.height > 0) title.height + 4 else 0;
            const top = self.top_row_y - box_pad - title_space;
            const bottom = bottom_extent + box_pad;
            const fill = color.parse(box.fill) orelse self.th.actor_bkg;
            try self.canvas.addRect(&self.canvas.boxes, .{
                .x = x0,
                .y = top,
                .w = x1 - x0,
                .h = bottom - top,
            }, box_radius, .{
                .fill = fill,
                .stroke = self.th.actor_border,
                .stroke_width = 1,
            });
            if (title.height > 0) {
                const cy = top + 2 + title.height / 2;
                try self.emitTextLines(
                    &self.canvas.boxes,
                    x0 + box_pad,
                    cy,
                    title,
                    .start,
                    .normal,
                    self.th.actor_text,
                );
            }
        }
    }

    // -- shared text helpers -----------------------------------------------

    fn emitTextLines(
        self: *Walker,
        list: *std.ArrayList(Item),
        x: f32,
        center_y: f32,
        prepared: text.PreparedText,
        anchor: TextAnchor,
        weight: FontWeight,
        fill: Color,
    ) !void {
        if (prepared.lines.len == 0) return;
        const top = center_y - prepared.height / 2;
        for (prepared.lines, 0..) |line, i| {
            if (line.len == 0) continue;
            const y = top + prepared.line_height / 2 +
                @as(f32, @floatFromInt(i)) * prepared.line_height;
            try self.canvas.addText(
                list,
                .{ .x = x, .y = y },
                line,
                prepared.width,
                prepared.size,
                anchor,
                weight,
                fill,
            );
        }
    }

    fn touchFrame(self: *Walker, min_x: f32, max_x: f32, bottom: f32) void {
        if (self.frame_stack.items.len == 0) return;
        const slot = self.frame_stack.items[self.frame_stack.items.len - 1];
        const frame = &self.frames[slot];
        frame.x_min = @min(frame.x_min, min_x);
        frame.x_max = @max(frame.x_max, max_x);
        frame.content_bottom = @max(frame.content_bottom, bottom);
    }

    // -- title and final scene ---------------------------------------------

    fn emitTitle(self: *Walker, title: ?text.PreparedText) !void {
        const prepared = title orelse return;
        if (prepared.width <= 0 or prepared.lines.len == 0) return;
        const empty = self.canvas.bounds.isEmpty();
        const center_x: f32 = if (empty)
            0
        else
            (self.canvas.bounds.min_x + self.canvas.bounds.max_x) / 2;
        const bottom: f32 = if (empty) 0 else self.canvas.bounds.min_y - title_gap;
        const center_y = bottom - prepared.height / 2;
        try self.emitTextLines(
            &self.canvas.title,
            center_x,
            center_y,
            prepared,
            .middle,
            .bold,
            self.th.text_color,
        );
    }

    fn finish(self: *Walker, title: ?text.PreparedText) !scene.Scene {
        try self.emitTitle(title);
        const bounds = self.canvas.bounds;
        const empty = bounds.isEmpty();
        const min_x = if (empty) 0 else bounds.min_x;
        const max_x = if (empty) 0 else bounds.max_x;
        const min_y = if (empty) 0 else bounds.min_y;
        const max_y = if (empty) 0 else bounds.max_y;
        const width = @max((max_x - min_x) + 2 * margin_x, min_view_width);
        const height = @max((max_y - min_y) + 2 * margin_y, min_view_height);
        const view: Rect = .{
            .x = min_x - margin_x,
            .y = min_y - margin_y,
            .w = width,
            .h = height,
        };
        if (!view.isFinite() or width <= 0 or height <= 0) return error.InvalidGeometry;
        const items = try self.canvas.appendAll(self.arena);
        return .{
            .view_box = view,
            .items = items,
            .background = self.th.sceneBackground(),
            .font_family = self.th.font_family,
            .title = self.m.acc_title orelse self.m.title,
            .desc = self.m.acc_descr,
        };
    }
};

fn hasTopBox(m: *const model.Model) bool {
    for (m.actors) |actor| {
        if (!actor.created) return true;
    }
    return false;
}

fn hasBottomBox(m: *const model.Model) bool {
    for (m.actors) |actor| {
        if (!actor.destroyed) return true;
    }
    return false;
}
