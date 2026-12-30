//! XY chart: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0` (`xychart.jison`): `xychart` or
//! `xychart-beta`, optional `vertical`/`horizontal` orientation, optional
//! `title`, `accTitle:`/`accDescr:`, `x-axis` with a title and either a
//! categorical `[a, b, ...]` list or a `min --> max` range, `y-axis` with a
//! title and `min --> max` range, and any number of `bar` and `line` series
//! with point labels (`[10 "A", 20]`). Frontmatter config such as `width`,
//! `height`, `showDataLabel`, and `plotColorPalette` is stripped by
//! `preprocess.zig` and is not read here.
//!
//! The model is arena-owned: `parse` allocates series, point, category, and
//! tick-label slices in `arena`; other labels borrow `text`. Keep `text` and
//! `arena` alive while the model or a scene built from it is used. `layout`
//! allocates the scene's item and path storage in `arena`.

const std = @import("std");
const ascii = std.ascii;
const assert = std.debug.assert;
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");

/// Mermaid's default `xyChart.plotColorPalette`: the Tableau 10 sequence.
const palette = [_]scene.Color{
    hex(0x4e79a7),
    hex(0xf28e2c),
    hex(0xe15759),
    hex(0x76b7b2),
    hex(0x59a14f),
    hex(0xedc949),
    hex(0xaf7aa1),
    hex(0xff9da7),
    hex(0x9c755f),
    hex(0xbab0ab),
};

const base_plot_width: f32 = 500;
const base_plot_height: f32 = 300;
const legend_gap: f32 = 20;
const legend_swatch: f32 = 12;
const legend_label_gap: f32 = 6;
const legend_row: f32 = 24;
const point_dot_radius: f32 = 3;
const tick_length: f32 = 4;
const tick_gap: f32 = 4;
const axis_label_gap: f32 = 8;
const title_gap: f32 = 8;
const axis_title_gap: f32 = 6;
const axis_label_ratio: f32 = 0.875;
const point_label_ratio: f32 = 0.75;
const bar_group_ratio: f32 = 0.7;
const label_height_ratio: f32 = 1.2;
const grid_alpha: f32 = 0.15;
const max_ticks: usize = 64;
const tick_target: f64 = 10;

pub const SeriesKind = enum { bar, line };

pub const DataPoint = struct {
    value: f64,
    label: []const u8,

    pub fn init(value: f64) DataPoint {
        return .{
            .value = value,
            .label = "",
        };
    }
};

pub const Series = struct {
    title: []const u8,
    kind: SeriesKind,
    points: []const DataPoint,

    pub fn init(kind: SeriesKind, points: []const DataPoint) Series {
        return .{
            .kind = kind,
            .points = points,
            .title = "",
        };
    }
};

pub const Orientation = enum { vertical, horizontal };

pub const XAxis = union(enum) {
    unset: struct { title: []const u8 = "" },
    band: struct { title: []const u8 = "", categories: []const []const u8 },
    linear: struct { title: []const u8 = "", min: f64, max: f64 },
};

pub const YAxis = struct {
    title: []const u8,
    min: ?f64,
    max: ?f64,

    pub const empty: YAxis = .{
        .title = "",
        .min = null,
        .max = null,
    };
};

pub const Model = struct {
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    orientation: Orientation,
    x_axis: XAxis,
    y_axis: YAxis,
    series: []const Series,

    pub const empty: Model = .{
        .title = null,
        .acc_title = null,
        .acc_descr = null,
        .orientation = .vertical,
        .x_axis = .{ .unset = .{} },
        .y_axis = YAxis.empty,
        .series = &.{},
    };
};

// ---------------------------------------------------------------------------
// Parsing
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

const AxisRange = struct {
    title: []const u8,
    min: f64,
    max: f64,
};

const Parser = struct {
    arena: Allocator,
    model: Model = .empty,
    series: std.ArrayList(Series) = .empty,
    lines: LineIterator,

    fn statement(self: *Parser, line: []const u8) !void {
        if (keywordRestCi(line, "title")) |rest| {
            return self.chartTitle(rest);
        }
        if (accColonRest(line, "accTitle")) |rest| {
            self.model.acc_title = nonEmptySlice(rest);
            return;
        }
        if (accColonRest(line, "accDescr")) |rest| {
            self.model.acc_descr = nonEmptySlice(rest);
            return;
        }
        if (accBlockRest(line, "accDescr")) |rest| {
            self.model.acc_descr = try parseAccDescrBlock(self.arena, rest, &self.lines);
            return;
        }
        if (keywordRestCi(line, "x-axis")) |rest| {
            return self.xAxis(rest);
        }
        if (keywordRestCi(line, "y-axis")) |rest| {
            return self.yAxis(rest);
        }
        if (keywordRestCi(line, "line")) |rest| {
            return self.plot(rest, .line);
        }
        if (keywordRestCi(line, "bar")) |rest| {
            return self.plot(rest, .bar);
        }
        return error.InvalidSyntax;
    }

    fn chartTitle(self: *Parser, rest: []const u8) !void {
        const raw = mem.trim(u8, rest, " \t");
        if (raw.len == 0) return error.InvalidSyntax;
        const title = labelText(raw);
        self.model.title = if (title.len == 0) null else title;
    }

    fn xAxis(self: *Parser, rest: []const u8) !void {
        const text = mem.trim(u8, rest, " \t");
        if (text.len == 0) return error.InvalidSyntax;
        if (findOutsideQuotes(text, "[")) |open| {
            const close = findClosingBracket(text, open + 1) orelse return error.InvalidSyntax;
            if (mem.trim(u8, text[close + 1 ..], " \t").len != 0) return error.InvalidSyntax;
            const title = labelText(text[0..open]);
            const categories = try parseCategoryList(self.arena, text[open + 1 .. close]);
            self.model.x_axis = .{ .band = .{ .title = title, .categories = categories } };
            return;
        }
        if (findArrowOutsideQuotes(text)) |arrow| {
            const range = try parseAxisRangeParts(text[0..arrow], text[arrow + 3 ..]);
            self.model.x_axis = .{
                .linear = .{ .title = range.title, .min = range.min, .max = range.max },
            };
            return;
        }
        const title = labelText(text);
        self.model.x_axis = switch (self.model.x_axis) {
            .unset => .{ .unset = .{ .title = title } },
            .band => |band| .{ .band = .{ .title = title, .categories = band.categories } },
            .linear => |linear| .{
                .linear = .{ .title = title, .min = linear.min, .max = linear.max },
            },
        };
    }

    fn yAxis(self: *Parser, rest: []const u8) !void {
        const text = mem.trim(u8, rest, " \t");
        if (text.len == 0) return error.InvalidSyntax;
        if (findOutsideQuotes(text, "[")) |_| return error.InvalidSyntax;
        if (findArrowOutsideQuotes(text)) |arrow| {
            const range = try parseAxisRangeParts(text[0..arrow], text[arrow + 3 ..]);
            self.model.y_axis = .{ .title = range.title, .min = range.min, .max = range.max };
            return;
        }
        self.model.y_axis.title = labelText(text);
    }

    fn plot(self: *Parser, rest: []const u8, kind: SeriesKind) !void {
        const text = mem.trim(u8, rest, " \t");
        if (text.len == 0) return error.InvalidSyntax;
        const open = findOutsideQuotes(text, "[") orelse return error.InvalidSyntax;
        const close = findClosingBracket(text, open + 1) orelse return error.InvalidSyntax;
        if (mem.trim(u8, text[close + 1 ..], " \t").len != 0) return error.InvalidSyntax;
        const title = labelText(text[0..open]);
        const points = try parseDataPoints(self.arena, text[open + 1 .. close]);
        try self.series.append(self.arena, .{ .title = title, .kind = kind, .points = points });
    }
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var parser: Parser = .{ .arena = arena, .lines = .{ .rest = text } };
    var header_seen = false;
    while (parser.lines.next()) |raw_line| {
        const line = mem.trim(u8, stripComment(raw_line), " \t");
        if (line.len == 0) continue;
        if (!header_seen) {
            try parseHeaderLine(&parser.model, line);
            header_seen = true;
            continue;
        }
        try parser.statement(line);
    }
    if (!header_seen) return error.InvalidSyntax;
    parser.model.series = try parser.series.toOwnedSlice(arena);
    return parser.model;
}

fn parseHeaderLine(model: *Model, line: []const u8) !void {
    const rest = keywordRestCi(line, "xychart-beta") orelse
        keywordRestCi(line, "xychart") orelse return error.InvalidSyntax;
    const tail = mem.trim(u8, rest, " \t");
    if (tail.len == 0) return;
    if (ascii.eqlIgnoreCase(tail, "vertical")) {
        model.orientation = .vertical;
    } else if (ascii.eqlIgnoreCase(tail, "horizontal")) {
        model.orientation = .horizontal;
    } else {
        return error.InvalidSyntax;
    }
}

fn parseAxisRangeParts(left_raw: []const u8, right_raw: []const u8) !AxisRange {
    const max = parseNumberToken(mem.trim(u8, right_raw, " \t")) orelse
        return error.InvalidSyntax;
    const left = mem.trim(u8, left_raw, " \t");
    if (left.len == 0) return error.InvalidSyntax;
    if (parseNumberToken(left)) |value| {
        return .{ .title = "", .min = value, .max = max };
    }
    var index = left.len;
    while (index > 0 and left[index - 1] != ' ' and left[index - 1] != '\t') index -= 1;
    const min = parseNumberToken(left[index..]) orelse return error.InvalidSyntax;
    const title = labelText(left[0..index]);
    return .{ .title = title, .min = min, .max = max };
}

fn parseCategoryList(arena: Allocator, raw: []const u8) ![]const []const u8 {
    const inside = mem.trim(u8, raw, " \t");
    if (inside.len == 0) return error.InvalidSyntax;
    var items: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var index: usize = 0;
    var in_quotes = false;
    while (index <= inside.len) : (index += 1) {
        if (index == inside.len or (!in_quotes and inside[index] == ',')) {
            const segment = mem.trim(u8, inside[start..index], " \t");
            if (segment.len == 0) return error.InvalidSyntax;
            try items.append(arena, labelText(segment));
            start = index + 1;
            continue;
        }
        if (inside[index] == '"') in_quotes = !in_quotes;
    }
    if (in_quotes) return error.InvalidSyntax;
    return items.toOwnedSlice(arena);
}

fn parseDataPoints(arena: Allocator, raw: []const u8) ![]const DataPoint {
    const inside = mem.trim(u8, raw, " \t");
    if (inside.len == 0) return error.InvalidSyntax;
    var points: std.ArrayList(DataPoint) = .empty;
    var index: usize = 0;
    while (true) {
        while (index < inside.len and isBlank(inside[index])) index += 1;
        if (index >= inside.len) return error.InvalidSyntax;
        const start = index;
        while (index < inside.len and !isBlank(inside[index]) and
            inside[index] != ',' and inside[index] != '"') : (index += 1)
        {}
        const value = parseNumberToken(inside[start..index]) orelse return error.InvalidSyntax;
        while (index < inside.len and isBlank(inside[index])) index += 1;
        var label: []const u8 = "";
        if (index < inside.len and inside[index] == '"') {
            index += 1;
            const label_start = index;
            const close = mem.findScalarPos(u8, inside, index, '"') orelse
                return error.InvalidSyntax;
            label = inside[label_start..close];
            index = close + 1;
            while (index < inside.len and isBlank(inside[index])) index += 1;
        }
        try points.append(arena, .{ .value = value, .label = label });
        if (index >= inside.len) break;
        if (inside[index] != ',') return error.InvalidSyntax;
        index += 1;
        while (index < inside.len and isBlank(inside[index])) index += 1;
        if (index >= inside.len) return error.InvalidSyntax;
    }
    return points.toOwnedSlice(arena);
}

fn isBlank(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------

const Tick = struct {
    value: f64,
    label: []const u8,
};

const CatMark = struct {
    frac: f32,
    label: []const u8,
};

const ResolvedX = union(enum) {
    band: struct { labels: []const []const u8, count: usize },
    linear: struct { min: f64, max: f64, ticks: []Tick, count: usize },
};

const YInfo = struct {
    lo: f64,
    hi: f64,
    ticks: []Tick,
};

const Step = struct {
    size: f64,
    decimals: u8,
};

const LegendEntry = struct {
    series_index: usize,
    title: []const u8,
    kind: SeriesKind,
};

const TickPos = struct {
    pos: scene.Point,
    anchor: scene.TextAnchor,
};

const Metrics = struct {
    plot_left: f32,
    plot_top: f32,
    plot_width: f32,
    plot_height: f32,
    width: f32,
    height: f32,
};

const MetricsInput = struct {
    title_size: f32,
    axis_size: f32,
    max_text_w: f32,
    left_title_w: f32,
    has_title: bool,
    has_x_title: bool,
    has_y_title: bool,
    value_label_w: f32,
    cat_label_w: f32,
    has_cat_marks: bool,
    legend_space: f32,
    legend_height: f32,
    pad: f32,
    line_h: f32,
};

const TextWidths = struct {
    value_label: f32,
    cat_label: f32,
    legend_space: f32,
    legend_height: f32,
    max_text_w: f32,
    left_title_w: f32,
};

const Layout = struct {
    arena: Allocator,
    opts: Options,
    model: Model,
    orientation: Orientation,
    x: ResolvedX,
    y_lo: f64,
    y_hi: f64,
    y_ticks: []const Tick,
    cat_marks: []const CatMark,
    bar_count: usize,
    title_size: f32,
    axis_size: f32,
    point_size: f32,
    plot_left: f32,
    plot_top: f32,
    plot_width: f32,
    plot_height: f32,
    width: f32,
    height: f32,
    legend: []const LegendEntry,
    items: std.ArrayList(scene.Item) = .empty,

    fn add(self: *Layout, item: scene.Item) void {
        self.items.appendAssumeCapacity(item);
    }

    fn plotRight(self: *const Layout) f32 {
        return self.plot_left + self.plot_width;
    }

    fn plotBottom(self: *const Layout) f32 {
        return self.plot_top + self.plot_height;
    }

    fn categorySpan(self: *const Layout) f32 {
        return if (self.orientation == .vertical) self.plot_width else self.plot_height;
    }

    fn valueFraction(self: *const Layout, value: f64) f32 {
        const span = self.y_hi - self.y_lo;
        if (!(span > 0) or !math.isFinite(span)) return 0.5;
        const fraction = (value - self.y_lo) / span;
        if (!math.isFinite(fraction)) return 0.5;
        return @floatCast(@min(@max(fraction, 0.0), 1.0));
    }

    fn mapPoint(self: *const Layout, cat_frac: f32, value_frac: f32) scene.Point {
        return switch (self.orientation) {
            .vertical => .{
                .x = self.plot_left + cat_frac * self.plot_width,
                .y = self.plot_top + (1.0 - value_frac) * self.plot_height,
            },
            .horizontal => .{
                .x = self.plot_left + value_frac * self.plot_width,
                .y = self.plot_top + cat_frac * self.plot_height,
            },
        };
    }

    fn valueAxisPoint(self: *const Layout, frac: f32) scene.Point {
        return switch (self.orientation) {
            .vertical => .{
                .x = self.plot_left,
                .y = self.plot_top + (1.0 - frac) * self.plot_height,
            },
            .horizontal => .{
                .x = self.plot_left + frac * self.plot_width,
                .y = self.plotBottom(),
            },
        };
    }

    fn categoryAxisPoint(self: *const Layout, frac: f32) scene.Point {
        return switch (self.orientation) {
            .vertical => .{
                .x = self.plot_left + frac * self.plot_width,
                .y = self.plotBottom(),
            },
            .horizontal => .{
                .x = self.plot_left,
                .y = self.plot_top + frac * self.plot_height,
            },
        };
    }

    fn emitGrid(self: *Layout) !void {
        if (self.y_ticks.len == 0) return;
        const ops = try self.arena.alloc(scene.PathOp, self.y_ticks.len * 2);
        for (self.y_ticks, 0..) |tick, index| {
            const frac = self.valueFraction(tick.value);
            switch (self.orientation) {
                .vertical => {
                    const y = self.plot_top + (1.0 - frac) * self.plot_height;
                    ops[index * 2] = .{ .move_to = .{ .x = self.plot_left, .y = y } };
                    ops[index * 2 + 1] = .{ .line_to = .{ .x = self.plotRight(), .y = y } };
                },
                .horizontal => {
                    const x = self.plot_left + frac * self.plot_width;
                    ops[index * 2] = .{ .move_to = .{ .x = x, .y = self.plot_top } };
                    ops[index * 2 + 1] = .{ .line_to = .{ .x = x, .y = self.plotBottom() } };
                },
            }
        }
        self.add(.{ .path = .{ .ops = ops, .paint = .{
            .stroke = withAlpha(self.opts.theme.line_color, grid_alpha),
            .stroke_width = 1.0,
        } } });
    }

    fn emitBars(self: *Layout) void {
        if (self.bar_count == 0) return;
        const cat_span = self.categorySpan();
        const slot = cat_span / @as(f32, @floatFromInt(catSlotCount(self.x)));
        const thickness = slot * bar_group_ratio / @as(f32, @floatFromInt(self.bar_count));
        const gap: f32 = if (self.bar_count > 1) @min(2, thickness * 0.2) else 0;
        const bar_size = @max(thickness - gap, 0.5);
        const base = self.valueFraction(0);
        var bar_index: usize = 0;
        for (self.model.series, 0..) |series, series_index| {
            if (series.kind != .bar) continue;
            const color = palette[series_index % palette.len];
            const n = visibleCount(self.model, series);
            const offset = (@as(f32, @floatFromInt(bar_index)) -
                @as(f32, @floatFromInt(self.bar_count - 1)) / 2) * thickness;
            bar_index += 1;
            for (series.points[0..n], 0..) |point, index| {
                const cat = catFraction(self.x, index, n, true);
                const value = self.valueFraction(point.value);
                const from = @min(base, value);
                const top = @max(base, value);
                const min_fraction: f32 = if (self.plot_height > 0)
                    1.0 / self.plot_height
                else
                    0.01;
                const to = @min(if (top <= from) from + min_fraction else top, 1.0);
                const rect = self.barRect(cat, offset, from, to, bar_size);
                self.add(.{ .rect = .{ .rect = rect, .paint = .{ .fill = color } } });
            }
        }
    }

    fn barRect(
        self: *const Layout,
        cat: f32,
        offset: f32,
        from: f32,
        to: f32,
        size: f32,
    ) scene.Rect {
        switch (self.orientation) {
            .vertical => {
                const center = self.plot_left + cat * self.plot_width + offset;
                return .{
                    .x = center - size / 2,
                    .y = self.plot_top + (1 - to) * self.plot_height,
                    .w = size,
                    .h = (to - from) * self.plot_height,
                };
            },
            .horizontal => {
                const center = self.plot_top + cat * self.plot_height + offset;
                return .{
                    .x = self.plot_left + from * self.plot_width,
                    .y = center - size / 2,
                    .w = (to - from) * self.plot_width,
                    .h = size,
                };
            },
        }
    }

    fn emitLines(self: *Layout) !void {
        const has_bars = self.bar_count > 0;
        for (self.model.series, 0..) |series, series_index| {
            if (series.kind != .line) continue;
            const color = palette[series_index % palette.len];
            const n = visibleCount(self.model, series);
            if (n == 0) continue;
            try self.emitLinePath(series, n, color, has_bars);
            self.emitLineDots(series, n, color, has_bars);
            self.emitPointLabels(series, n, has_bars);
        }
    }

    fn emitLinePath(
        self: *Layout,
        series: Series,
        n: usize,
        color: scene.Color,
        has_bars: bool,
    ) !void {
        if (n < 2) return;
        const ops = try self.arena.alloc(scene.PathOp, n);
        for (series.points[0..n], 0..) |point, index| {
            const cat = catFraction(self.x, index, n, has_bars);
            const pt = self.mapPoint(cat, self.valueFraction(point.value));
            ops[index] = if (index == 0) .{ .move_to = pt } else .{ .line_to = pt };
        }
        self.add(.{ .path = .{ .ops = ops, .paint = .{
            .stroke = color,
            .stroke_width = 2.0,
            .line_cap = .round,
            .line_join = .round,
        } } });
    }

    fn emitLineDots(
        self: *Layout,
        series: Series,
        n: usize,
        color: scene.Color,
        has_bars: bool,
    ) void {
        const radius = point_dot_radius;
        for (series.points[0..n], 0..) |point, index| {
            const cat = catFraction(self.x, index, n, has_bars);
            const pt = self.mapPoint(cat, self.valueFraction(point.value));
            self.add(.{ .ellipse = .{
                .rect = .{
                    .x = pt.x - radius,
                    .y = pt.y - radius,
                    .w = radius * 2,
                    .h = radius * 2,
                },
                .paint = .{ .fill = color },
            } });
        }
    }

    fn emitPointLabels(self: *Layout, series: Series, n: usize, has_bars: bool) void {
        const th = self.opts.theme;
        const size = self.point_size;
        const label_h = size * label_height_ratio;
        for (series.points[0..n], 0..) |point, index| {
            if (point.label.len == 0) continue;
            const w = self.opts.measurer.width(point.label, size, .{});
            const cat = catFraction(self.x, index, n, has_bars);
            const pt = self.mapPoint(cat, self.valueFraction(point.value));
            const spot = self.pointLabelPos(pt, w, label_h);
            self.add(textItem(point.label, spot, size, th.text_color));
        }
    }

    fn clampTextX(self: *const Layout, x: f32, w: f32) f32 {
        if (w > self.width - 2) return self.width / 2;
        return clamp(x, w / 2 + 1, self.width - w / 2 - 1);
    }

    fn clampTextY(self: *const Layout, y: f32, h: f32) f32 {
        if (h > self.height - 2) return self.height / 2;
        return clamp(y, h / 2 + 1, self.height - h / 2 - 1);
    }

    fn pointLabelPos(self: *const Layout, pt: scene.Point, w: f32, h: f32) TickPos {
        const left = self.plot_left;
        const right = self.plotRight();
        const top = self.plot_top;
        const bottom = self.plotBottom();
        const reach = point_dot_radius + 3;
        switch (self.orientation) {
            .vertical => {
                const y_min = top + h / 2;
                const y_max = bottom - h / 2;
                const above = pt.y - reach - h / 2;
                const raw_y = if (above >= y_min) above else clamp(
                    pt.y + reach + h / 2,
                    y_min,
                    y_max,
                );
                const raw_x = if (w <= self.plot_width)
                    clamp(pt.x, left + w / 2, right - w / 2)
                else
                    left + self.plot_width / 2;
                return .{
                    .pos = .{
                        .x = self.clampTextX(raw_x, w),
                        .y = self.clampTextY(raw_y, h),
                    },
                    .anchor = .middle,
                };
            },
            .horizontal => {
                const y = clamp(pt.y, top + h / 2, bottom - h / 2);
                if (pt.x + reach + w <= right - 2) {
                    return .{ .pos = .{ .x = pt.x + reach, .y = y }, .anchor = .start };
                }
                if (pt.x - reach - w >= left + 2) {
                    return .{ .pos = .{ .x = pt.x - reach, .y = y }, .anchor = .end };
                }
                const raw_x = if (w <= self.plot_width)
                    clamp(pt.x, left + w / 2, right - w / 2)
                else
                    left + self.plot_width / 2;
                const raw_y = clamp(pt.y - reach - h / 2, top + h / 2, bottom - h / 2);
                return .{
                    .pos = .{
                        .x = self.clampTextX(raw_x, w),
                        .y = self.clampTextY(raw_y, h),
                    },
                    .anchor = .middle,
                };
            },
        }
    }

    fn emitAxes(self: *Layout) !void {
        const th = self.opts.theme;
        const value_count = self.y_ticks.len;
        const cat_count = self.cat_marks.len;
        const ops = try self.arena.alloc(scene.PathOp, 4 + 2 * (value_count + cat_count));
        var op: usize = 0;
        op = pushSegment(
            ops,
            op,
            .{ .x = self.plot_left, .y = self.plot_top },
            .{ .x = self.plot_left, .y = self.plotBottom() },
        );
        op = pushSegment(
            ops,
            op,
            .{ .x = self.plot_left, .y = self.plotBottom() },
            .{ .x = self.plotRight(), .y = self.plotBottom() },
        );
        for (self.y_ticks) |tick| {
            const from = self.valueAxisPoint(self.valueFraction(tick.value));
            op = pushSegment(ops, op, from, self.valueTickEnd(from));
        }
        for (self.cat_marks) |mark| {
            const from = self.categoryAxisPoint(mark.frac);
            op = pushSegment(ops, op, from, self.catTickEnd(from));
        }
        assert(op == ops.len);
        self.add(.{ .path = .{ .ops = ops, .paint = .{
            .stroke = th.line_color,
            .stroke_width = th.stroke_width,
        } } });
        for (self.y_ticks) |tick| {
            const spot = self.valueLabelPos(self.valueFraction(tick.value));
            self.add(textItem(tick.label, spot, self.axis_size, th.text_color));
        }
        for (self.cat_marks) |mark| {
            const spot = self.categoryLabelPos(mark.frac);
            self.add(textItem(mark.label, spot, self.axis_size, th.text_color));
        }
    }

    fn valueTickEnd(self: *const Layout, from: scene.Point) scene.Point {
        return switch (self.orientation) {
            .vertical => .{ .x = from.x - tick_length, .y = from.y },
            .horizontal => .{ .x = from.x, .y = from.y + tick_length },
        };
    }

    fn catTickEnd(self: *const Layout, from: scene.Point) scene.Point {
        return switch (self.orientation) {
            .vertical => .{ .x = from.x, .y = from.y + tick_length },
            .horizontal => .{ .x = from.x - tick_length, .y = from.y },
        };
    }

    fn bottomLabelOffset(self: *const Layout) f32 {
        const line_h = self.opts.theme.label_line_height;
        return tick_length + tick_gap + self.axis_size * line_h / 2;
    }

    fn valueLabelPos(self: *const Layout, frac: f32) TickPos {
        switch (self.orientation) {
            .vertical => {
                const y = self.plot_top + (1 - frac) * self.plot_height;
                return .{
                    .pos = .{ .x = self.plot_left - axis_label_gap, .y = y },
                    .anchor = .end,
                };
            },
            .horizontal => {
                const x = self.plot_left + frac * self.plot_width;
                return .{
                    .pos = .{ .x = x, .y = self.plotBottom() + self.bottomLabelOffset() },
                    .anchor = .middle,
                };
            },
        }
    }

    fn categoryLabelPos(self: *const Layout, frac: f32) TickPos {
        switch (self.orientation) {
            .vertical => {
                const x = self.plot_left + frac * self.plot_width;
                return .{
                    .pos = .{ .x = x, .y = self.plotBottom() + self.bottomLabelOffset() },
                    .anchor = .middle,
                };
            },
            .horizontal => {
                const raw_y = self.plot_top + frac * self.plot_height;
                const half = self.axis_size * label_height_ratio / 2;
                const y = clamp(raw_y, half + 1, self.height - half - 1);
                return .{
                    .pos = .{ .x = self.plot_left - axis_label_gap, .y = y },
                    .anchor = .end,
                };
            },
        }
    }

    fn emitTitles(self: *Layout) void {
        const th = self.opts.theme;
        const line_h = th.label_line_height;
        const axis_title_h = self.axis_size * line_h;
        if (self.model.title) |title| {
            if (title.len > 0) {
                const title_h = self.title_size * line_h;
                self.add(.{ .text = .{
                    .pos = .{ .x = self.width / 2, .y = th.diagram_padding + title_h / 2 },
                    .text = title,
                    .size = self.title_size,
                    .anchor = .middle,
                    .baseline = .middle,
                    .weight = .bold,
                    .color = th.text_color,
                } });
            }
        }
        const x_title = xTitle(self.model);
        if (x_title.len > 0) self.emitXTitle(x_title, axis_title_h);
        const y_title = self.model.y_axis.title;
        if (y_title.len > 0) self.emitYTitle(y_title, axis_title_h);
    }

    fn emitXTitle(self: *Layout, title: []const u8, axis_title_h: f32) void {
        const th = self.opts.theme;
        const line_h = th.label_line_height;
        const cat_label_h: f32 = if (self.orientation == .horizontal or self.cat_marks.len == 0)
            0
        else
            self.axis_size * line_h;
        switch (self.orientation) {
            .vertical => {
                const y = self.plotBottom() + tick_length + tick_gap + cat_label_h +
                    axis_title_gap + axis_title_h / 2;
                const spot: TickPos = .{
                    .pos = .{ .x = self.plot_left + self.plot_width / 2, .y = y },
                    .anchor = .middle,
                };
                self.add(textItem(title, spot, self.axis_size, th.text_color));
            },
            .horizontal => {
                const y = self.plot_top - axis_title_gap - axis_title_h / 2;
                const spot: TickPos = .{
                    .pos = .{ .x = self.plot_left, .y = y },
                    .anchor = .start,
                };
                self.add(textItem(title, spot, self.axis_size, th.text_color));
            },
        }
    }

    fn emitYTitle(self: *Layout, title: []const u8, axis_title_h: f32) void {
        const th = self.opts.theme;
        const line_h = th.label_line_height;
        switch (self.orientation) {
            .vertical => {
                const y = self.plot_top - axis_title_gap - axis_title_h / 2;
                const spot: TickPos = .{
                    .pos = .{ .x = self.plot_left, .y = y },
                    .anchor = .start,
                };
                self.add(textItem(title, spot, self.axis_size, th.text_color));
            },
            .horizontal => {
                const value_label_h = self.axis_size * line_h;
                const y = self.plotBottom() + tick_length + tick_gap + value_label_h +
                    axis_title_gap + axis_title_h / 2;
                const spot: TickPos = .{
                    .pos = .{ .x = self.plot_left + self.plot_width / 2, .y = y },
                    .anchor = .middle,
                };
                self.add(textItem(title, spot, self.axis_size, th.text_color));
            },
        }
    }

    fn emitLegend(self: *Layout) !void {
        if (self.legend.len == 0) return;
        const th = self.opts.theme;
        const legend_height = @as(f32, @floatFromInt(self.legend.len)) * legend_row;
        const start_y = self.plot_top + @max(0, (self.plot_height - legend_height) / 2);
        const lx = self.plotRight() + legend_gap;
        for (self.legend, 0..) |entry, index| {
            const row_center = start_y + @as(f32, @floatFromInt(index)) * legend_row +
                legend_row / 2;
            const color = palette[entry.series_index % palette.len];
            switch (entry.kind) {
                .bar => self.add(.{ .rect = .{
                    .rect = .{
                        .x = lx,
                        .y = row_center - legend_swatch / 2,
                        .w = legend_swatch,
                        .h = legend_swatch,
                    },
                    .radius = 2,
                    .paint = .{ .fill = color },
                } }),
                .line => {
                    const ops = try self.arena.alloc(scene.PathOp, 2);
                    ops[0] = .{ .move_to = .{ .x = lx, .y = row_center } };
                    ops[1] = .{ .line_to = .{ .x = lx + legend_swatch, .y = row_center } };
                    self.add(.{ .path = .{ .ops = ops, .paint = .{
                        .stroke = color,
                        .stroke_width = 2.0,
                        .line_cap = .round,
                    } } });
                },
            }
            const spot: TickPos = .{
                .pos = .{ .x = lx + legend_swatch + legend_label_gap, .y = row_center },
                .anchor = .start,
            };
            self.add(textItem(entry.title, spot, self.axis_size, th.text_color));
        }
    }
};

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    var l = try prepareLayout(arena, model, opts);
    var capacity: usize = 8 + l.y_ticks.len * 2 + l.cat_marks.len * 2 + l.legend.len * 2;
    for (model.series) |series| {
        const n = visibleCount(model, series);
        capacity += switch (series.kind) {
            .bar => n,
            .line => n * 2 + 1,
        };
    }
    try l.items.ensureTotalCapacity(arena, capacity);
    try l.emitGrid();
    l.emitBars();
    try l.emitLines();
    try l.emitAxes();
    l.emitTitles();
    try l.emitLegend();
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = l.width, .h = l.height },
        .items = l.items.items,
        .background = opts.theme.sceneBackground(),
        .font_family = opts.theme.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

fn prepareLayout(arena: Allocator, model: Model, opts: Options) !Layout {
    const th = opts.theme;
    const x = try resolveX(arena, model);
    const y = try resolveY(arena, model);
    const base_span: f32 = if (model.orientation == .vertical)
        base_plot_width
    else
        base_plot_height;
    const cat_marks = try buildCategoryMarks(arena, x, opts, base_span);
    const legend = try buildLegend(arena, model);
    const widths = measureWidths(model, opts, y.ticks, cat_marks, legend);
    const x_title = xTitle(model);
    const metrics = computeMetrics(model.orientation, .{
        .title_size = th.font_size,
        .axis_size = @round(th.font_size * axis_label_ratio),
        .max_text_w = widths.max_text_w,
        .left_title_w = widths.left_title_w,
        .has_title = hasTitle(model),
        .has_x_title = x_title.len > 0,
        .has_y_title = model.y_axis.title.len > 0,
        .value_label_w = widths.value_label,
        .cat_label_w = widths.cat_label,
        .has_cat_marks = cat_marks.len > 0,
        .legend_space = widths.legend_space,
        .legend_height = widths.legend_height,
        .pad = th.diagram_padding,
        .line_h = th.label_line_height,
    });
    return .{
        .arena = arena,
        .opts = opts,
        .model = model,
        .orientation = model.orientation,
        .x = x,
        .y_lo = y.lo,
        .y_hi = y.hi,
        .y_ticks = y.ticks,
        .cat_marks = cat_marks,
        .bar_count = countBars(model),
        .title_size = th.font_size,
        .axis_size = @round(th.font_size * axis_label_ratio),
        .point_size = @round(th.font_size * point_label_ratio),
        .plot_left = metrics.plot_left,
        .plot_top = metrics.plot_top,
        .plot_width = metrics.plot_width,
        .plot_height = metrics.plot_height,
        .width = metrics.width,
        .height = metrics.height,
        .legend = legend,
    };
}

fn resolveX(arena: Allocator, model: Model) !ResolvedX {
    switch (model.x_axis) {
        .band => |band| {
            if (band.categories.len == 0) {
                const n = maxVisibleCount(model);
                if (n > 0) return linearX(arena, 1, @floatFromInt(n), n);
            }
            return .{ .band = .{ .labels = band.categories, .count = band.categories.len } };
        },
        .linear => |linear| {
            if (!math.isFinite(linear.min) or !math.isFinite(linear.max)) {
                return error.InvalidModel;
            }
            const min = @min(linear.min, linear.max);
            const max = @max(linear.min, linear.max);
            return linearX(arena, min, max, maxVisibleCount(model));
        },
        .unset => {
            const n = maxVisibleCount(model);
            if (n == 0) return .{ .band = .{ .labels = &.{}, .count = 0 } };
            return linearX(arena, 1, @floatFromInt(n), n);
        },
    }
}

fn linearX(arena: Allocator, min: f64, max: f64, count: usize) !ResolvedX {
    const ticks = try makeLinearTicks(arena, min, max);
    return .{ .linear = .{ .min = min, .max = max, .ticks = ticks, .count = count } };
}

fn makeLinearTicks(arena: Allocator, min: f64, max: f64) ![]Tick {
    const span = max - min;
    if (!(span > 0) or !math.isFinite(span)) {
        const out = try arena.alloc(Tick, 1);
        out[0] = .{ .value = min, .label = try formatFixed(arena, min, 2) };
        return out;
    }
    const step = niceStep(span, tick_target);
    return tickValues(arena, min, max, step);
}

const DataRange = struct {
    lo: f64,
    hi: f64,
    has_data: bool,
};

fn dataRange(model: Model) !DataRange {
    var lo: f64 = math.inf(f64);
    var hi: f64 = -math.inf(f64);
    var has_data = false;
    for (model.series) |series| {
        const n = visibleCount(model, series);
        for (series.points[0..n]) |point| {
            if (!math.isFinite(point.value)) return error.InvalidModel;
            lo = @min(lo, point.value);
            hi = @max(hi, point.value);
            has_data = true;
        }
    }
    return .{ .lo = lo, .hi = hi, .has_data = has_data };
}

fn expandDegenerate(lo: *f64, hi: *f64) void {
    if (lo.* == 0 and hi.* == 0) {
        hi.* = 1;
        return;
    }
    var delta = @abs(lo.*) / 2;
    if (delta == 0) delta = 1;
    lo.* -= delta;
    hi.* += delta;
}

fn resolveY(arena: Allocator, model: Model) !YInfo {
    var lo: f64 = 0;
    var hi: f64 = 1;
    var exact = false;
    if (model.y_axis.min != null and model.y_axis.max != null) {
        const low = model.y_axis.min.?;
        const high = model.y_axis.max.?;
        if (!math.isFinite(low) or !math.isFinite(high)) return error.InvalidModel;
        lo = @min(low, high);
        hi = @max(low, high);
        exact = true;
        if (lo == hi) {
            expandDegenerate(&lo, &hi);
            exact = false;
        }
    } else {
        const range = try dataRange(model);
        if (range.has_data) {
            lo = range.lo;
            hi = range.hi;
            if (lo == hi) expandDegenerate(&lo, &hi);
        }
    }
    const span = hi - lo;
    if (!math.isFinite(span) or span <= 0) return error.InvalidModel;
    const step = niceStep(span, tick_target);
    if (!exact) {
        lo = @floor(lo / step.size) * step.size;
        hi = @ceil(hi / step.size) * step.size;
    }
    const ticks = try tickValues(arena, lo, hi, step);
    return .{ .lo = lo, .hi = hi, .ticks = ticks };
}

fn niceStep(span: f64, target: f64) Step {
    const safe_span = if (span > 0 and math.isFinite(span)) span else 1;
    const raw = safe_span / target;
    const exponent: i32 = @intFromFloat(@floor(math.log10(raw)));
    const magnitude = math.pow(f64, 10, @floatFromInt(exponent));
    if (!math.isFinite(magnitude) or magnitude <= 0) {
        return .{ .size = safe_span, .decimals = 6 };
    }
    const norm = raw / magnitude;
    const factor: f64 = if (norm >= @sqrt(50.0))
        10
    else if (norm >= @sqrt(10.0))
        5
    else if (norm >= @sqrt(2.0))
        2
    else
        1;
    const size = factor * magnitude;
    var decimals: u8 = 0;
    if (size < 1) {
        if (size > 1e-9) {
            const digits = @ceil(-math.log10(size) - 1e-9);
            decimals = @intFromFloat(@min(@max(digits, 0), 6));
        } else {
            decimals = 6;
        }
    }
    return .{ .size = size, .decimals = decimals };
}

fn twoTicks(arena: Allocator, lo: f64, hi: f64, decimals: u8) ![]Tick {
    if (hi == lo) {
        const out = try arena.alloc(Tick, 1);
        out[0] = .{ .value = lo, .label = try formatFixed(arena, lo, decimals) };
        return out;
    }
    const out = try arena.alloc(Tick, 2);
    out[0] = .{ .value = lo, .label = try formatFixed(arena, lo, decimals) };
    out[1] = .{ .value = hi, .label = try formatFixed(arena, hi, decimals) };
    return out;
}

fn tickValues(arena: Allocator, lo: f64, hi: f64, step: Step) ![]Tick {
    const first_f = @ceil(lo / step.size - 1e-9);
    const last_f = @floor(hi / step.size + 1e-9);
    if (!math.isFinite(first_f) or !math.isFinite(last_f) or
        @abs(first_f) > 1e12 or @abs(last_f) > 1e12 or last_f < first_f)
    {
        return twoTicks(arena, lo, hi, step.decimals);
    }
    const first_i: i64 = @intFromFloat(first_f);
    const last_i: i64 = @intFromFloat(last_f);
    const raw_count = last_i - first_i + 1;
    const count: usize = @intCast(@min(raw_count, @as(i64, max_ticks)));
    const out = try arena.alloc(Tick, count);
    for (0..count) |index| {
        const tick_index = first_i + @as(i64, @intCast(index));
        const value = @as(f64, @floatFromInt(tick_index)) * step.size;
        out[index] = .{
            .value = value,
            .label = try formatFixed(arena, value, step.decimals),
        };
    }
    return out;
}

fn formatFixed(arena: Allocator, value: f64, decimals: u8) ![]const u8 {
    var scale: i64 = 1;
    var digit: u8 = 0;
    while (digit < decimals) : (digit += 1) scale *= 10;
    const scaled_f = @round(value * @as(f64, @floatFromInt(scale)));
    if (!math.isFinite(scaled_f) or @abs(scaled_f) > 9.0e15) {
        return arena.print("{d}", .{value});
    }
    const scaled: i64 = @intFromFloat(scaled_f);
    if (scaled == 0) return "0";
    if (decimals == 0) return arena.print("{d}", .{scaled});
    const negative = scaled < 0;
    const magnitude: u64 = @intCast(if (negative) -scaled else scaled);
    const unit: u64 = @intCast(scale);
    const whole = magnitude / unit;
    var frac = magnitude % unit;
    var digits: [6]u8 = undefined;
    var count: usize = decimals;
    var index: usize = decimals;
    while (index > 0) {
        index -= 1;
        digits[index] = '0' + @as(u8, @intCast(frac % 10));
        frac /= 10;
    }
    while (count > 0 and digits[count - 1] == '0') count -= 1;
    if (count == 0) {
        return if (negative) arena.print("-{d}", .{whole}) else arena.print("{d}", .{whole});
    }
    return arena.print("{s}{d}.{s}", .{
        if (negative) "-" else "",
        whole,
        digits[0..count],
    });
}

fn buildCategoryMarks(
    arena: Allocator,
    x: ResolvedX,
    opts: Options,
    span_px: f32,
) ![]CatMark {
    const axis_size: f32 = @round(opts.theme.font_size * axis_label_ratio);
    switch (x) {
        .band => |band| {
            if (band.labels.len == 0) return &.{};
            var max_w: f32 = 0;
            for (band.labels) |label| {
                max_w = @max(max_w, opts.measurer.width(label, axis_size, .{}));
            }
            const count = band.labels.len;
            const slot = span_px / @as(f32, @floatFromInt(count));
            const need = max_w + 8;
            const raw_every = @ceil(need / @max(slot, 1));
            const every: usize = @max(@as(usize, @intFromFloat(@max(raw_every, 1))), 1);
            const mark_count = (count + every - 1) / every;
            const marks = try arena.alloc(CatMark, mark_count);
            var index: usize = 0;
            var at: usize = 0;
            while (at < count) : (at += every) {
                const frac = (@as(f32, @floatFromInt(at)) + 0.5) /
                    @as(f32, @floatFromInt(count));
                marks[index] = .{ .frac = frac, .label = band.labels[at] };
                index += 1;
            }
            return marks;
        },
        .linear => |linear| {
            const marks = try arena.alloc(CatMark, linear.ticks.len);
            for (linear.ticks, 0..) |tick, index| {
                const frac: f32 = if (linear.max > linear.min)
                    @floatCast((tick.value - linear.min) / (linear.max - linear.min))
                else
                    0.5;
                marks[index] = .{ .frac = frac, .label = tick.label };
            }
            return marks;
        },
    }
}

fn buildLegend(arena: Allocator, model: Model) ![]LegendEntry {
    var entries: std.ArrayList(LegendEntry) = .empty;
    for (model.series, 0..) |series, index| {
        if (series.title.len == 0) continue;
        try entries.append(arena, .{
            .series_index = index,
            .title = series.title,
            .kind = series.kind,
        });
    }
    return entries.toOwnedSlice(arena);
}

fn measureWidths(
    model: Model,
    opts: Options,
    y_ticks: []const Tick,
    cat_marks: []const CatMark,
    legend: []const LegendEntry,
) TextWidths {
    const th = opts.theme;
    const axis_size: f32 = @round(th.font_size * axis_label_ratio);
    var value_label_w: f32 = 0;
    for (y_ticks) |tick| {
        value_label_w = @max(value_label_w, opts.measurer.width(tick.label, axis_size, .{}));
    }
    var cat_label_w: f32 = 0;
    for (cat_marks) |mark| {
        cat_label_w = @max(cat_label_w, opts.measurer.width(mark.label, axis_size, .{}));
    }
    var legend_label_w: f32 = 0;
    for (legend) |entry| {
        legend_label_w = @max(legend_label_w, opts.measurer.width(entry.title, axis_size, .{}));
    }
    const legend_width: f32 = if (legend.len > 0)
        legend_swatch + legend_label_gap + legend_label_w
    else
        0;
    const legend_space: f32 = if (legend.len > 0) legend_width + legend_gap else 0;
    const legend_height = @as(f32, @floatFromInt(legend.len)) * legend_row;
    const title_w: f32 = if (model.title) |title|
        opts.measurer.width(title, th.font_size, .{ .bold = true })
    else
        0;
    const x_title = xTitle(model);
    const x_title_w: f32 = if (x_title.len > 0)
        opts.measurer.width(x_title, axis_size, .{})
    else
        0;
    const y_title_w: f32 = if (model.y_axis.title.len > 0)
        opts.measurer.width(model.y_axis.title, axis_size, .{})
    else
        0;
    return .{
        .value_label = value_label_w,
        .cat_label = cat_label_w,
        .legend_space = legend_space,
        .legend_height = legend_height,
        .max_text_w = @max(title_w, @max(x_title_w, y_title_w)),
        .left_title_w = if (model.orientation == .vertical) y_title_w else x_title_w,
    };
}

fn computeMetrics(orientation: Orientation, input: MetricsInput) Metrics {
    return switch (orientation) {
        .vertical => verticalMetrics(input),
        .horizontal => horizontalMetrics(input),
    };
}

fn verticalMetrics(input: MetricsInput) Metrics {
    const title_h: f32 = if (input.has_title) input.title_size * input.line_h else 0;
    const title_space: f32 = if (input.has_title) title_h + title_gap else 0;
    const axis_title_h = input.axis_size * input.line_h;
    const y_title_space: f32 = if (input.has_y_title) axis_title_h + axis_title_gap else 0;
    const bottom_label_h: f32 = if (input.has_cat_marks) input.axis_size * input.line_h else 0;
    const x_title_space: f32 = if (input.has_x_title) axis_title_h + axis_title_gap else 0;
    const top = input.pad + title_space + y_title_space;
    const bottom = tick_length + tick_gap + bottom_label_h + x_title_space + input.pad;
    const left_margin = @max(tick_length, @max(
        input.value_label_w + axis_label_gap + 2,
        if (input.has_cat_marks) input.cat_label_w / 2 + 2 else 0,
    ));
    const right_margin = @max(input.legend_space, if (input.has_cat_marks)
        input.cat_label_w / 2 + 2
    else
        0);
    const base_total = input.pad + left_margin + base_plot_width + right_margin + input.pad;
    const extra: f32 = @max(
        @max(0, input.max_text_w + 2 * input.pad - base_total),
        @max(0, input.left_title_w - (base_plot_width + right_margin)),
    );
    const plot_width = base_plot_width + extra;
    return .{
        .plot_left = input.pad + left_margin,
        .plot_top = top,
        .plot_width = plot_width,
        .plot_height = base_plot_height,
        .width = input.pad + left_margin + plot_width + right_margin + input.pad,
        .height = @max(
            top + base_plot_height + bottom,
            top + input.legend_height + input.pad,
        ),
    };
}

fn horizontalMetrics(input: MetricsInput) Metrics {
    const title_h: f32 = if (input.has_title) input.title_size * input.line_h else 0;
    const title_space: f32 = if (input.has_title) title_h + title_gap else 0;
    const axis_title_h = input.axis_size * input.line_h;
    const cat_title_space: f32 = if (input.has_x_title) axis_title_h + axis_title_gap else 0;
    const value_title_space: f32 = if (input.has_y_title) axis_title_h + axis_title_gap else 0;
    const bottom_label_h = input.axis_size * input.line_h;
    const top = input.pad + title_space + cat_title_space;
    const bottom = tick_length + tick_gap + bottom_label_h + value_title_space + input.pad;
    const left_margin = @max(tick_length, @max(
        if (input.has_cat_marks) input.cat_label_w + axis_label_gap + 2 else 0,
        input.value_label_w / 2 + 2,
    ));
    const right_margin = @max(input.legend_space, input.value_label_w / 2 + 2);
    const base_total = input.pad + left_margin + base_plot_width + right_margin + input.pad;
    const extra: f32 = @max(
        @max(0, input.max_text_w + 2 * input.pad - base_total),
        @max(0, input.left_title_w - (base_plot_width + right_margin)),
    );
    const plot_width = base_plot_width + extra;
    return .{
        .plot_left = input.pad + left_margin,
        .plot_top = top,
        .plot_width = plot_width,
        .plot_height = base_plot_height,
        .width = input.pad + left_margin + plot_width + right_margin + input.pad,
        .height = @max(
            top + base_plot_height + bottom,
            top + input.legend_height + input.pad,
        ),
    };
}

fn visibleCount(model: Model, series: Series) usize {
    return switch (model.x_axis) {
        .band => |band| if (band.categories.len > 0)
            @min(series.points.len, band.categories.len)
        else
            series.points.len,
        else => series.points.len,
    };
}

fn maxVisibleCount(model: Model) usize {
    var count: usize = 0;
    for (model.series) |series| {
        count = @max(count, visibleCount(model, series));
    }
    return count;
}

fn countBars(model: Model) usize {
    var count: usize = 0;
    for (model.series) |series| {
        if (series.kind == .bar) count += 1;
    }
    return count;
}

fn xTitle(model: Model) []const u8 {
    return switch (model.x_axis) {
        .unset => |unset| unset.title,
        .band => |band| band.title,
        .linear => |linear| linear.title,
    };
}

fn hasTitle(model: Model) bool {
    const title = model.title orelse return false;
    return title.len > 0;
}

fn catSlotCount(x: ResolvedX) usize {
    return switch (x) {
        .band => |band| @max(band.count, 1),
        .linear => |linear| @max(linear.count, 1),
    };
}

fn catFraction(x: ResolvedX, index: usize, n: usize, has_bars: bool) f32 {
    switch (x) {
        .band => |band| {
            const count: f32 = @floatFromInt(@max(band.count, 1));
            return (@as(f32, @floatFromInt(index)) + 0.5) / count;
        },
        .linear => |linear| {
            if (n <= 1 or linear.max <= linear.min) return 0.5;
            const count: f32 = @floatFromInt(@max(linear.count, 1));
            const inset: f32 = if (has_bars) 0.5 / count else 0;
            const t = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(n - 1));
            return inset + t * (1 - 2 * inset);
        },
    }
}

fn pushSegment(ops: []scene.PathOp, op: usize, a: scene.Point, b: scene.Point) usize {
    ops[op] = .{ .move_to = a };
    ops[op + 1] = .{ .line_to = b };
    return op + 2;
}

fn textItem(
    label: []const u8,
    spot: TickPos,
    size: f32,
    color: scene.Color,
) scene.Item {
    return .{ .text = .{
        .pos = spot.pos,
        .text = label,
        .size = size,
        .anchor = spot.anchor,
        .baseline = .middle,
        .color = color,
    } };
}

fn clamp(value: f32, low: f32, high: f32) f32 {
    if (value < low) return low;
    if (value > high) return high;
    return value;
}

fn withAlpha(color: scene.Color, alpha: f32) scene.Color {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = alpha };
}

fn hex(rgb: u24) scene.Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
        .a = 1.0,
    };
}

// ---------------------------------------------------------------------------
// Lexing helpers
// ---------------------------------------------------------------------------

fn keywordRestCi(line: []const u8, word: []const u8) ?[]const u8 {
    if (line.len < word.len) return null;
    if (!ascii.eqlIgnoreCase(line[0..word.len], word)) return null;
    if (line.len == word.len) return line[word.len..];
    const next = line[word.len];
    if (next != ' ' and next != '\t') return null;
    return line[word.len..];
}

fn accColonRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!ascii.startsWithIgnoreCase(line, word)) return null;
    var index = word.len;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) index += 1;
    if (index >= line.len or line[index] != ':') return null;
    return line[index + 1 ..];
}

fn accBlockRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (!ascii.startsWithIgnoreCase(line, word)) return null;
    var index = word.len;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) index += 1;
    if (index >= line.len or line[index] != '{') return null;
    return line[index + 1 ..];
}

fn parseAccDescrBlock(
    arena: Allocator,
    first: []const u8,
    lines: *LineIterator,
) !?[]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    var chunk = first;
    while (true) {
        if (mem.findScalar(u8, chunk, '}')) |close| {
            const piece = mem.trimEnd(u8, chunk[0..close], " \t\r");
            try appendBlockPiece(arena, &buffer, piece);
            const joined = try buffer.toOwnedSlice(arena);
            const trimmed = mem.trim(u8, joined, " \t\r\n");
            return if (trimmed.len == 0) null else trimmed;
        }
        try appendBlockPiece(arena, &buffer, mem.trimEnd(u8, chunk, " \t\r"));
        chunk = lines.next() orelse return error.InvalidSyntax;
    }
}

fn appendBlockPiece(arena: Allocator, buffer: *std.ArrayList(u8), piece: []const u8) !void {
    if (piece.len == 0 and buffer.items.len == 0) return;
    if (buffer.items.len > 0) try buffer.append(arena, '\n');
    try buffer.appendSlice(arena, piece);
}

/// Trims outer whitespace and removes surrounding double quotes or markdown
/// quotes (`"` + backtick pairs). Inner spaces inside quotes are preserved.
fn labelText(raw: []const u8) []const u8 {
    var value = mem.trim(u8, raw, " \t");
    if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') {
        if (value.len >= 4 and value[1] == '`' and value[value.len - 2] == '`') {
            value = value[2 .. value.len - 2];
        } else {
            value = value[1 .. value.len - 1];
        }
    } else if (value.len >= 1 and value[0] == '"') {
        // Mermaid's lexer lets an unterminated quote run to the end of line.
        value = value[1..];
        if (value.len >= 1 and value[value.len - 1] == '`') value = value[0 .. value.len - 1];
    } else if (value.len >= 1 and value[value.len - 1] == '"') {
        value = value[0 .. value.len - 1];
    }
    return value;
}

fn nonEmptySlice(raw: []const u8) ?[]const u8 {
    const value = mem.trim(u8, raw, " \t");
    return if (value.len == 0) null else value;
}

fn findOutsideQuotes(text: []const u8, needle: []const u8) ?usize {
    var index: usize = 0;
    var in_quotes = false;
    while (index + needle.len <= text.len) : (index += 1) {
        if (text[index] == '"') {
            in_quotes = !in_quotes;
            continue;
        }
        if (!in_quotes and mem.startsWith(u8, text[index..], needle)) return index;
    }
    return null;
}

fn findArrowOutsideQuotes(text: []const u8) ?usize {
    return findOutsideQuotes(text, "-->");
}

/// Finds the `]` closing a list; a nested `[` outside quotes is unbalanced.
fn findClosingBracket(text: []const u8, start: usize) ?usize {
    var in_quotes = false;
    var index = start;
    while (index < text.len) : (index += 1) {
        const byte = text[index];
        if (byte == '"') {
            in_quotes = !in_quotes;
            continue;
        }
        if (in_quotes) continue;
        if (byte == ']') return index;
        if (byte == '[') return null;
    }
    return null;
}

fn stripComment(line: []const u8) []const u8 {
    var in_quotes = false;
    var index: usize = 0;
    while (index < line.len) : (index += 1) {
        const byte = line[index];
        if (byte == '"') {
            in_quotes = !in_quotes;
            continue;
        }
        if (!in_quotes and byte == '%' and index + 1 < line.len and line[index + 1] == '%') {
            return line[0..index];
        }
    }
    return line;
}

/// Parses the literal number grammar `[+-]?(\d+(\.\d+)?|\.\d+)`.
fn parseNumberToken(raw: []const u8) ?f64 {
    if (raw.len == 0) return null;
    var index: usize = 0;
    if (raw[index] == '+' or raw[index] == '-') index += 1;
    if (index >= raw.len) return null;
    var digits: usize = 0;
    while (index < raw.len and ascii.isDigit(raw[index])) : (index += 1) digits += 1;
    if (index < raw.len and raw[index] == '.') {
        index += 1;
        const fraction_start = index;
        while (index < raw.len and ascii.isDigit(raw[index])) : (index += 1) {}
        if (index == fraction_start) return null;
    } else if (digits == 0) {
        return null;
    }
    if (index != raw.len) return null;
    const value = std.fmt.parseFloat(f64, raw) catch return null;
    if (!math.isFinite(value)) return null;
    return value;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const docs_xychart_1 =
    "xychart\n" ++
    "    title \"Sales Revenue\"\n" ++
    "    x-axis [jan, feb, mar, apr, may, jun, jul, aug, sep, oct, nov, dec]\n" ++
    "    y-axis \"Revenue (in $)\" 4000 --> 11000\n" ++
    "    bar [5000, 6000, 7500, 8200, 9500, 10500, 11000, 10200, 9200, " ++
    "8500, 7000, 6000]\n" ++
    "    line [5000, 6000, 7500, 8200, 9500, 10500, 11000, 10200, 9200, " ++
    "8500, 7000, 6000]\n";

const docs_xychart_2 =
    "xychart-beta\n" ++
    "  title \"An Example Chart\"\n" ++
    "  x-axis [\"90d\", \"60d\", \"30d\", \"7d\", \"1d\", \"Current\"]\n" ++
    "  y-axis \"Seconds\" 0 --> 198.2\n" ++
    "  line \"avg\" [48.1, 41.5, 45.7, 72.8, 67.7, 59.9]\n" ++
    "  line \"p50\" [38.2, 36.8, 39.7, 54.5, 49.0, 38.4]\n" ++
    "  line \"p95\" [112.2, 75.3, 103.0, 177.0, 180.2, 109.4]\n";

const docs_xychart_7 =
    "xychart\n" ++
    "    title \"Quarterly Performance\"\n" ++
    "    x-axis [Q1, Q2, Q3, Q4]\n" ++
    "    y-axis \"Revenue ($M)\" 0 --> 100\n" ++
    "    line [25 \"Launch\", 45, 72, 90 \"Target Hit\"]\n";

fn stripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---\n")) return source;
    const rest = source[4..];
    const close = mem.find(u8, rest, "\n---\n") orelse return source;
    return rest[close + "\n---\n".len ..];
}

fn renderSvg(arena: Allocator, source: []const u8, opts: Options) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var out: Io.Writer.Allocating = .init(arena);
    try svg_mod.write(&sc, &out.writer);
    return out.written();
}

fn expectPointInside(point: scene.Point, box: scene.Rect) !void {
    try testing.expect(point.isFinite());
    try testing.expect(point.x >= box.x - 0.01);
    try testing.expect(point.x <= box.x + box.w + 0.01);
    try testing.expect(point.y >= box.y - 0.01);
    try testing.expect(point.y <= box.y + box.h + 0.01);
}

fn expectRectInside(rect: scene.Rect, box: scene.Rect) !void {
    try testing.expect(rect.isFinite());
    try testing.expect(rect.x >= box.x - 0.01);
    try testing.expect(rect.y >= box.y - 0.01);
    try testing.expect(rect.x + rect.w <= box.x + box.w + 0.01);
    try testing.expect(rect.y + rect.h <= box.y + box.h + 0.01);
}

fn expectSceneInside(sc: scene.Scene) !void {
    const box = sc.view_box;
    try testing.expect(box.isFinite());
    try testing.expect(box.w > 0);
    try testing.expect(box.h > 0);
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| try expectRectInside(r.rect, box),
            .ellipse => |e| try expectRectInside(e.rect, box),
            .path => |p| {
                for (p.ops) |op| switch (op) {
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
                    .arc_to => |a| try expectPointInside(a.to, box),
                    .close => {},
                };
            },
            .text => |t| try expectPointInside(t.pos, box),
        }
    }
}

fn expectRenderOk(arena: Allocator, source: []const u8, opts: Options) ![]const u8 {
    const first = try renderSvg(arena, source, opts);
    try testing.expectStringStartsWith(first, "<svg ");
    try testing.expectStringEndsWith(first, "</g></svg>");
    try testing.expect(mem.find(u8, first, "NaN") == null);
    try testing.expect(mem.find(u8, first, "inf") == null);
    try testing.expect(mem.find(u8, first, "-0\"") == null);
    const sc = try renderScene(arena, source, opts);
    try expectSceneInside(sc);
    const second = try renderSvg(arena, source, opts);
    try testing.expectEqualStrings(first, second);
    return first;
}

test "parse docs example 1" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const model = try parse(arena, docs_xychart_1);
    try testing.expectEqualStrings("Sales Revenue", model.title.?);
    try testing.expectEqual(Orientation.vertical, model.orientation);
    try testing.expectEqualStrings("Revenue (in $)", model.y_axis.title);
    try testing.expectEqual(@as(f64, 4000), model.y_axis.min.?);
    try testing.expectEqual(@as(f64, 11000), model.y_axis.max.?);
    try testing.expect(model.x_axis == .band);
    try testing.expectEqual(@as(usize, 12), model.x_axis.band.categories.len);
    try testing.expectEqualStrings("jan", model.x_axis.band.categories[0]);
    try testing.expectEqualStrings("dec", model.x_axis.band.categories[11]);
    try testing.expectEqual(@as(usize, 2), model.series.len);
    try testing.expectEqual(SeriesKind.bar, model.series[0].kind);
    try testing.expectEqual(SeriesKind.line, model.series[1].kind);
    try testing.expectEqual(@as(usize, 12), model.series[0].points.len);
    try testing.expectEqual(@as(f64, 11000), model.series[0].points[6].value);
}

test "renders all 8 docs examples" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs_json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/xychart-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const items = parsed.array.items;
    try testing.expectEqual(@as(usize, 8), items.len);
    for (items) |item| {
        const source = stripFrontmatter(item.string);
        const svg = try expectRenderOk(arena, source, .{});
        // Every category label fits in the docs examples and must appear.
        const model = try parse(arena, source);
        const categories = switch (model.x_axis) {
            .band => |band| band.categories,
            else => &.{},
        };
        for (categories) |category| {
            try testing.expect(mem.find(u8, svg, category) != null);
        }
    }
}

test "rendered doc 1 has axis labels, ticks, bars, and line points" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const svg = try expectRenderOk(arena, docs_xychart_1, .{});
    const needles = [_][]const u8{
        "Sales Revenue",
        "Revenue (in $)",
        "jan",
        "dec",
        "4000",
        "11000",
    };
    for (needles) |needle| {
        try testing.expect(mem.find(u8, svg, needle) != null);
    }
    // 12 bars plus the background rect; 12 line markers.
    try testing.expectEqual(@as(usize, 13), mem.count(u8, svg, "<rect "));
    try testing.expectEqual(@as(usize, 12), mem.count(u8, svg, "<ellipse "));
    try testing.expect(mem.find(u8, svg, "#4e79a7") != null);
    try testing.expect(mem.find(u8, svg, "#f28e2c") != null);
    try testing.expect(mem.find(u8, svg, "stroke-width=\"2\"") != null);
}

test "rendered doc 2 legend and multiple line series" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const svg = try expectRenderOk(arena, docs_xychart_2, .{});
    const needles = [_][]const u8{
        "An Example Chart",
        "Seconds",
        "90d",
        "Current",
        "avg",
        "p50",
        "p95",
        "180",
    };
    for (needles) |needle| {
        try testing.expect(mem.find(u8, svg, needle) != null);
    }
    try testing.expectEqual(@as(usize, 18), mem.count(u8, svg, "<ellipse "));
    // 3 line paths, 3 legend line swatches, grid, and axis.
    try testing.expectEqual(@as(usize, 8), mem.count(u8, svg, "<path "));
}

test "rendered doc 7 point labels and doc 4 bar data" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const svg = try expectRenderOk(arena, docs_xychart_7, .{});
    for ([_][]const u8{ "Quarterly Performance", "Q1", "Q4", "Launch", "Target Hit" }) |needle| {
        try testing.expect(mem.find(u8, svg, needle) != null);
    }
    const bar_only =
        "xychart\n" ++
        "    title \"Genres in top 100 book survey of 2025\"\n" ++
        "    x-axis [comedy, romance, mystery, crime, \"non fiction\", other]\n" ++
        "    y-axis \"Number of Books\" 0 --> 30\n" ++
        "    bar [12,2,20,25,17,24]\n";
    const bars_svg = try expectRenderOk(arena, bar_only, .{});
    try testing.expect(mem.find(u8, bars_svg, "non fiction") != null);
    try testing.expectEqual(@as(usize, 7), mem.count(u8, bars_svg, "<rect "));
    try testing.expectEqual(@as(usize, 0), mem.count(u8, bars_svg, "<ellipse "));
}

test "bar data is truncated to categories and drives the y range" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "xychart\n" ++
        "  x-axis [Q1, Q2]\n" ++
        "  bar [10, 50, 999, 800]\n";
    const svg = try expectRenderOk(arena, source, .{});
    // The orphaned 999 and 800 do not affect the range; ticks end at 50.
    try testing.expect(mem.find(u8, svg, ">50</text>") != null);
    try testing.expect(mem.find(u8, svg, ">999</text>") == null);
    // 2 bars plus the background rect.
    try testing.expectEqual(@as(usize, 3), mem.count(u8, svg, "<rect "));
}

test "parse spec cases: titles, axes, numbers, and orientation" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "%% leading comment\n" ++
        "xychart        horizontal        \n" ++
        " title oneLinertitle\n" ++
        " x-axis \"  xAxisName has space   \" [\"cat1  with space\", cat2, cat3]\n" ++
        " y-axis yAxisName    45.5   -->   .33   \n" ++
        " line \"lineTitle with space\"   [  +23 , -45  , 56.6 , .33]   \n" ++
        " bar barTitle [23, 45, 56.6, 012]\n";
    const model = try parse(arena, source);
    try testing.expectEqual(Orientation.horizontal, model.orientation);
    try testing.expectEqualStrings("oneLinertitle", model.title.?);
    try testing.expectEqualStrings("  xAxisName has space   ", model.x_axis.band.title);
    try testing.expectEqual(@as(usize, 3), model.x_axis.band.categories.len);
    try testing.expectEqualStrings("cat1  with space", model.x_axis.band.categories[0]);
    try testing.expectEqualStrings("cat2", model.x_axis.band.categories[1]);
    try testing.expectEqualStrings("yAxisName", model.y_axis.title);
    try testing.expectEqual(@as(f64, 45.5), model.y_axis.min.?);
    try testing.expectEqual(@as(f64, 0.33), model.y_axis.max.?);
    try testing.expectEqual(@as(usize, 2), model.series.len);
    try testing.expectEqual(@as(f64, -45), model.series[0].points[1].value);
    try testing.expectEqual(@as(f64, 0.33), model.series[0].points[3].value);
    try testing.expectEqual(@as(f64, 12), model.series[1].points[3].value);
    const svg = try expectRenderOk(arena, source, .{});
    try testing.expect(mem.find(u8, svg, "lineTitle with space") != null);
    try testing.expect(mem.find(u8, svg, "barTitle") != null);
    try testing.expect(mem.find(u8, svg, "yAxisName") != null);
}

test "parse x-axis range, titles, and point labels" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "xychart \n" ++
        " x-axis xAxisName    45.5   -->   .34   \n" ++
        " y-axis yAxisName    45.5   -->   33   \n" ++
        " line [10 \"First\", 20, 30 \"Third\"]\n";
    const model = try parse(arena, source);
    try testing.expect(model.x_axis == .linear);
    try testing.expectEqualStrings("xAxisName", model.x_axis.linear.title);
    try testing.expectEqual(@as(f64, 45.5), model.x_axis.linear.min);
    try testing.expectEqual(@as(f64, 0.34), model.x_axis.linear.max);
    try testing.expectEqual(@as(f64, 45.5), model.y_axis.min.?);
    try testing.expectEqual(@as(f64, 33), model.y_axis.max.?);
    try testing.expectEqualStrings("First", model.series[0].points[0].label);
    try testing.expectEqualStrings("", model.series[0].points[1].label);
    try testing.expectEqualStrings("Third", model.series[0].points[2].label);
    const spaced = try parse(
        arena,
        "xychart\nline [10 \"Hello World\", 20 \"Another Label\"]\n",
    );
    try testing.expectEqualStrings("Hello World", spaced.series[0].points[0].label);
    try testing.expectEqualStrings("Another Label", spaced.series[0].points[1].label);
    const svg = try expectRenderOk(arena, source, .{});
    try testing.expect(mem.find(u8, svg, "First") != null);
    try testing.expect(mem.find(u8, svg, "Third") != null);
    // x-axis title only with no data keeps the axis title-less range behavior.
    const title_only = try parse(
        arena,
        "xychart\nx-axis \"xAxisName has space\"\ny-axis \"yAxisName has space\"\n",
    );
    try testing.expectEqualStrings("xAxisName has space", title_only.x_axis.unset.title);
    try testing.expectEqualStrings("yAxisName has space", title_only.y_axis.title);
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "xychart\nx-axis xAxisName aaa --> 33\n"),
    );
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\ny-axis 45.5 --> abc\n"));
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "xychart\ny-axis yAxisName [45.3, 33]\n"),
    );
}

test "parse accessibility lines and multiline block" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "xychart\n" ++
        "accTitle: Sales Overview\n" ++
        "accDescr {\n" ++
        "  This is a multiline\n" ++
        "  description\n" ++
        "}\n" ++
        "title \"Revenue Report\"\n" ++
        "x-axis [Q1, Q2, Q3, Q4]\n" ++
        "line [45, 67, 89, 55]\n";
    const model = try parse(arena, source);
    try testing.expectEqualStrings("Sales Overview", model.acc_title.?);
    try testing.expectEqualStrings("This is a multiline\n  description", model.acc_descr.?);
    try testing.expectEqualStrings("Revenue Report", model.title.?);
    const sc = try layout(arena, model, .{});
    try testing.expectEqualStrings("Sales Overview", sc.title.?);
    try testing.expectEqualStrings("This is a multiline\n  description", sc.desc.?);
    const colon = try parse(arena, "xychart\naccDescr: This is a description\nbar [1, 2]\n");
    try testing.expectEqualStrings("This is a description", colon.acc_descr.?);
}

test "parse errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart-1\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart abc\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "flowchart LR\n"));
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "xychart\nx-axis xAxisName [\"cat1\" [ cat2a ]\n"),
    );
    try testing.expectError(
        error.InvalidSyntax,
        parse(arena, "xychart\nx-axis xAxisName [\"cat1\", cat2a ] ]\n"),
    );
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\nx-axis [a, , b]\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\nx-axis []\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\nline \"t\"\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\nline \"t\" [ ]\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\nline [10, , 20]\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\nline [10, -4aa5, 20]\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\nline [10 [ 20]\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\nline [10, 20] 30]\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\nline [10 20]\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\nline [10 \"A\" \"B\"]\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\nbar [10, 20\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\naccDescr {\n  open\n"));
    try testing.expectError(error.InvalidSyntax, parse(arena, "xychart\nbogus\n"));
}

test "empty and edge-case charts render" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const empty = try expectRenderOk(arena, "xychart\n", .{});
    try testing.expect(mem.find(u8, empty, "<path ") != null);
    const line_only = try expectRenderOk(
        arena,
        "xychart\nline [42]\n",
        .{},
    );
    try testing.expect(mem.find(u8, line_only, "<ellipse ") != null);
    const negative = try expectRenderOk(
        arena,
        "xychart\nx-axis [a, b, c]\nline [-5, 0, 5]\n",
        .{},
    );
    try testing.expect(mem.find(u8, negative, ">-5</text>") != null);
    try testing.expect(mem.find(u8, negative, ">5</text>") != null);
    const zero_bars = try expectRenderOk(
        arena,
        "xychart\nx-axis [a, b]\nbar [0, 0]\n",
        .{},
    );
    try testing.expect(mem.find(u8, zero_bars, "<rect ") != null);
    const horizontal = try expectRenderOk(
        arena,
        "xychart horizontal\n" ++
            "title \"Basic xychart\"\n" ++
            "x-axis \"this is x axis\" [category1, \"category 2\", category3]\n" ++
            "y-axis yaxisText 10 --> 150\n" ++
            "bar barTitle1 [23, 45, 56.6]\n" ++
            "line lineTitle1 [11, 45.5, 67]\n" ++
            "bar barTitle2 [13, 42, 56.89]\n" ++
            "line lineTitle2 [45, 99, 12]\n",
        .{},
    );
    const needles = [_][]const u8{
        "Basic xychart",
        "this is x axis",
        "category 2",
        "barTitle1",
        "lineTitle2",
    };
    for (needles) |needle| {
        try testing.expect(mem.find(u8, horizontal, needle) != null);
    }
    const singular = try expectRenderOk(
        arena,
        "xychart\nx-axis 45.5 --> 1.34\ny-axis 0 --> 10\nline [1, 2, 3]\n",
        .{},
    );
    try testing.expect(mem.find(u8, singular, "10") != null);
}

test "generated 100-category bar and line chart renders inside its viewbox" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(
        arena,
        "xychart\n" ++
            "  title \"Big Chart\"\n" ++
            "  x-axis [",
    );
    for (0..100) |index| {
        if (index > 0) try source.appendSlice(arena, ", ");
        try source.print(arena, "c{d}", .{index});
    }
    try source.appendSlice(arena, "]\n  y-axis \"Value\" 0 --> 100\n  bar [");
    for (0..100) |index| {
        if (index > 0) try source.appendSlice(arena, ", ");
        try source.print(arena, "{d}", .{(index * 37) % 100 + 1});
    }
    try source.appendSlice(arena, "]\n  line [");
    for (0..100) |index| {
        if (index > 0) try source.appendSlice(arena, ", ");
        try source.print(arena, "{d}", .{(index * 53) % 101});
    }
    try source.appendSlice(arena, "]\n");
    const svg = try expectRenderOk(arena, source.items, .{});
    // 100 bars plus the background rect.
    try testing.expectEqual(@as(usize, 101), mem.count(u8, svg, "<rect "));
    try testing.expectEqual(@as(usize, 100), mem.count(u8, svg, "<ellipse "));
    // Thinned category labels still include the first category.
    try testing.expect(mem.find(u8, svg, ">c0</text>") != null);
    try testing.expect(mem.find(u8, svg, ">c99</text>") == null);
}
