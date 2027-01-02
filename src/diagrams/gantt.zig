//! Gantt chart: parser, deterministic date scheduling, and layout.
//!
//! Syntax follows `mermaid@12.1.0` (`packages/mermaid/src/diagrams/gantt`):
//! `gantt`, optional `title` / `accTitle` / `accDescr`, `dateFormat`,
//! `axisFormat`, `tickInterval`, `excludes`, `includes`, `todayMarker`,
//! `inclusiveEndDates`, `topAxis`, `weekday`, `weekend`, `section`, `click`
//! (ignored) and task lines `name : [tags,] [id,] start, end-or-duration` with
//! tags `active`, `done`, `crit`, `milestone` and `vert`. Comments start with
//! `%%`. Frontmatter (when `parse` is called on an unstripped document) is
//! skipped.
//!
//! Scheduling is deterministic and UTC-only: dates use civil calendar
//! arithmetic with no libc, clock, or timezone database. Divergences from
//! Mermaid, all deliberate:
//! - Fields missing from a date fall back to 1970-01-01 00:00:00 UTC instead
//!   of the wall-clock date, so identical input always renders identical
//!   bytes. Unknown task references in `after` / `until` fall back to the Unix
//!   epoch for the same reason.
//! - `todayMarker` is parsed but never drawn (drawing it needs the wall clock).
//! - `displayMode: compact` (frontmatter) and `topAxis` are ignored; rows are
//!   always one task per row and the date axis is always at the top.
//! - `<br>` markup in task and section names becomes a space; labels are one
//!   line.
//! - The scheduler follows Mermaid's `checkTaskDates` loop for excluded days.
//!   It allows 200,000 day checks per task and 1,000,000 per chart.
//!   The next check returns `error.ExcludeLimit`.
//! - Fixed end dates written in any date format are treated as manual ends
//!   and are not pushed by `excludes`; Mermaid only detects `YYYY-MM-DD`.
//!
//! Lifetimes: `parse` builds a `Model` whose string slices borrow `text` or
//! point into `arena` (auto-generated task ids); `schedule` and `layout`
//! allocate their slices in `arena`. Keep `text` and the arena alive while the
//! model or a scene built from it is used. `scene`/`svg` own no memory.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const sort = std.sort;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");
const theme = @import("../theme.zig");

const ms_per_second: i64 = 1000;
const ms_per_minute: i64 = 60 * ms_per_second;
const ms_per_hour: i64 = 60 * ms_per_minute;
const ms_per_day: i64 = 24 * ms_per_hour;
const epoch_reference_ms: i64 = 0;
const min_year: i64 = -9999;
const max_year: i64 = 9999;
const max_duration_years: f64 = 10_000.0;
const max_duration_days: f64 = 3_650_000.0;
const max_duration_ms: f64 = 3.2e14;
const max_epoch_ms: i64 = 400_000_000_000_000;
const max_interval_step: i64 = 1_000_000;
const max_exclude_checks_per_task: u32 = 200_000;
const max_exclude_checks_per_chart: u32 = 1_000_000;
const max_excluded_scan_days: i64 = 2000;

const title_size_delta: f32 = 2;
const task_font_size: f32 = 13;
const section_font_size: f32 = 13;
const tick_font_size: f32 = 10;
const bar_height: f32 = 20;
const bar_gap: f32 = 8;
const row_height: f32 = bar_height + bar_gap;
const plot_width: f32 = 640;
const label_gap: f32 = 8;
const vert_line_height: f32 = 20;
const vert_lane_gap: f32 = 8;
const max_ticks: usize = 30;
const auto_tick_count: f64 = 10.0;

const grid_color = hex(0xD3D3D3);
const axis_color = hex(0xB0B0B0);
const done_fill = hex(0xD3D3D3);
const done_border = hex(0xA9A9A9);
const crit_fill = hex(0xFF6B6B);
const crit_border = hex(0xB71C1C);
const vert_line_color = hex(0x000080);
const muted_text = hex(0x666666);
const white = hex(0xFFFFFF);

const month_short = [_][]const u8{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};
const month_full = [_][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};
const weekday_short = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const weekday_full = [_][]const u8{
    "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
};

fn hex(rgb: u24) scene.Color {
    return .{
        .r = @intCast((rgb >> 16) & 0xFF),
        .g = @intCast((rgb >> 8) & 0xFF),
        .b = @intCast(rgb & 0xFF),
        .a = 1.0,
    };
}

pub const Section = struct {
    name: []const u8,
};

pub const Task = struct {
    name: []const u8,
    id: []const u8,
    section: u32,
    start_raw: ?[]const u8,
    end_raw: []const u8,
    active: bool,
    done: bool,
    crit: bool,
    milestone: bool,
    vert: bool,

    pub fn init(name: []const u8, id: []const u8, section: u32, end_raw: []const u8) Task {
        return .{
            .name = name,
            .id = id,
            .section = section,
            .end_raw = end_raw,
            .start_raw = null,
            .active = false,
            .done = false,
            .crit = false,
            .milestone = false,
            .vert = false,
        };
    }
};

pub const Model = struct {
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    date_format: []const u8,
    axis_format: []const u8,
    tick_interval: ?[]const u8,
    today_marker: ?[]const u8,
    inclusive_end_dates: bool,
    top_axis: bool,
    /// d3 week start for `tickInterval` weeks: 0 = Sunday .. 6 = Saturday.
    weekday_start: u8,
    /// First day of an excluded `weekends` run: 5 = Friday, 6 = Saturday.
    weekend_start: u8,
    excludes: []const []const u8,
    includes: []const []const u8,
    sections: []const Section,
    tasks: []const Task,

    pub const empty: Model = .{
        .title = null,
        .acc_title = null,
        .acc_descr = null,
        .date_format = "YYYY-MM-DD",
        .axis_format = "",
        .tick_interval = null,
        .today_marker = null,
        .inclusive_end_dates = false,
        .top_axis = false,
        .weekday_start = 0,
        .weekend_start = 6,
        .excludes = &.{},
        .includes = &.{},
        .sections = &.{},
        .tasks = &.{},
    };
};

pub const Scheduled = struct {
    start_ms: i64,
    end_ms: i64,
    /// End before excluded days pushed it out, for drawing the bar; null when
    /// none was recorded.
    render_end_ms: ?i64 = null,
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

const Builder = struct {
    title: ?[]const u8 = null,
    acc_title: ?[]const u8 = null,
    acc_descr: ?[]const u8 = null,
    date_format: []const u8 = "YYYY-MM-DD",
    axis_format: []const u8 = "",
    tick_interval: ?[]const u8 = null,
    today_marker: ?[]const u8 = null,
    inclusive_end_dates: bool = false,
    top_axis: bool = false,
    weekday_start: u8 = 0,
    weekend_start: u8 = 6,
    includes: std.ArrayList([]const u8) = .empty,
    excludes: std.ArrayList([]const u8) = .empty,
    include_set: std.StringHashMapUnmanaged(void) = .empty,
    exclude_set: std.StringHashMapUnmanaged(void) = .empty,
    sections: std.ArrayList(Section) = .empty,
    tasks: std.ArrayList(Task) = .empty,
    current_section: ?u32 = null,
    task_count: u32 = 0,
};

pub fn parse(arena: Allocator, text: []const u8) !Model {
    var b: Builder = .{};
    var lines: LineIterator = .{ .rest = text };
    var header_seen = false;
    var in_frontmatter = false;

    while (lines.next()) |raw_line| {
        if (!header_seen) {
            const raw_trimmed = mem.trim(u8, raw_line, " \t\r");
            if (in_frontmatter) {
                if (mem.eql(u8, raw_trimmed, "---")) in_frontmatter = false;
                continue;
            }
            if (mem.eql(u8, raw_trimmed, "---")) {
                in_frontmatter = true;
                continue;
            }
            const cleaned = mem.trim(u8, stripComment(raw_line), " \t\r");
            if (cleaned.len == 0) continue;
            if (!try parseHeaderLine(arena, cleaned, &b, &lines)) return error.InvalidSyntax;
            header_seen = true;
            continue;
        }
        const cleaned = mem.trim(u8, stripComment(raw_line), " \t\r");
        if (cleaned.len == 0) continue;
        try parseStatement(arena, cleaned, &b, &lines);
    }
    if (!header_seen) return error.InvalidSyntax;

    return .{
        .title = b.title,
        .acc_title = b.acc_title,
        .acc_descr = b.acc_descr,
        .date_format = b.date_format,
        .axis_format = b.axis_format,
        .tick_interval = b.tick_interval,
        .today_marker = b.today_marker,
        .inclusive_end_dates = b.inclusive_end_dates,
        .top_axis = b.top_axis,
        .weekday_start = b.weekday_start,
        .weekend_start = b.weekend_start,
        .includes = try b.includes.toOwnedSlice(arena),
        .excludes = try b.excludes.toOwnedSlice(arena),
        .sections = try b.sections.toOwnedSlice(arena),
        .tasks = try b.tasks.toOwnedSlice(arena),
    };
}

fn parseHeaderLine(
    arena: Allocator,
    line: []const u8,
    b: *Builder,
    lines: *LineIterator,
) !bool {
    const word = "gantt";
    if (line.len < word.len) return false;
    if (!std.ascii.eqlIgnoreCase(line[0..word.len], word)) return false;
    if (line.len > word.len) {
        const next = line[word.len];
        if (next != ' ' and next != '\t') return false;
        const rest = mem.trim(u8, line[word.len..], " \t");
        if (rest.len > 0) try parseStatement(arena, rest, b, lines);
    }
    return true;
}

fn parseStatement(
    arena: Allocator,
    line: []const u8,
    b: *Builder,
    lines: *LineIterator,
) !void {
    if (keywordRest(line, "dateFormat")) |rest| {
        const value = mem.trim(u8, rest, " \t");
        if (value.len > 0) b.date_format = value;
        return;
    }
    if (keywordRest(line, "axisFormat")) |rest| {
        b.axis_format = mem.trim(u8, rest, " \t");
        return;
    }
    if (keywordRest(line, "tickInterval")) |rest| {
        b.tick_interval = mem.trim(u8, rest, " \t");
        return;
    }
    if (keywordRest(line, "excludes")) |rest| {
        try mergeTokens(arena, &b.excludes, &b.exclude_set, rest);
        return;
    }
    if (keywordRest(line, "includes")) |rest| {
        try mergeTokens(arena, &b.includes, &b.include_set, rest);
        return;
    }
    if (keywordRest(line, "todayMarker")) |rest| {
        b.today_marker = mem.trim(u8, rest, " \t");
        return;
    }
    if (keywordRest(line, "title")) |rest| {
        const value = mem.trim(u8, rest, " \t");
        b.title = if (value.len == 0) null else value;
        return;
    }
    if (keywordRest(line, "section")) |rest| {
        const name = mem.trim(u8, rest, " \t");
        const index: u32 = @intCast(b.sections.items.len);
        try b.sections.append(arena, .{ .name = name });
        b.current_section = index;
        return;
    }
    if (keywordRest(line, "weekday")) |rest| {
        if (weekdayFromName(mem.trim(u8, rest, " \t"))) |day| b.weekday_start = day;
        return;
    }
    if (keywordRest(line, "weekend")) |rest| {
        const name = mem.trim(u8, rest, " \t");
        if (std.ascii.eqlIgnoreCase(name, "friday")) b.weekend_start = 5;
        if (std.ascii.eqlIgnoreCase(name, "saturday")) b.weekend_start = 6;
        return;
    }
    if (std.ascii.eqlIgnoreCase(line, "inclusiveEndDates")) {
        b.inclusive_end_dates = true;
        return;
    }
    if (std.ascii.eqlIgnoreCase(line, "topAxis")) {
        b.top_axis = true;
        return;
    }
    if (keywordRest(line, "click") != null) return;
    if (keywordRest(line, "accDescription") != null) return;
    if (accKeywordValue(line, "accTitle")) |value| {
        b.acc_title = if (value.len == 0) null else value;
        return;
    }
    if (accDescrBraceRest(line)) |first| {
        b.acc_descr = try parseAccDescrBlock(arena, first, lines);
        return;
    }
    if (accKeywordValue(line, "accDescr")) |value| {
        b.acc_descr = if (value.len == 0) null else value;
        return;
    }
    try parseTask(arena, line, b);
}

fn parseTask(arena: Allocator, line: []const u8, b: *Builder) !void {
    const colon = mem.findScalar(u8, line, ':') orelse return error.InvalidSyntax;
    const name = mem.trim(u8, line[0..colon], " \t");
    if (name.len == 0) return error.InvalidSyntax;

    var active = false;
    var done = false;
    var crit = false;
    var milestone = false;
    var vert = false;
    var data: [4][]const u8 = undefined;
    var data_count: usize = 0;
    var still_tags = true;

    var it = mem.splitScalar(u8, line[colon + 1 ..], ',');
    while (it.next()) |raw_field| {
        const field = mem.trim(u8, raw_field, " \t\r");
        if (still_tags) {
            if (mem.eql(u8, field, "active")) {
                active = true;
                continue;
            }
            if (mem.eql(u8, field, "done")) {
                done = true;
                continue;
            }
            if (mem.eql(u8, field, "crit")) {
                crit = true;
                continue;
            }
            if (mem.eql(u8, field, "milestone")) {
                milestone = true;
                continue;
            }
            if (mem.eql(u8, field, "vert")) {
                vert = true;
                continue;
            }
            still_tags = false;
        }
        if (data_count == data.len) return error.InvalidTask;
        data[data_count] = field;
        data_count += 1;
    }
    if (data_count == 0 or data_count > 3) return error.InvalidTask;

    var id: []const u8 = undefined;
    var start_raw: ?[]const u8 = null;
    var end_raw: []const u8 = undefined;
    if (data_count == 3) {
        id = data[0];
        start_raw = data[1];
        end_raw = data[2];
    } else {
        if (data[data_count - 1].len == 0) return error.InvalidTask;
        if (data_count == 2 and data[0].len == 0) return error.InvalidTask;
        b.task_count += 1;
        id = try arena.print("task{d}", .{b.task_count});
        start_raw = if (data_count == 2) data[0] else null;
        end_raw = data[data_count - 1];
    }

    const section: u32 = if (b.current_section) |current| current else blk: {
        try b.sections.append(arena, .{ .name = "" });
        b.current_section = 0;
        break :blk 0;
    };
    try b.tasks.append(arena, .{
        .name = name,
        .id = id,
        .section = section,
        .start_raw = start_raw,
        .end_raw = end_raw,
        .active = active,
        .done = done,
        .crit = crit,
        .milestone = milestone,
        .vert = vert,
    });
}

fn mergeTokens(
    arena: Allocator,
    list: *std.ArrayList([]const u8),
    set: *std.StringHashMapUnmanaged(void),
    rest: []const u8,
) !void {
    var it = mem.tokenizeAny(u8, rest, " \t,");
    while (it.next()) |token| {
        const lower = try lowercaseBorrow(arena, token);
        if (set.get(lower) != null) continue;
        try set.put(arena, lower, {});
        try list.append(arena, lower);
    }
}

fn lowercaseBorrow(arena: Allocator, value: []const u8) ![]const u8 {
    var has_upper = false;
    for (value) |byte| {
        if (std.ascii.isUpper(byte)) {
            has_upper = true;
            break;
        }
    }
    if (!has_upper) return value;
    const out = try arena.alloc(u8, value.len);
    for (value, 0..) |byte, i| out[i] = std.ascii.toLower(byte);
    return out;
}

fn parseAccDescrBlock(arena: Allocator, first: []const u8, lines: *LineIterator) !?[]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    const first_clean = mem.trim(u8, stripComment(first), " \t\r");
    if (mem.findScalar(u8, first_clean, '}')) |close| {
        const value = mem.trim(u8, first_clean[0..close], " \t\r");
        if (value.len > 0) try buffer.appendSlice(arena, value);
        return finishBlock(arena, &buffer);
    }
    if (first_clean.len > 0) try buffer.appendSlice(arena, first_clean);
    while (lines.next()) |raw_line| {
        const cleaned = mem.trim(u8, stripComment(raw_line), " \t\r");
        if (mem.findScalar(u8, cleaned, '}')) |close| {
            const tail = mem.trim(u8, cleaned[0..close], " \t\r");
            if (tail.len > 0) {
                if (buffer.items.len > 0) try buffer.append(arena, '\n');
                try buffer.appendSlice(arena, tail);
            }
            return finishBlock(arena, &buffer);
        }
        if (cleaned.len > 0) {
            if (buffer.items.len > 0) try buffer.append(arena, '\n');
            try buffer.appendSlice(arena, cleaned);
        }
    }
    return error.InvalidSyntax;
}

fn finishBlock(arena: Allocator, buffer: *std.ArrayList(u8)) !?[]const u8 {
    if (buffer.items.len == 0) return null;
    const value = try buffer.toOwnedSlice(arena);
    return value;
}

fn keywordRest(line: []const u8, word: []const u8) ?[]const u8 {
    if (line.len < word.len) return null;
    if (!std.ascii.eqlIgnoreCase(line[0..word.len], word)) return null;
    if (line.len == word.len) return "";
    const next = line[word.len];
    if (next != ' ' and next != '\t') return null;
    return line[word.len..];
}

fn accKeywordValue(line: []const u8, word: []const u8) ?[]const u8 {
    if (line.len <= word.len) return null;
    if (!std.ascii.eqlIgnoreCase(line[0..word.len], word)) return null;
    var i = word.len;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    if (i >= line.len or line[i] != ':') return null;
    return mem.trim(u8, line[i + 1 ..], " \t\r");
}

fn accDescrBraceRest(line: []const u8) ?[]const u8 {
    const word = "accDescr";
    if (line.len <= word.len) return null;
    if (!std.ascii.eqlIgnoreCase(line[0..word.len], word)) return null;
    var i = word.len;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    if (i >= line.len or line[i] != '{') return null;
    return line[i + 1 ..];
}

/// Drops a trailing `%%` comment that is not inside a quoted string.
fn stripComment(line: []const u8) []const u8 {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < line.len) {
        const byte = line[i];
        if (quote != 0) {
            if (byte == '\\') {
                i += 2;
                continue;
            }
            if (byte == quote) quote = 0;
            i += 1;
            continue;
        }
        if (byte == '"' or byte == '\'') {
            quote = byte;
            i += 1;
            continue;
        }
        if (byte == '%' and i + 1 < line.len and line[i + 1] == '%') return line[0..i];
        i += 1;
    }
    return line;
}

fn weekdayFromName(name: []const u8) ?u8 {
    const names = [_][]const u8{
        "sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday",
    };
    for (names, 0..) |candidate, index| {
        if (std.ascii.eqlIgnoreCase(name, candidate)) return @intCast(index);
    }
    return null;
}

// ---------------------------------------------------------------------------
// Civil date arithmetic
// ---------------------------------------------------------------------------

const CivilDate = struct {
    year: i64,
    month: u8,
    day: u8,
};

fn isLeapYear(year: i64) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

fn daysInMonth(year: i64, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeapYear(year)) 29 else 28,
        else => 0,
    };
}

fn daysFromCivil(year: i64, month: u8, day: u8) i64 {
    const y = year - @as(i64, if (month <= 2) 1 else 0);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = month;
    const doy = @divFloor(153 * (m + @as(i64, if (m > 2) -3 else 9)) + 2, 5) +
        @as(i64, day) - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn civilFromDays(days: i64) CivilDate {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(
        doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096),
        365,
    );
    var year = yoe + era * 400;
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = mp + @as(i64, if (mp < 10) 3 else -9);
    if (month <= 2) year += 1;
    return .{ .year = year, .month = @intCast(month), .day = @intCast(day) };
}

/// Weekday for a day number: 0 = Sunday .. 6 = Saturday. 1970-01-01 was a
/// Thursday.
fn dayOfWeek(day: i64) u8 {
    return @intCast(@mod(day + 4, 7));
}

fn ceilDiv(a: i64, b: i64) i64 {
    return -@divFloor(-a, b);
}

fn dayStartMs(year: i64, month: u8, day: u8) i64 {
    return daysFromCivil(year, month, day) * ms_per_day;
}

// ---------------------------------------------------------------------------
// Date parsing
// ---------------------------------------------------------------------------

const DateParts = struct {
    year: i64 = 1970,
    month: i64 = 1,
    day: i64 = 1,
    hour: i64 = 0,
    minute: i64 = 0,
    second: i64 = 0,
    millisecond: i64 = 0,
    afternoon: ?bool = null,
    offset_minutes: i64 = 0,
    has_offset: bool = false,
};

fn parseDateMs(value: []const u8, format: []const u8) error{InvalidDate}!i64 {
    const v = mem.trim(u8, value, " \t\r");
    const f = mem.trim(u8, format, " \t\r");
    if (v.len == 0) return error.InvalidDate;
    const fmt = if (f.len == 0) "YYYY-MM-DD" else f;
    if (mem.eql(u8, fmt, "X")) return parseEpochNumber(v, ms_per_second);
    if (mem.eql(u8, fmt, "x")) return parseEpochNumber(v, 1);

    var parts: DateParts = .{};
    if (parseByTemplate(v, fmt, &parts)) return partsToMs(parts);
    var fallback: DateParts = .{};
    if (parseIsoFallback(v, &fallback)) return partsToMs(fallback);
    return error.InvalidDate;
}

fn parseEpochNumber(value: []const u8, multiplier: i64) error{InvalidDate}!i64 {
    const n = std.fmt.parseInt(i64, value, 10) catch return error.InvalidDate;
    if (n > @divFloor(max_epoch_ms, multiplier)) return error.InvalidDate;
    if (n < @divFloor(-max_epoch_ms, multiplier)) return error.InvalidDate;
    return n * multiplier;
}

fn partsToMs(parts: DateParts) error{InvalidDate}!i64 {
    if (parts.year < min_year or parts.year > max_year) return error.InvalidDate;
    if (parts.month < 1 or parts.month > 12) return error.InvalidDate;
    if (parts.day < 1) return error.InvalidDate;
    if (parts.day > @as(i64, daysInMonth(parts.year, @intCast(parts.month)))) {
        return error.InvalidDate;
    }
    if (parts.hour < 0 or parts.hour > 23) return error.InvalidDate;
    if (parts.minute < 0 or parts.minute > 59) return error.InvalidDate;
    if (parts.second < 0 or parts.second > 59) return error.InvalidDate;
    if (parts.millisecond < 0 or parts.millisecond > 999) return error.InvalidDate;

    const days = daysFromCivil(parts.year, @intCast(parts.month), @intCast(parts.day));
    const local = days * ms_per_day + parts.hour * ms_per_hour +
        parts.minute * ms_per_minute + parts.second * ms_per_second + parts.millisecond;
    if (parts.has_offset) return local - parts.offset_minutes * ms_per_minute;
    return local;
}

const TemplateKind = enum { other, year, month, day, hour };

fn templateHasLowercaseY(template: []const u8) bool {
    var i: usize = 0;
    while (i < template.len) : (i += 1) {
        if (template[i] == '[') {
            while (i < template.len and template[i] != ']') : (i += 1) {}
            continue;
        }
        if (template[i] == 'y') return true;
    }
    return false;
}

fn parseByTemplate(input: []const u8, template: []const u8, parts: *DateParts) bool {
    var pos: usize = 0;
    var ti: usize = 0;
    var prev_kind: TemplateKind = .other;
    const lower_date = templateHasLowercaseY(template);

    while (ti < template.len) {
        const c = template[ti];
        if (c == '[') {
            const close = mem.findScalarPos(u8, template, ti + 1, ']') orelse return false;
            const literal = template[ti + 1 .. close];
            if (pos + literal.len > input.len) return false;
            if (!mem.eql(u8, input[pos .. pos + literal.len], literal)) return false;
            pos += literal.len;
            ti = close + 1;
            prev_kind = .other;
            continue;
        }
        if (!std.ascii.isAlphabetic(c)) {
            if (c == ' ' or c == '\t') {
                const before = pos;
                while (pos < input.len and
                    (input[pos] == ' ' or input[pos] == '\t')) : (pos += 1)
                {}
                if (pos == before) return false;
                while (ti < template.len and
                    (template[ti] == ' ' or template[ti] == '\t')) : (ti += 1)
                {}
                continue;
            }
            if (pos >= input.len or input[pos] != c) return false;
            pos += 1;
            ti += 1;
            continue;
        }

        var run_end = ti + 1;
        while (run_end < template.len and template[run_end] == c) : (run_end += 1) {}
        const run = run_end - ti;

        if (c == 'D' and run == 1 and run_end < template.len and template[run_end] == 'o') {
            const day = readOrdinalDay(input, &pos) orelse return false;
            parts.day = day;
            ti = run_end + 1;
            prev_kind = .day;
            continue;
        }

        if (c == 'Y' or c == 'y') {
            const value = if (run == 4)
                readDigits(input, &pos, 4, 4)
            else if (run == 2)
                readDigits(input, &pos, 2, 2)
            else
                readDigits(input, &pos, 1, 4);
            const year = value orelse return false;
            parts.year = if (run == 2) (if (year > 68) 1900 + year else 2000 + year) else year;
            prev_kind = .year;
            ti = run_end;
            continue;
        }
        const month_token = c == 'M' or
            (c == 'm' and (prev_kind == .year or (lower_date and prev_kind != .hour)));
        if (month_token) {
            if (run >= 3) {
                const word = readLetters(input, &pos);
                if (word.len == 0) return false;
                parts.month = monthFromWord(word, run == 3) orelse return false;
            } else {
                parts.month = readDigits(input, &pos, 1, 2) orelse return false;
            }
            prev_kind = .month;
            ti = run_end;
            continue;
        }
        if (c == 'm') {
            parts.minute = readDigits(input, &pos, 1, 2) orelse return false;
            prev_kind = .other;
            ti = run_end;
            continue;
        }
        if (c == 'D' or c == 'd') {
            if (run >= 3) {
                const word = readLetters(input, &pos);
                if (weekdayFromWord(word, run == 3) == null) return false;
            } else {
                parts.day = readDigits(input, &pos, 1, 2) orelse return false;
            }
            prev_kind = .day;
            ti = run_end;
            continue;
        }
        if (c == 'H' or c == 'h') {
            parts.hour = readDigits(input, &pos, 1, 2) orelse return false;
            prev_kind = .hour;
            ti = run_end;
            continue;
        }
        if (c == 's') {
            parts.second = readDigits(input, &pos, 1, 2) orelse return false;
            prev_kind = .other;
            ti = run_end;
            continue;
        }
        if (c == 'S') {
            if (run > 3) return false;
            const value = readDigits(input, &pos, run, run) orelse return false;
            parts.millisecond = switch (run) {
                1 => value * 100,
                2 => value * 10,
                else => value,
            };
            prev_kind = .other;
            ti = run_end;
            continue;
        }
        if (c == 'A' or c == 'a') {
            const word = readLetters(input, &pos);
            if (std.ascii.eqlIgnoreCase(word, "am")) {
                parts.afternoon = false;
            } else if (std.ascii.eqlIgnoreCase(word, "pm")) {
                parts.afternoon = true;
            } else {
                return false;
            }
            prev_kind = .other;
            ti = run_end;
            continue;
        }
        if (c == 'Z' or c == 'z') {
            if (c == 'z') return false;
            const offset = readTimezoneOffset(input, &pos) orelse return false;
            parts.offset_minutes = offset;
            parts.has_offset = true;
            prev_kind = .other;
            ti = run_end;
            continue;
        }
        if (c == 'X' or c == 'x') return false;

        // Unknown letters are literals, as in dayjs customParseFormat.
        if (pos >= input.len or input[pos] != c) return false;
        pos += 1;
        ti += 1;
        prev_kind = .other;
    }
    if (pos != input.len) return false;

    if (parts.afternoon) |afternoon| {
        if (afternoon) {
            if (parts.hour < 12) parts.hour += 12;
        } else if (parts.hour == 12) {
            parts.hour = 0;
        }
    }
    return true;
}

fn readDigits(input: []const u8, pos: *usize, min_digits: usize, max_digits: usize) ?i64 {
    var end = pos.*;
    var count: usize = 0;
    while (end < input.len and std.ascii.isDigit(input[end]) and count < max_digits) {
        end += 1;
        count += 1;
    }
    if (count < min_digits) return null;
    const value = std.fmt.parseInt(i64, input[pos.*..end], 10) catch return null;
    pos.* = end;
    return value;
}

fn readLetters(input: []const u8, pos: *usize) []const u8 {
    var end = pos.*;
    while (end < input.len and std.ascii.isAlphabetic(input[end])) : (end += 1) {}
    const word = input[pos.*..end];
    pos.* = end;
    return word;
}

fn readOrdinalDay(input: []const u8, pos: *usize) ?i64 {
    const day = readDigits(input, pos, 1, 2) orelse return null;
    const suffix = readLetters(input, pos);
    if (suffix.len != 2) return null;
    return day;
}

fn readTimezoneOffset(input: []const u8, pos: *usize) ?i64 {
    if (pos.* >= input.len) return null;
    if (input[pos.*] == 'Z') {
        pos.* += 1;
        return 0;
    }
    const sign_char = input[pos.*];
    if (sign_char != '+' and sign_char != '-') return null;
    pos.* += 1;
    const hours = readDigits(input, pos, 2, 2) orelse return null;
    var minutes: i64 = 0;
    if (pos.* < input.len and input[pos.*] == ':') pos.* += 1;
    if (pos.* < input.len and std.ascii.isDigit(input[pos.*])) {
        minutes = readDigits(input, pos, 2, 2) orelse return null;
    }
    if (hours > 23 or minutes > 59) return null;
    const total = hours * 60 + minutes;
    return if (sign_char == '-') -total else total;
}

fn monthFromWord(word: []const u8, short: bool) ?i64 {
    for (month_short, 0..) |name, index| {
        const candidate = if (short) name else month_full[index];
        if (std.ascii.eqlIgnoreCase(word, candidate)) return @intCast(index + 1);
    }
    return null;
}

fn weekdayFromWord(word: []const u8, short: bool) ?u8 {
    for (weekday_short, 0..) |name, index| {
        const candidate = if (short) name else weekday_full[index];
        if (std.ascii.eqlIgnoreCase(word, candidate)) return @intCast(index);
    }
    return null;
}

fn parseIsoFallback(input: []const u8, parts: *DateParts) bool {
    if (input.len == 0) return false;
    var nums: [3]i64 = .{ 0, 0, 0 };
    var lens: [3]usize = .{ 0, 0, 0 };
    var count: usize = 0;
    var segment_start: usize = 0;
    var i: usize = 0;
    while (i <= input.len) : (i += 1) {
        const at_end = i == input.len;
        const is_separator = !at_end and
            (input[i] == '-' or input[i] == '/' or input[i] == '.');
        if (!at_end and !is_separator) {
            if (!std.ascii.isDigit(input[i])) return false;
            continue;
        }
        const segment = input[segment_start..i];
        if (segment.len == 0 or segment.len > 4) return false;
        if (count == nums.len) return false;
        nums[count] = std.fmt.parseInt(i64, segment, 10) catch return false;
        lens[count] = segment.len;
        count += 1;
        segment_start = i + 1;
    }
    if (count == 0) return false;
    if (count == 1) {
        const n = nums[0];
        if (lens[0] <= 2) {
            parts.year = if (n > 68) 1900 + n else 2000 + n;
        } else {
            parts.year = n;
        }
        return true;
    }
    parts.year = nums[0];
    parts.month = nums[1];
    parts.day = if (count == 3) nums[2] else 1;
    return true;
}

// ---------------------------------------------------------------------------
// Durations
// ---------------------------------------------------------------------------

const DurationUnit = enum { ms, second, minute, hour, day, week, month, year };

const Duration = struct {
    value: f64,
    unit: DurationUnit,
};

fn parseDuration(raw: []const u8) ?Duration {
    const s = mem.trim(u8, raw, " \t\r");
    if (s.len < 2) return null;
    var i: usize = 0;
    var digits: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) digits += 1;
    if (digits == 0) return null;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
        if (i == frac_start) return null;
    }
    if (i >= s.len) return null;
    const number_text = s[0..i];
    const unit_text = s[i..];
    const unit: DurationUnit = if (mem.eql(u8, unit_text, "ms"))
        .ms
    else if (unit_text.len != 1)
        return null
    else switch (unit_text[0]) {
        's' => .second,
        'm' => .minute,
        'h' => .hour,
        'd' => .day,
        'w' => .week,
        'M' => .month,
        'y' => .year,
        else => return null,
    };
    const value = std.fmt.parseFloat(f64, number_text) catch return null;
    if (!math.isFinite(value) or value < 0) return null;
    return .{ .value = value, .unit = unit };
}

fn addDuration(start_ms: i64, value: f64, unit: DurationUnit) !i64 {
    switch (unit) {
        .ms, .second, .minute, .hour => {
            const factor: f64 = switch (unit) {
                .ms => 1.0,
                .second => 1000.0,
                .minute => 60_000.0,
                .hour => 3_600_000.0,
                else => unreachable,
            };
            const delta_f = @round(value * factor);
            if (!math.isFinite(delta_f) or @abs(delta_f) > max_duration_ms) {
                return error.DurationOutOfRange;
            }
            return addMs(start_ms, @intFromFloat(delta_f));
        },
        .day, .week => {
            const days_f = @round(value * (if (unit == .week) @as(f64, 7.0) else @as(f64, 1.0)));
            if (!math.isFinite(days_f) or @abs(days_f) > max_duration_days) {
                return error.DurationOutOfRange;
            }
            const days: i64 = @intFromFloat(days_f);
            return addMs(start_ms, days * ms_per_day);
        },
        .month, .year => return addCalendarDuration(start_ms, value, unit == .year),
    }
}

fn addMs(a: i64, b: i64) !i64 {
    const result = @addWithOverflow(a, b);
    if (result[1] != 0) return error.DurationOutOfRange;
    return result[0];
}

fn addCalendarDuration(start_ms: i64, value: f64, years: bool) !i64 {
    const whole = @round(value);
    if (!math.isFinite(whole) or @abs(whole) > max_duration_years) {
        return error.DurationOutOfRange;
    }
    const amount: i64 = @intFromFloat(whole);
    const day = @divFloor(start_ms, ms_per_day);
    const time_of_day = start_ms - day * ms_per_day;
    const civil = civilFromDays(day);
    var year = civil.year;
    var month: i64 = civil.month;
    if (years) {
        year += amount;
    } else {
        const month_index = year * 12 + (month - 1) + amount;
        year = @divFloor(month_index, 12);
        month = @mod(month_index, 12) + 1;
    }
    if (year < -2.0 * max_duration_years or year > 2.0 * max_duration_years) {
        return error.DurationOutOfRange;
    }
    const month_day_limit: i64 = daysInMonth(year, @intCast(month));
    const clamped_day: u8 = @intCast(@min(@as(i64, civil.day), month_day_limit));
    const new_day = daysFromCivil(year, @intCast(month), clamped_day);
    return addMs(new_day * ms_per_day, time_of_day);
}

// ---------------------------------------------------------------------------
// Scheduling
// ---------------------------------------------------------------------------

const TaskState = enum { pending, done };

const ExcludeConfig = struct {
    weekday_excluded: [7]bool = .{ false, false, false, false, false, false, false },
    excluded_days: []const i64 = &.{},
    included_days: []const i64 = &.{},

    fn canExclude(self: *const ExcludeConfig) bool {
        if (self.excluded_days.len > 0) return true;
        for (self.weekday_excluded) |flag| {
            if (flag) return true;
        }
        return false;
    }

    fn isInvalidDay(self: *const ExcludeConfig, day: i64) bool {
        if (sort.binarySearch(i64, self.included_days, day, orderDay) != null) return false;
        return self.weekday_excluded[dayOfWeek(day)] or
            sort.binarySearch(i64, self.excluded_days, day, orderDay) != null;
    }

    fn orderDay(day: i64, item: i64) math.Order {
        return math.order(day, item);
    }
};

fn buildExcludeConfig(arena: Allocator, model: Model) !ExcludeConfig {
    var cfg: ExcludeConfig = .{};
    var excluded: std.ArrayList(i64) = .empty;
    for (model.excludes) |token| {
        if (mem.eql(u8, token, "weekends")) {
            cfg.weekday_excluded[model.weekend_start] = true;
            cfg.weekday_excluded[(model.weekend_start + 1) % 7] = true;
            continue;
        }
        if (weekdayFromName(token)) |day| {
            cfg.weekday_excluded[day] = true;
            continue;
        }
        if (try parseExcludeDate(model, token)) |ms| {
            try excluded.append(arena, @divFloor(ms, ms_per_day));
        }
    }
    var included: std.ArrayList(i64) = .empty;
    for (model.includes) |token| {
        if (try parseExcludeDate(model, token)) |ms| {
            try included.append(arena, @divFloor(ms, ms_per_day));
        }
    }
    // Different spellings can name the same day. Only membership matters.
    mem.sortUnstable(i64, excluded.items, {}, sort.asc(i64));
    mem.sortUnstable(i64, included.items, {}, sort.asc(i64));
    cfg.excluded_days = excluded.items;
    cfg.included_days = included.items;
    return cfg;
}

fn parseExcludeDate(model: Model, token: []const u8) !?i64 {
    if (parseDateMs(token, model.date_format)) |ms| return ms else |_| {}
    if (parseDateMs(token, "YYYY-MM-DD")) |ms| return ms else |_| {}
    return null;
}

pub fn schedule(arena: Allocator, model: Model) ![]const Scheduled {
    const cfg = try buildExcludeConfig(arena, model);
    return scheduleWithConfig(arena, model, cfg);
}

fn scheduleWithConfig(arena: Allocator, model: Model, cfg: ExcludeConfig) ![]const Scheduled {
    const count = model.tasks.len;
    if (count == 0) return &.{};

    var by_id: std.StringHashMapUnmanaged(u32) = .empty;
    for (model.tasks, 0..) |task, index| {
        try by_id.put(arena, task.id, @intCast(index));
    }
    const states = try arena.alloc(TaskState, count);
    @memset(states, .pending);
    const out = try arena.alloc(Scheduled, count);

    var budget = max_exclude_checks_per_chart;
    var remaining = count;
    var passes: usize = 0;
    while (remaining > 0) {
        if (passes > count) return error.DependencyCycle;
        var progress = false;
        for (0..count) |index| {
            if (states[index] == .done) continue;
            const result = try tryScheduleTask(&model, &by_id, &cfg, &budget, states, out, index);
            if (result) |scheduled| {
                out[index] = scheduled;
                states[index] = .done;
                remaining -= 1;
                progress = true;
            }
        }
        if (!progress) return error.DependencyCycle;
        passes += 1;
    }
    return out;
}

fn tryScheduleTask(
    model: *const Model,
    by_id: *const std.StringHashMapUnmanaged(u32),
    cfg: *const ExcludeConfig,
    budget: *u32,
    states: []const TaskState,
    out: []const Scheduled,
    index: usize,
) !?Scheduled {
    const start_ms = (try resolveStart(model, by_id, states, out, index)) orelse return null;
    const end_result = (try resolveEnd(model, index, start_ms, by_id, states, out)) orelse {
        return null;
    };
    var end_ms = end_result.ms;
    var render_end_ms: ?i64 = null;
    if (!end_result.manual and model.excludes.len > 0 and cfg.canExclude()) {
        const adjusted = try adjustForExcludes(cfg, budget, start_ms, end_ms);
        end_ms = adjusted.end_ms;
        render_end_ms = adjusted.render_end_ms;
    }
    return .{ .start_ms = start_ms, .end_ms = end_ms, .render_end_ms = render_end_ms };
}

fn keywordArgsPrefix(line: []const u8, word: []const u8) ?[]const u8 {
    if (line.len <= word.len) return null;
    if (!std.ascii.eqlIgnoreCase(line[0..word.len], word)) return null;
    const next = line[word.len];
    if (next != ' ' and next != '\t') return null;
    return mem.trim(u8, line[word.len..], " \t");
}

fn resolveStart(
    model: *const Model,
    by_id: *const std.StringHashMapUnmanaged(u32),
    states: []const TaskState,
    out: []const Scheduled,
    index: usize,
) !?i64 {
    const task = model.tasks[index];
    const raw = task.start_raw orelse {
        if (index == 0) return epoch_reference_ms;
        if (states[index - 1] != .done) return null;
        return out[index - 1].end_ms;
    };
    const trimmed = mem.trim(u8, raw, " \t\r");
    if (keywordArgsPrefix(trimmed, "after")) |rest| {
        var latest: ?i64 = null;
        var it = mem.tokenizeAny(u8, rest, " \t,");
        while (it.next()) |id| {
            const ref = by_id.get(id) orelse continue;
            if (states[ref] != .done) return null;
            const end = out[ref].end_ms;
            latest = if (latest) |value| @max(value, end) else end;
        }
        return latest orelse epoch_reference_ms;
    }
    const value = try parseDateMs(trimmed, model.date_format);
    return value;
}

const EndResult = struct {
    ms: i64,
    manual: bool,
};

fn resolveEnd(
    model: *const Model,
    index: usize,
    start_ms: i64,
    by_id: *const std.StringHashMapUnmanaged(u32),
    states: []const TaskState,
    out: []const Scheduled,
) !?EndResult {
    const raw = mem.trim(u8, model.tasks[index].end_raw, " \t\r");
    if (keywordArgsPrefix(raw, "until")) |rest| {
        var earliest: ?i64 = null;
        var it = mem.tokenizeAny(u8, rest, " \t,");
        while (it.next()) |id| {
            const ref = by_id.get(id) orelse continue;
            if (states[ref] != .done) return null;
            const start = out[ref].start_ms;
            earliest = if (earliest) |value| @min(value, start) else start;
        }
        return .{ .ms = earliest orelse epoch_reference_ms, .manual = false };
    }
    if (parseDateMs(raw, model.date_format)) |ms| {
        const end_ms = if (model.inclusive_end_dates) try addMs(ms, ms_per_day) else ms;
        return .{ .ms = end_ms, .manual = true };
    } else |_| {}
    if (parseDuration(raw)) |duration| {
        return .{ .ms = try addDuration(start_ms, duration.value, duration.unit), .manual = false };
    }
    return .{ .ms = start_ms, .manual = false };
}

const ExcludeResult = struct {
    end_ms: i64,
    render_end_ms: ?i64,
};

fn adjustForExcludes(
    cfg: *const ExcludeConfig,
    budget: *u32,
    start_ms: i64,
    end_ms: i64,
) !ExcludeResult {
    if (end_ms < start_ms) return .{ .end_ms = end_ms, .render_end_ms = null };
    var end = end_ms;
    var cursor = start_ms + ms_per_day;
    var render_end: ?i64 = null;
    var invalid = false;
    const limit = @min(max_exclude_checks_per_task, budget.*);
    var checks: u32 = 0;
    while (cursor <= end) {
        if (checks == limit) return error.ExcludeLimit;
        checks += 1;
        if (!invalid) render_end = end;
        invalid = cfg.isInvalidDay(@divFloor(cursor, ms_per_day));
        if (invalid) end += ms_per_day;
        cursor += ms_per_day;
    }
    budget.* -= checks;
    return .{ .end_ms = end, .render_end_ms = render_end };
}

// ---------------------------------------------------------------------------
// Time axis ticks and formatting
// ---------------------------------------------------------------------------

const TickUnit = enum { millisecond, second, minute, hour, day, week, month, year };

const TickSpec = struct {
    unit: TickUnit,
    step: i64,
};

const TickLadderEntry = struct {
    spec: TickSpec,
    approx_ms: i64,
};

const tick_ladder = [_]TickLadderEntry{
    .{ .spec = .{ .unit = .second, .step = 1 }, .approx_ms = 1 * ms_per_second },
    .{ .spec = .{ .unit = .second, .step = 5 }, .approx_ms = 5 * ms_per_second },
    .{ .spec = .{ .unit = .second, .step = 15 }, .approx_ms = 15 * ms_per_second },
    .{ .spec = .{ .unit = .second, .step = 30 }, .approx_ms = 30 * ms_per_second },
    .{ .spec = .{ .unit = .minute, .step = 1 }, .approx_ms = 1 * ms_per_minute },
    .{ .spec = .{ .unit = .minute, .step = 5 }, .approx_ms = 5 * ms_per_minute },
    .{ .spec = .{ .unit = .minute, .step = 15 }, .approx_ms = 15 * ms_per_minute },
    .{ .spec = .{ .unit = .minute, .step = 30 }, .approx_ms = 30 * ms_per_minute },
    .{ .spec = .{ .unit = .hour, .step = 1 }, .approx_ms = 1 * ms_per_hour },
    .{ .spec = .{ .unit = .hour, .step = 3 }, .approx_ms = 3 * ms_per_hour },
    .{ .spec = .{ .unit = .hour, .step = 6 }, .approx_ms = 6 * ms_per_hour },
    .{ .spec = .{ .unit = .hour, .step = 12 }, .approx_ms = 12 * ms_per_hour },
    .{ .spec = .{ .unit = .day, .step = 1 }, .approx_ms = 1 * ms_per_day },
    .{ .spec = .{ .unit = .day, .step = 2 }, .approx_ms = 2 * ms_per_day },
    .{ .spec = .{ .unit = .week, .step = 1 }, .approx_ms = 7 * ms_per_day },
    .{ .spec = .{ .unit = .month, .step = 1 }, .approx_ms = 30 * ms_per_day },
    .{ .spec = .{ .unit = .month, .step = 3 }, .approx_ms = 91 * ms_per_day },
    .{ .spec = .{ .unit = .year, .step = 1 }, .approx_ms = 365 * ms_per_day },
};

fn computeTicks(arena: Allocator, model: Model, start_ms: i64, stop_ms: i64) ![]const i64 {
    if (stop_ms <= start_ms) {
        const one = try arena.alloc(i64, 1);
        one[0] = start_ms;
        return one;
    }
    if (model.tick_interval) |raw| {
        if (parseTickInterval(raw)) |spec| {
            if (try collectTicks(arena, spec, model, start_ms, stop_ms, max_ticks)) |ticks| {
                return ticks;
            }
        }
    }
    const spec = autoTickSpec(stop_ms - start_ms);
    const ticks = (try collectTicks(arena, spec, model, start_ms, stop_ms, max_ticks)) orelse {
        return error.TooManyTicks;
    };
    return ticks;
}

fn parseTickInterval(raw: []const u8) ?TickSpec {
    const s = mem.trim(u8, raw, " \t\r");
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
    if (i == 0 or i == s.len or s[0] == '0') return null;
    const count = std.fmt.parseInt(i64, s[0..i], 10) catch return null;
    if (count <= 0 or count > max_interval_step) return null;
    const unit_name = s[i..];
    const unit: TickUnit = if (mem.eql(u8, unit_name, "millisecond"))
        .millisecond
    else if (mem.eql(u8, unit_name, "second"))
        .second
    else if (mem.eql(u8, unit_name, "minute"))
        .minute
    else if (mem.eql(u8, unit_name, "hour"))
        .hour
    else if (mem.eql(u8, unit_name, "day"))
        .day
    else if (mem.eql(u8, unit_name, "week"))
        .week
    else if (mem.eql(u8, unit_name, "month"))
        .month
    else
        return null;
    return .{ .unit = unit, .step = count };
}

fn autoTickSpec(span_ms: i64) TickSpec {
    const span_f: f64 = @floatFromInt(span_ms);
    const target = span_f / auto_tick_count;
    var index: usize = 0;
    while (index < tick_ladder.len) : (index += 1) {
        const approx: f64 = @floatFromInt(tick_ladder[index].approx_ms);
        if (approx > target) break;
    }
    if (index == tick_ladder.len) {
        const year_ms: f64 = @floatFromInt(365 * ms_per_day);
        return .{ .unit = .year, .step = niceStep(span_f / year_ms / auto_tick_count) };
    }
    if (index == 0) {
        return .{ .unit = .millisecond, .step = niceStep(target) };
    }
    const prev: f64 = @floatFromInt(tick_ladder[index - 1].approx_ms);
    const next: f64 = @floatFromInt(tick_ladder[index].approx_ms);
    if (target / prev < next / target) return tick_ladder[index - 1].spec;
    return tick_ladder[index].spec;
}

fn niceStep(raw: f64) i64 {
    if (!math.isFinite(raw) or raw <= 1.0) return 1;
    var power: f64 = 1.0;
    while (power * 10.0 <= raw and power < 1.0e15) power *= 10.0;
    const ratio = raw / power;
    var factor: f64 = 1.0;
    if (ratio >= @sqrt(50.0)) {
        factor = 10.0;
    } else if (ratio >= @sqrt(10.0)) {
        factor = 5.0;
    } else if (ratio >= @sqrt(2.0)) {
        factor = 2.0;
    }
    const step_f = power * factor;
    if (step_f >= 1.0e15) return 1_000_000_000_000_000;
    const value: i64 = @intFromFloat(@round(step_f));
    return if (value < 1) 1 else value;
}

fn collectTicks(
    arena: Allocator,
    spec: TickSpec,
    model: Model,
    start_ms: i64,
    stop_ms: i64,
    limit: usize,
) !?[]const i64 {
    if (spec.step <= 0) return null;
    var list: std.ArrayList(i64) = .empty;
    const complete = switch (spec.unit) {
        .millisecond => try collectFixed(
            arena,
            &list,
            start_ms,
            stop_ms,
            0,
            spec.step,
            limit,
        ),
        .second => try collectFixed(
            arena,
            &list,
            start_ms,
            stop_ms,
            0,
            spec.step * ms_per_second,
            limit,
        ),
        .minute => try collectFixed(
            arena,
            &list,
            start_ms,
            stop_ms,
            0,
            spec.step * ms_per_minute,
            limit,
        ),
        .hour => try collectFixed(
            arena,
            &list,
            start_ms,
            stop_ms,
            0,
            spec.step * ms_per_hour,
            limit,
        ),
        .day => try collectFixed(
            arena,
            &list,
            start_ms,
            stop_ms,
            0,
            spec.step * ms_per_day,
            limit,
        ),
        .week => try collectFixed(
            arena,
            &list,
            start_ms,
            stop_ms,
            (@as(i64, model.weekday_start) - 4) * ms_per_day,
            spec.step * 7 * ms_per_day,
            limit,
        ),
        .month => try collectMonths(arena, &list, start_ms, stop_ms, spec.step, limit),
        .year => try collectYears(arena, &list, start_ms, stop_ms, spec.step, limit),
    };
    if (!complete) return null;
    if (list.items.len == 0) return null;
    const ticks = try list.toOwnedSlice(arena);
    return ticks;
}

fn collectFixed(
    arena: Allocator,
    list: *std.ArrayList(i64),
    start_ms: i64,
    stop_ms: i64,
    base_ms: i64,
    step_ms: i64,
    limit: usize,
) !bool {
    if (step_ms <= 0) return false;
    const index = ceilDiv(start_ms - base_ms, step_ms);
    var tick = base_ms + index * step_ms;
    while (tick <= stop_ms) {
        if (list.items.len >= limit) return false;
        try list.append(arena, tick);
        tick += step_ms;
    }
    return true;
}

fn collectMonths(
    arena: Allocator,
    list: *std.ArrayList(i64),
    start_ms: i64,
    stop_ms: i64,
    step_months: i64,
    limit: usize,
) !bool {
    const civil = civilFromDays(@divFloor(start_ms, ms_per_day));
    const total = civil.year * 12 + (civil.month - 1);
    var index = ceilDiv(total, step_months) * step_months;
    while (true) {
        const year = @divFloor(index, 12);
        const month = @mod(index, 12) + 1;
        const tick = dayStartMs(year, @intCast(month), 1);
        if (tick > stop_ms) break;
        if (tick >= start_ms) {
            if (list.items.len >= limit) return false;
            try list.append(arena, tick);
        }
        index += step_months;
    }
    return true;
}

fn collectYears(
    arena: Allocator,
    list: *std.ArrayList(i64),
    start_ms: i64,
    stop_ms: i64,
    step_years: i64,
    limit: usize,
) !bool {
    const civil = civilFromDays(@divFloor(start_ms, ms_per_day));
    var year = ceilDiv(civil.year, step_years) * step_years;
    while (true) {
        const tick = dayStartMs(year, 1, 1);
        if (tick > stop_ms) break;
        if (tick >= start_ms) {
            if (list.items.len >= limit) return false;
            try list.append(arena, tick);
        }
        year += step_years;
    }
    return true;
}

const PadMode = enum { default, none, space, zero };

fn formatAxis(arena: Allocator, spec: []const u8, ms: i64) ![]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < spec.len) {
        const c = spec[i];
        if (c != '%') {
            try buffer.append(arena, c);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= spec.len) {
            try buffer.append(arena, '%');
            break;
        }
        var pad_mode: PadMode = .default;
        switch (spec[i]) {
            '-' => {
                pad_mode = .none;
                i += 1;
            },
            '_' => {
                pad_mode = .space;
                i += 1;
            },
            '0' => {
                pad_mode = .zero;
                i += 1;
            },
            else => {},
        }
        if (i >= spec.len) break;
        const directive = spec[i];
        i += 1;
        try appendAxisDirective(arena, &buffer, directive, pad_mode, ms);
    }
    const value = try buffer.toOwnedSlice(arena);
    return value;
}

const AxisFields = struct {
    year: i64,
    month: u8,
    day: u8,
    weekday: u8,
    hour: u8,
    minute: u8,
    second: u8,
    millisecond: u16,
};

fn axisFields(ms: i64) AxisFields {
    const days = @divFloor(ms, ms_per_day);
    const time_of_day = ms - days * ms_per_day;
    const civil = civilFromDays(days);
    const hour: u8 = @intCast(@divFloor(time_of_day, ms_per_hour));
    const rem_hour = time_of_day - @as(i64, hour) * ms_per_hour;
    const minute: u8 = @intCast(@divFloor(rem_hour, ms_per_minute));
    const rem_minute = rem_hour - @as(i64, minute) * ms_per_minute;
    const second: u8 = @intCast(@divFloor(rem_minute, ms_per_second));
    const millisecond: u16 = @intCast(rem_minute - @as(i64, second) * ms_per_second);
    return .{
        .year = civil.year,
        .month = civil.month,
        .day = civil.day,
        .weekday = dayOfWeek(days),
        .hour = hour,
        .minute = minute,
        .second = second,
        .millisecond = millisecond,
    };
}

fn appendAxisDirective(
    arena: Allocator,
    buffer: *std.ArrayList(u8),
    directive: u8,
    pad_mode: PadMode,
    ms: i64,
) !void {
    const fields = axisFields(ms);
    const pad_byte: u8 = switch (pad_mode) {
        .none => 0,
        .space => ' ',
        .zero => '0',
        .default => if (directive == 'e') ' ' else '0',
    };
    switch (directive) {
        'Y' => try appendPadded(arena, buffer, fields.year, 4, pad_byte),
        'y' => try appendPadded(arena, buffer, @mod(fields.year, 100), 2, pad_byte),
        'm' => try appendPadded(arena, buffer, fields.month, 2, pad_byte),
        'd' => try appendPadded(arena, buffer, fields.day, 2, pad_byte),
        'e' => try appendPadded(arena, buffer, fields.day, 2, pad_byte),
        'H' => try appendPadded(arena, buffer, fields.hour, 2, pad_byte),
        'I' => {
            const hour = fields.hour % 12;
            try appendPadded(arena, buffer, if (hour == 0) 12 else hour, 2, pad_byte);
        },
        'M' => try appendPadded(arena, buffer, fields.minute, 2, pad_byte),
        'S' => try appendPadded(arena, buffer, fields.second, 2, pad_byte),
        'b' => try buffer.appendSlice(arena, month_short[@as(usize, fields.month - 1)]),
        'B' => try buffer.appendSlice(arena, month_full[@as(usize, fields.month - 1)]),
        'a' => try buffer.appendSlice(arena, weekday_short[fields.weekday]),
        'A' => try buffer.appendSlice(arena, weekday_full[fields.weekday]),
        'p' => try buffer.appendSlice(arena, if (fields.hour >= 12) "PM" else "AM"),
        'j' => {
            const day_of_year = daysFromCivil(fields.year, fields.month, fields.day) -
                daysFromCivil(fields.year, 1, 1) + 1;
            try appendPadded(arena, buffer, day_of_year, 3, pad_byte);
        },
        's' => try appendPadded(arena, buffer, @divFloor(ms, ms_per_second), 1, 0),
        'q' => try appendPadded(
            arena,
            buffer,
            @divFloor(@as(i64, fields.month) - 1, 3) + 1,
            1,
            0,
        ),
        'u' => try appendPadded(
            arena,
            buffer,
            if (fields.weekday == 0) @as(i64, 7) else @as(i64, fields.weekday),
            1,
            0,
        ),
        'w' => try appendPadded(arena, buffer, fields.weekday, 1, 0),
        '%' => try buffer.append(arena, '%'),
        else => try buffer.append(arena, directive),
    }
}

fn appendPadded(
    arena: Allocator,
    buffer: *std.ArrayList(u8),
    value: i64,
    width: usize,
    pad: u8,
) !void {
    const negative = value < 0;
    const magnitude: u64 = @intCast(if (negative) -value else value);
    var digits: [24]u8 = undefined;
    var start: usize = digits.len;
    var n = magnitude;
    if (n == 0) {
        start -= 1;
        digits[start] = '0';
    }
    while (n > 0) : (n /= 10) {
        start -= 1;
        digits[start] = '0' + @as(u8, @intCast(n % 10));
    }
    const slice = digits[start..];
    if (negative) try buffer.append(arena, '-');
    if (pad != 0 and slice.len < width) {
        var fill = width - slice.len;
        while (fill > 0) : (fill -= 1) try buffer.append(arena, pad);
    }
    try buffer.appendSlice(arena, slice);
}

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------

const TextLabel = struct {
    text: []const u8,
    width: f32,
};

const SectionRun = struct {
    section: u32,
    first_row: u32,
    row_count: u32,
};

const Rows = struct {
    row_tasks: []const u32,
    runs: []const SectionRun,
    has_named: bool,
    row_count: usize,
};

const BarPlan = struct {
    x0: f32,
    x1: f32,
    label_x: f32,
    inside: bool,
};

const VertPlan = struct {
    task: u32,
    vx: f32,
    cx: f32,
    lane: u32,
};

const ExcludeRun = struct {
    x0: f32,
    x1: f32,
};

const Frame = struct {
    left: f32,
    right_plot: f32,
    right_pad: f32,
    plot_top: f32,
    plot_bottom: f32,
    span_start: i64,
    scale: f64,
    plot_width: f32,

    fn x(self: Frame, t: i64) f32 {
        if (self.scale == 0) return self.left + self.plot_width / 2.0;
        const rel: f64 = @floatFromInt(t - self.span_start);
        const raw: f32 = self.left + @as(f32, @floatCast(rel * self.scale));
        return @min(@max(raw, self.left), self.left + self.plot_width);
    }
};

const Plan = struct {
    frame: Frame,
    width: f32,
    height: f32,
    title_y: f32,
    tick_label_y: f32,
    labels: []const TextLabel,
    rows: Rows,
    run_labels: []const TextLabel,
    ticks: []const i64,
    tick_labels: []const TextLabel,
    bars: []const BarPlan,
    verts: []const VertPlan,
    excluded: []const ExcludeRun,
};

const Span = struct {
    start: i64,
    stop: i64,
};

const BarPlanResult = struct {
    bars: []const BarPlan,
    extent: f32,
};

const VertPlanResult = struct {
    verts: []const VertPlan,
    lanes: usize,
    extent: f32,
};

fn sectionName(model: Model, index: u32) []const u8 {
    if (index < model.sections.len) return model.sections[index].name;
    return "";
}

fn computeSpan(scheduled: []const Scheduled) Span {
    var start = scheduled[0].start_ms;
    var stop = @max(scheduled[0].end_ms, scheduled[0].start_ms);
    for (scheduled[1..]) |item| {
        start = @min(start, item.start_ms);
        stop = @max(stop, @max(item.end_ms, item.start_ms));
    }
    return .{ .start = start, .stop = stop };
}

fn oneLineLabel(arena: Allocator, raw: []const u8) ![]const u8 {
    if (!hasLabelSpecial(raw)) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '<') {
            if (matchBreakTag(raw, i)) |end| {
                try out.append(arena, ' ');
                i = end;
                continue;
            }
        }
        const byte = raw[i];
        try out.append(arena, if (byte == '\n' or byte == '\r' or byte == '\t') ' ' else byte);
        i += 1;
    }
    const value = try out.toOwnedSlice(arena);
    return value;
}

fn hasLabelSpecial(raw: []const u8) bool {
    for (raw) |byte| {
        if (byte == '<' or byte == '\n' or byte == '\r' or byte == '\t') return true;
    }
    return false;
}

fn matchBreakTag(raw: []const u8, start: usize) ?usize {
    if (start + 3 > raw.len) return null;
    if (!std.ascii.eqlIgnoreCase(raw[start + 1 .. start + 3], "br")) return null;
    var i = start + 3;
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) : (i += 1) {}
    if (i < raw.len and raw[i] == '/') i += 1;
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) : (i += 1) {}
    if (i < raw.len and raw[i] == '>') return i + 1;
    return null;
}

fn measureTaskLabels(arena: Allocator, model: Model, opts: Options) ![]const TextLabel {
    const labels = try arena.alloc(TextLabel, model.tasks.len);
    for (model.tasks, 0..) |task, index| {
        const text = try oneLineLabel(arena, task.name);
        labels[index] = .{
            .text = text,
            .width = opts.measurer.width(text, task_font_size, .{}),
        };
    }
    return labels;
}

fn buildRows(arena: Allocator, model: Model) !Rows {
    var row_tasks: std.ArrayList(u32) = .empty;
    var runs: std.ArrayList(SectionRun) = .empty;
    for (model.tasks, 0..) |task, index| {
        if (task.vert) continue;
        const row: u32 = @intCast(row_tasks.items.len);
        try row_tasks.append(arena, @intCast(index));
        if (runs.items.len > 0) {
            const last = &runs.items[runs.items.len - 1];
            if (last.section == task.section) {
                last.row_count += 1;
                continue;
            }
        }
        try runs.append(arena, .{
            .section = task.section,
            .first_row = row,
            .row_count = 1,
        });
    }
    var has_named = false;
    for (runs.items) |run| {
        if (sectionName(model, run.section).len > 0) has_named = true;
    }
    const row_count = row_tasks.items.len;
    return .{
        .row_tasks = try row_tasks.toOwnedSlice(arena),
        .runs = try runs.toOwnedSlice(arena),
        .has_named = has_named,
        .row_count = row_count,
    };
}

fn planBars(
    arena: Allocator,
    model: Model,
    scheduled: []const Scheduled,
    labels: []const TextLabel,
    row_tasks: []const u32,
    frame: Frame,
) !BarPlanResult {
    const bars = try arena.alloc(BarPlan, row_tasks.len);
    var extent: f32 = frame.right_plot;
    for (row_tasks, 0..) |task_index, row| {
        const task = model.tasks[task_index];
        const item = scheduled[task_index];
        const label = labels[task_index];
        const start_x = frame.x(item.start_ms);
        const end_t: i64 = if (task.milestone)
            item.end_ms
        else
            item.render_end_ms orelse item.end_ms;
        const end_x = frame.x(end_t);
        var x0 = start_x;
        var x1 = end_x;
        var inside = false;
        if (task.milestone) {
            const mid = start_x + (end_x - start_x) / 2.0;
            x0 = mid - bar_height / 2.0;
            x1 = mid + bar_height / 2.0;
        } else {
            x1 = @max(end_x, x0 + 2.0);
            inside = label.width + 2.0 * label_gap <= x1 - x0;
        }
        var label_x: f32 = undefined;
        if (inside) {
            label_x = (x0 + x1) / 2.0;
        } else {
            const right_x = x1 + label_gap + label.width / 2.0;
            const left_x = x0 - label_gap - label.width / 2.0;
            const fits_right = right_x + label.width / 2.0 <= frame.right_plot + frame.right_pad;
            const fits_left = left_x - label.width / 2.0 >= frame.left;
            if (fits_right or !fits_left) {
                label_x = right_x;
            } else {
                label_x = left_x;
            }
            extent = @max(extent, label_x + label.width / 2.0);
        }
        bars[row] = .{ .x0 = x0, .x1 = x1, .label_x = label_x, .inside = inside };
    }
    return .{ .bars = bars, .extent = extent };
}

fn vertLess(a: u32, b: u32, scheduled: []const Scheduled) bool {
    if (scheduled[a].start_ms != scheduled[b].start_ms) {
        return scheduled[a].start_ms < scheduled[b].start_ms;
    }
    return a < b;
}

fn planVerts(
    arena: Allocator,
    model: Model,
    scheduled: []const Scheduled,
    labels: []const TextLabel,
    frame: Frame,
    pad: f32,
) !VertPlanResult {
    var order: std.ArrayList(u32) = .empty;
    for (model.tasks, 0..) |task, index| {
        if (task.vert) try order.append(arena, @intCast(index));
    }
    const items = try order.toOwnedSlice(arena);
    var start: usize = 1;
    while (start < items.len) : (start += 1) {
        const key = items[start];
        var j = start;
        while (j > 0 and vertLess(key, items[j - 1], scheduled)) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = key;
    }
    const plans = try arena.alloc(VertPlan, items.len);
    var lane_rights: std.ArrayList(f32) = .empty;
    var extent: f32 = frame.right_plot;
    for (items, 0..) |task_index, k| {
        const vx = frame.x(scheduled[task_index].start_ms);
        const width = labels[task_index].width;
        const cx = @max(pad + width / 2.0, vx);
        var lane: usize = 0;
        while (lane < lane_rights.items.len) : (lane += 1) {
            if (cx - width / 2.0 >= lane_rights.items[lane] + vert_lane_gap) break;
        }
        if (lane == lane_rights.items.len) {
            try lane_rights.append(arena, cx + width / 2.0);
        } else {
            lane_rights.items[lane] = cx + width / 2.0;
        }
        plans[k] = .{ .task = task_index, .vx = vx, .cx = cx, .lane = @intCast(lane) };
        extent = @max(extent, cx + width / 2.0);
    }
    return .{ .verts = plans, .lanes = lane_rights.items.len, .extent = extent };
}

fn planExcluded(
    arena: Allocator,
    model: Model,
    cfg: ExcludeConfig,
    span: Span,
    frame: Frame,
) ![]const ExcludeRun {
    if (model.excludes.len == 0) return &.{};
    if (!cfg.canExclude()) return &.{};
    if (span.stop <= span.start) return &.{};
    const first_day = @divFloor(span.start, ms_per_day);
    const last_day = @divFloor(span.stop, ms_per_day);
    if (last_day - first_day + 1 > max_excluded_scan_days) return &.{};

    var runs: std.ArrayList(ExcludeRun) = .empty;
    var have_run = false;
    var run_x0: f32 = 0;
    var run_x1: f32 = 0;
    var day = first_day;
    while (day <= last_day) : (day += 1) {
        if (!cfg.isInvalidDay(day)) continue;
        const low_ms = @max(day * ms_per_day, span.start);
        const high_ms = @min((day + 1) * ms_per_day, span.stop);
        const x0 = @max(frame.x(low_ms), frame.left);
        const x1 = @min(frame.x(high_ms), frame.right_plot);
        if (x1 <= x0) continue;
        if (have_run and x0 <= run_x1 + 0.01) {
            run_x1 = x1;
        } else {
            if (have_run) try runs.append(arena, .{ .x0 = run_x0, .x1 = run_x1 });
            run_x0 = x0;
            run_x1 = x1;
            have_run = true;
        }
    }
    if (have_run) try runs.append(arena, .{ .x0 = run_x0, .x1 = run_x1 });
    const value = try runs.toOwnedSlice(arena);
    return value;
}

fn plan(arena: Allocator, model: Model, opts: Options) !Plan {
    const th = opts.theme;
    const pad = th.diagram_padding;
    const cfg = try buildExcludeConfig(arena, model);
    const scheduled = try scheduleWithConfig(arena, model, cfg);
    const span = computeSpan(scheduled);
    const labels = try measureTaskLabels(arena, model, opts);
    const rows = try buildRows(arena, model);
    const ticks = try computeTicks(arena, model, span.start, span.stop);

    const axis_spec = if (model.axis_format.len > 0) model.axis_format else "%Y-%m-%d";
    const tick_labels = try arena.alloc(TextLabel, ticks.len);
    var sample_width: f32 = 0;
    for (ticks, 0..) |tick, index| {
        const text = try formatAxis(arena, axis_spec, tick);
        const width = opts.measurer.width(text, tick_font_size, .{});
        tick_labels[index] = .{ .text = text, .width = width };
        sample_width = @max(sample_width, width);
    }

    const run_labels = try arena.alloc(TextLabel, rows.runs.len);
    var section_width: f32 = 0;
    for (rows.runs, 0..) |run, index| {
        const name = sectionName(model, run.section);
        if (name.len == 0) {
            run_labels[index] = .{ .text = "", .width = 0 };
            continue;
        }
        const text = try oneLineLabel(arena, name);
        const width = opts.measurer.width(text, section_font_size, .{ .bold = true });
        run_labels[index] = .{ .text = text, .width = width };
        section_width = @max(section_width, width);
    }

    const title_size = th.font_size + title_size_delta;
    const title_line = title_size * th.label_line_height;
    const title_band: f32 = if (model.title != null) title_line + 12.0 else 0;
    const axis_band = tick_font_size + 16.0;
    const plot_top = pad + title_band + axis_band;
    const layout_rows: f32 = @floatFromInt(@max(rows.row_count, 1));
    const plot_bottom = plot_top + layout_rows * row_height;
    const tick_margin = sample_width / 2.0 + 12.0;
    const section_column: f32 = if (section_width > 0) section_width + 24.0 else 0;
    const left = pad + @max(section_column, tick_margin);
    const right_pad = pad + @max(@as(f32, 16.0), tick_margin);
    const right_plot = left + plot_width;
    const span_diff = span.stop - span.start;
    const scale: f64 = if (span_diff > 0)
        @as(f64, plot_width) / @as(f64, @floatFromInt(span_diff))
    else
        0;
    const frame: Frame = .{
        .left = left,
        .right_plot = right_plot,
        .right_pad = right_pad,
        .plot_top = plot_top,
        .plot_bottom = plot_bottom,
        .span_start = span.start,
        .scale = scale,
        .plot_width = plot_width,
    };

    const bar_result = try planBars(arena, model, scheduled, labels, rows.row_tasks, frame);
    const vert_result = try planVerts(arena, model, scheduled, labels, frame, pad);
    const excluded = try planExcluded(arena, model, cfg, span, frame);

    const extent = @max(bar_result.extent, vert_result.extent);
    const title_width: f32 = if (model.title) |title|
        opts.measurer.width(title, title_size, .{ .bold = true })
    else
        0;
    const width = @max(@max(extent + pad, pad * 2.0 + title_width), right_plot + right_pad);
    const verts_extra: f32 = if (vert_result.lanes > 0)
        8.0 + @as(f32, @floatFromInt(vert_result.lanes)) * vert_line_height
    else
        0;
    const height = plot_bottom + verts_extra + pad;

    return .{
        .frame = frame,
        .width = width,
        .height = height,
        .title_y = pad + title_line / 2.0,
        .tick_label_y = plot_top - axis_band / 2.0,
        .labels = labels,
        .rows = rows,
        .run_labels = run_labels,
        .ticks = ticks,
        .tick_labels = tick_labels,
        .bars = bar_result.bars,
        .verts = vert_result.verts,
        .excluded = excluded,
    };
}

pub fn layout(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    if (model.tasks.len == 0) return layoutEmpty(arena, model, opts);
    const plan_data = try plan(arena, model, opts);
    return emit(arena, model, opts, plan_data);
}

fn layoutEmpty(arena: Allocator, model: Model, opts: Options) !scene.Scene {
    const th = opts.theme;
    const pad = th.diagram_padding;
    const title_size = th.font_size + title_size_delta;
    const title_line = title_size * th.label_line_height;
    if (model.title) |title| {
        const title_width = opts.measurer.width(title, title_size, .{ .bold = true });
        const width = @max(@as(f32, 160.0), title_width + pad * 2.0);
        const height = title_line + pad * 2.0;
        const items = try arena.alloc(scene.Item, 1);
        items[0] = .{ .text = .{
            .pos = .{ .x = width / 2.0, .y = pad + title_line / 2.0 },
            .text = title,
            .size = title_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        return .{
            .view_box = .{ .x = 0, .y = 0, .w = width, .h = height },
            .items = items,
            .background = th.sceneBackground(),
            .font_family = th.font_family,
            .title = model.acc_title orelse title,
            .desc = model.acc_descr,
        };
    }
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = 160.0, .h = 40.0 },
        .items = &.{},
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = model.acc_title,
        .desc = model.acc_descr,
    };
}

fn mixChannel(a: u8, b: u8, amount: f32) u8 {
    const base: f32 = @floatFromInt(a);
    const tint: f32 = @floatFromInt(b);
    return @intFromFloat(@round(base + (tint - base) * amount));
}

fn mixColor(base: scene.Color, tint: scene.Color, amount: f32) scene.Color {
    return .{
        .r = mixChannel(base.r, tint.r, amount),
        .g = mixChannel(base.g, tint.g, amount),
        .b = mixChannel(base.b, tint.b, amount),
        .a = 1.0,
    };
}

/// Section and excluded bands are a slight tint of the theme background toward
/// its text color; the default theme gives Mermaid's #EAEAEA and #EEEEEE.
fn sectionBackground(th: theme.Theme) scene.Color {
    return mixColor(th.background, th.text_color, 0.103);
}

fn excludedBackground(th: theme.Theme) scene.Color {
    return mixColor(th.background, th.text_color, 0.083);
}

fn barPaint(task: Task, th: theme.Theme) scene.Paint {
    var fill = th.primary_color;
    var stroke = th.primary_border;
    var stroke_width: f32 = 1.0;
    if (task.crit) {
        fill = crit_fill;
        stroke = crit_border;
    }
    if (task.active) {
        var active_fill = fill;
        active_fill.a = 0.45;
        fill = active_fill;
        stroke_width = 2.0;
    }
    if (task.done) {
        fill = done_fill;
        stroke = if (task.crit) crit_border else done_border;
        stroke_width = 1.0;
    }
    return .{ .fill = fill, .stroke = stroke, .stroke_width = stroke_width };
}

fn taskLabelColor(task: Task, inside: bool, th: theme.Theme) scene.Color {
    if (inside and task.crit and !task.done and !task.active) return white;
    if (!inside and task.done) return muted_text;
    return th.text_color;
}

fn emit(arena: Allocator, model: Model, opts: Options, plan_data: Plan) !scene.Scene {
    const th = opts.theme;
    const pad = th.diagram_padding;
    const frame = plan_data.frame;
    const width = plan_data.width;
    const height = plan_data.height;
    const title_size = th.font_size + title_size_delta;
    const section_fill = sectionBackground(th);
    const excluded_fill = excludedBackground(th);

    var section_label_count: usize = 0;
    for (plan_data.run_labels) |label| {
        if (label.text.len > 0) section_label_count += 1;
    }
    var milestone_count: usize = 0;
    for (plan_data.rows.row_tasks) |task_index| {
        if (model.tasks[task_index].milestone) milestone_count += 1;
    }
    const visible_ticks: usize = plan_data.ticks.len;
    const band_count: usize = if (plan_data.rows.has_named)
        (plan_data.rows.runs.len + 1) / 2
    else
        0;
    const title_count: usize = if (model.title != null) 1 else 0;
    const excluded_count: usize = if (plan_data.excluded.len > 0) 1 else 0;
    const vert_line_count: usize = if (plan_data.verts.len > 0) 1 else 0;
    const total = title_count + band_count + excluded_count + 1 + 1 + visible_ticks +
        plan_data.rows.row_tasks.len * 2 + section_label_count + vert_line_count +
        plan_data.verts.len;
    const items = try arena.alloc(scene.Item, total);
    var item_index: usize = 0;

    if (model.title) |title| {
        items[item_index] = .{ .text = .{
            .pos = .{ .x = width / 2.0, .y = plan_data.title_y },
            .text = title,
            .size = title_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } };
        item_index += 1;
    }

    if (plan_data.rows.has_named) {
        for (plan_data.rows.runs, 0..) |run, run_index| {
            if (run_index % 2 != 0) continue;
            const y = frame.plot_top + @as(f32, @floatFromInt(run.first_row)) * row_height;
            const h = @as(f32, @floatFromInt(run.row_count)) * row_height;
            items[item_index] = .{ .rect = .{
                .rect = .{ .x = 0, .y = y, .w = width, .h = h },
                .paint = .{ .fill = section_fill },
            } };
            item_index += 1;
        }
    }

    if (plan_data.excluded.len > 0) {
        const ops = try arena.alloc(scene.PathOp, plan_data.excluded.len * 5);
        fillExcludedOps(ops, plan_data.excluded, frame.plot_top, frame.plot_bottom);
        items[item_index] = .{ .path = .{
            .ops = ops,
            .paint = .{ .fill = excluded_fill },
        } };
        item_index += 1;
    }

    const grid_ops = try arena.alloc(scene.PathOp, plan_data.ticks.len * 2);
    fillGridOps(grid_ops, plan_data.ticks, frame);
    items[item_index] = .{ .path = .{
        .ops = grid_ops,
        .paint = .{ .stroke = grid_color, .stroke_width = 1.0 },
    } };
    item_index += 1;

    const axis_ops = try arena.alloc(scene.PathOp, 4);
    axis_ops[0] = .{ .move_to = .{ .x = frame.left, .y = frame.plot_top } };
    axis_ops[1] = .{ .line_to = .{ .x = frame.right_plot, .y = frame.plot_top } };
    axis_ops[2] = .{ .move_to = .{ .x = frame.left, .y = frame.plot_bottom } };
    axis_ops[3] = .{ .line_to = .{ .x = frame.right_plot, .y = frame.plot_bottom } };
    items[item_index] = .{ .path = .{
        .ops = axis_ops,
        .paint = .{ .stroke = axis_color, .stroke_width = 1.0 },
    } };
    item_index += 1;

    for (plan_data.ticks, 0..) |tick, index| {
        items[item_index] = .{ .text = .{
            .pos = .{ .x = frame.x(tick), .y = plan_data.tick_label_y },
            .text = plan_data.tick_labels[index].text,
            .size = tick_font_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = th.text_color,
        } };
        item_index += 1;
    }

    const milestone_ops = try arena.alloc(scene.PathOp, milestone_count * 5);
    var milestone_index: usize = 0;
    for (plan_data.rows.row_tasks, 0..) |task_index, row| {
        const task = model.tasks[task_index];
        const bar = plan_data.bars[row];
        const label = plan_data.labels[task_index];
        const cy = frame.plot_top + @as(f32, @floatFromInt(row)) * row_height +
            row_height / 2.0;
        const paint = barPaint(task, th);
        if (task.milestone) {
            const mid = (bar.x0 + bar.x1) / 2.0;
            const radius = bar_height / 2.0;
            const ops = milestone_ops[milestone_index * 5 ..][0..5];
            ops[0] = .{ .move_to = .{ .x = mid, .y = cy - radius } };
            ops[1] = .{ .line_to = .{ .x = mid + radius, .y = cy } };
            ops[2] = .{ .line_to = .{ .x = mid, .y = cy + radius } };
            ops[3] = .{ .line_to = .{ .x = mid - radius, .y = cy } };
            ops[4] = .close;
            milestone_index += 1;
            var milestone_paint = paint;
            milestone_paint.line_join = .round;
            items[item_index] = .{ .path = .{ .ops = ops, .paint = milestone_paint } };
        } else {
            items[item_index] = .{ .rect = .{
                .rect = .{
                    .x = bar.x0,
                    .y = cy - bar_height / 2.0,
                    .w = bar.x1 - bar.x0,
                    .h = bar_height,
                },
                .radius = 3,
                .paint = paint,
            } };
        }
        item_index += 1;
        items[item_index] = .{ .text = .{
            .pos = .{ .x = bar.label_x, .y = cy },
            .text = label.text,
            .size = task_font_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = taskLabelColor(task, bar.inside, th),
        } };
        item_index += 1;
    }

    if (plan_data.rows.has_named) {
        for (plan_data.rows.runs, 0..) |run, run_index| {
            const label = plan_data.run_labels[run_index];
            if (label.text.len == 0) continue;
            const middle_row = @as(f32, @floatFromInt(run.first_row)) +
                @as(f32, @floatFromInt(run.row_count)) / 2.0;
            items[item_index] = .{ .text = .{
                .pos = .{ .x = pad, .y = frame.plot_top + middle_row * row_height },
                .text = label.text,
                .size = section_font_size,
                .anchor = .start,
                .baseline = .middle,
                .color = th.text_color,
            } };
            item_index += 1;
        }
    }

    if (plan_data.verts.len > 0) {
        const ops = try arena.alloc(scene.PathOp, plan_data.verts.len * 2);
        for (plan_data.verts, 0..) |vert, index| {
            ops[index * 2] = .{ .move_to = .{ .x = vert.vx, .y = frame.plot_top } };
            ops[index * 2 + 1] = .{ .line_to = .{ .x = vert.vx, .y = frame.plot_bottom } };
        }
        items[item_index] = .{ .path = .{
            .ops = ops,
            .paint = .{
                .stroke = vert_line_color,
                .stroke_width = 1.5,
                .dash = &.{ 4, 3 },
            },
        } };
        item_index += 1;
    }
    for (plan_data.verts) |vert| {
        const y = frame.plot_bottom + 8.0 +
            @as(f32, @floatFromInt(vert.lane)) * vert_line_height + vert_line_height / 2.0;
        items[item_index] = .{ .text = .{
            .pos = .{ .x = vert.cx, .y = y },
            .text = plan_data.labels[vert.task].text,
            .size = task_font_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = th.text_color,
        } };
        item_index += 1;
    }

    assert(item_index == items.len);
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = width, .h = height },
        .items = items,
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

fn fillExcludedOps(ops: []scene.PathOp, runs: []const ExcludeRun, top: f32, bottom: f32) void {
    for (runs, 0..) |run, index| {
        const base = index * 5;
        ops[base] = .{ .move_to = .{ .x = run.x0, .y = top } };
        ops[base + 1] = .{ .line_to = .{ .x = run.x1, .y = top } };
        ops[base + 2] = .{ .line_to = .{ .x = run.x1, .y = bottom } };
        ops[base + 3] = .{ .line_to = .{ .x = run.x0, .y = bottom } };
        ops[base + 4] = .close;
    }
}

fn fillGridOps(ops: []scene.PathOp, ticks: []const i64, frame: Frame) void {
    for (ticks, 0..) |tick, index| {
        const tx = frame.x(tick);
        ops[index * 2] = .{ .move_to = .{ .x = tx, .y = frame.plot_top } };
        ops[index * 2 + 1] = .{ .line_to = .{ .x = tx, .y = frame.plot_bottom } };
    }
}

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) !scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn loadDocs(arena: Allocator) ![]const std.json.Value {
    const docs_json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/gantt-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const items = parsed.array.items;
    try testing.expectEqual(@as(usize, 11), items.len);
    return items;
}

fn renderGantt(arena: Allocator, source: []const u8, opts: Options, buffer: []u8) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var writer: Io.Writer = .fixed(buffer);
    try svg_mod.write(&sc, &writer);
    return writer.buffered();
}

fn checkPathOp(op: scene.PathOp, box: scene.Rect) !void {
    switch (op) {
        .move_to => |p| try expectPointInside(p, box),
        .line_to => |p| try expectPointInside(p, box),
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
    }
}

fn expectPointInside(point: scene.Point, box: scene.Rect) !void {
    try testing.expect(point.isFinite());
    try testing.expect(point.x >= box.x - 0.01);
    try testing.expect(point.x <= box.x + box.w + 0.01);
    try testing.expect(point.y >= box.y - 0.01);
    try testing.expect(point.y <= box.y + box.h + 0.01);
}

fn checkScene(sc: scene.Scene) !void {
    const box = sc.view_box;
    try testing.expect(box.isFinite());
    try testing.expect(box.w > 0);
    try testing.expect(box.h > 0);
    try testing.expectEqual(@as(f32, 0), box.x);
    try testing.expectEqual(@as(f32, 0), box.y);
    for (sc.items) |item| {
        switch (item) {
            .rect => |r| {
                try testing.expect(r.rect.isFinite());
                try testing.expect(r.rect.w > 0);
                try testing.expect(r.rect.h > 0);
                try testing.expect(r.rect.x >= box.x - 0.01);
                try testing.expect(r.rect.x + r.rect.w <= box.x + box.w + 0.01);
                try testing.expect(r.rect.y >= box.y - 0.01);
                try testing.expect(r.rect.y + r.rect.h <= box.y + box.h + 0.01);
                try testing.expect(math.isFinite(r.radius));
            },
            .text => |t| {
                try testing.expect(t.pos.isFinite());
                try testing.expect(t.size > 0);
                try testing.expect(t.pos.x >= box.x);
                try testing.expect(t.pos.x <= box.x + box.w);
                try testing.expect(t.pos.y >= box.y);
                try testing.expect(t.pos.y <= box.y + box.h);
            },
            .path => |p| {
                for (p.ops) |op| try checkPathOp(op, box);
            },
            .ellipse => |e| try testing.expect(e.rect.isFinite()),
        }
    }
}

fn taskIndexByName(model: Model, name: []const u8) ?usize {
    for (model.tasks, 0..) |task, index| {
        if (mem.eql(u8, task.name, name)) return index;
    }
    return null;
}

test "civil date arithmetic round trips and weekday" {
    try testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    try testing.expectEqual(@as(i64, 16076), daysFromCivil(2014, 1, 6));
    try testing.expectEqual(@as(i64, 16071), daysFromCivil(2014, 1, 1));
    const civil = civilFromDays(16076);
    try testing.expectEqual(@as(i64, 2014), civil.year);
    try testing.expectEqual(@as(u8, 1), civil.month);
    try testing.expectEqual(@as(u8, 6), civil.day);
    try testing.expectEqual(@as(u8, 4), dayOfWeek(0));
    try testing.expectEqual(@as(u8, 1), dayOfWeek(16076));
    try testing.expectEqual(@as(i64, 1), ceilDiv(1, 10));
    try testing.expectEqual(@as(i64, 0), ceilDiv(0, 10));
    try testing.expectEqual(@as(i64, 0), ceilDiv(-1, 10));
}

test "date parsing covers documented formats and rejects bad dates" {
    try testing.expectEqual(
        dayStartMs(2014, 1, 6),
        try parseDateMs("2014-01-06", "YYYY-MM-DD"),
    );
    try testing.expectEqual(
        dayStartMs(2014, 1, 6),
        try parseDateMs("2014-01-06", "yyyy-mm-dd"),
    );
    try testing.expectEqual(
        dayStartMs(2014, 1, 6),
        try parseDateMs("2014-01-06", "YYYY-mm-dd"),
    );
    try testing.expectEqual(
        dayStartMs(2014, 1, 6),
        try parseDateMs("06-01-2014", "DD-MM-YYYY"),
    );
    try testing.expectEqual(
        dayStartMs(1900, 1, 1),
        try parseDateMs("1900", "YYYY"),
    );
    try testing.expectEqual(
        17 * ms_per_hour + 49 * ms_per_minute,
        try parseDateMs("17:49", "HH:mm"),
    );
    try testing.expectEqual(
        dayStartMs(2014, 1, 6) + 17 * ms_per_hour + 49 * ms_per_minute + 5 * ms_per_second,
        try parseDateMs("2014-01-06 17:49:05", "YYYY-MM-DD HH:mm:ss"),
    );
    try testing.expectEqual(@as(i64, 71_000), try parseDateMs("71", "X"));
    try testing.expectEqual(@as(i64, 71), try parseDateMs("71", "x"));
    try testing.expectEqual(@as(i64, 20_000), try parseDateMs("20", "ss"));
    try testing.expectEqual(dayStartMs(202, 12, 1), try parseDateMs("202-12-01", "YYYY-MM-DD"));
    try testing.expectEqual(dayStartMs(2024, 1, 1), try parseDateMs("24", "YYYY-MM-DD"));

    try testing.expectError(error.InvalidDate, parseDateMs("202304", "YYYYMMDD"));
    try testing.expectError(error.InvalidDate, parseDateMs("2014-13-01", "YYYY-MM-DD"));
    try testing.expectError(error.InvalidDate, parseDateMs("2014-02-30", "YYYY-MM-DD"));
    try testing.expectError(error.InvalidDate, parseDateMs("not-a-date", "YYYY-MM-DD"));
    try testing.expectError(error.InvalidDate, parseDateMs("", "YYYY-MM-DD"));
    try testing.expectError(error.InvalidDate, parseDateMs("12345678901234567890", "X"));
}

test "durations parse and apply calendar units" {
    const cases = [_]struct { raw: []const u8, value: f64, unit: DurationUnit }{
        .{ .raw = "30d", .value = 30, .unit = .day },
        .{ .raw = "2w", .value = 2, .unit = .week },
        .{ .raw = "24h", .value = 24, .unit = .hour },
        .{ .raw = "2m", .value = 2, .unit = .minute },
        .{ .raw = "5ms", .value = 5, .unit = .ms },
        .{ .raw = "0.005s", .value = 0.005, .unit = .second },
        .{ .raw = "1M", .value = 1, .unit = .month },
        .{ .raw = "2y", .value = 2, .unit = .year },
    };
    for (cases) |item| {
        const parsed = parseDuration(item.raw).?;
        try testing.expectEqual(item.value, parsed.value);
        try testing.expectEqual(item.unit, parsed.unit);
    }
    try testing.expect(parseDuration("1f") == null);
    try testing.expect(parseDuration("abc") == null);
    try testing.expect(parseDuration("d") == null);

    try testing.expectEqual(
        dayStartMs(2014, 1, 31),
        try addDuration(dayStartMs(2014, 1, 1), 30, .day),
    );
    try testing.expectEqual(
        dayStartMs(2014, 1, 1) + 24 * ms_per_hour,
        try addDuration(dayStartMs(2014, 1, 1), 24, .hour),
    );
    try testing.expectEqual(
        dayStartMs(2024, 2, 29),
        try addDuration(dayStartMs(2024, 1, 31), 1, .month),
    );
    try testing.expectEqual(
        dayStartMs(2023, 2, 28),
        try addDuration(dayStartMs(2023, 1, 31), 1, .month),
    );
    try testing.expectEqual(
        dayStartMs(2025, 2, 28),
        try addDuration(dayStartMs(2024, 2, 29), 1, .year),
    );
    try testing.expectError(
        error.DurationOutOfRange,
        addDuration(0, 1.0e300, .day),
    );
}

test "docs example 0 parses and schedules durations and dependencies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    const model = try parse(arena, docs[0].string);
    try testing.expectEqualStrings("A Gantt Diagram", model.title.?);
    try testing.expectEqualStrings("YYYY-MM-DD", model.date_format);
    try testing.expectEqual(@as(usize, 2), model.sections.len);
    try testing.expectEqualStrings("Section", model.sections[0].name);
    try testing.expectEqualStrings("Another", model.sections[1].name);
    try testing.expectEqual(@as(usize, 4), model.tasks.len);
    try testing.expectEqualStrings("a1", model.tasks[0].id);
    try testing.expectEqualStrings("task1", model.tasks[1].id);
    try testing.expectEqualStrings("task3", model.tasks[3].id);
    try testing.expect(model.tasks[1].start_raw.?.len > 0);

    const scheduled = try schedule(arena, model);
    try testing.expectEqual(dayStartMs(2014, 1, 1), scheduled[0].start_ms);
    try testing.expectEqual(dayStartMs(2014, 1, 31), scheduled[0].end_ms);
    try testing.expectEqual(dayStartMs(2014, 1, 31), scheduled[1].start_ms);
    try testing.expectEqual(dayStartMs(2014, 2, 20), scheduled[1].end_ms);
    try testing.expectEqual(dayStartMs(2014, 1, 12), scheduled[2].start_ms);
    try testing.expectEqual(dayStartMs(2014, 1, 24), scheduled[2].end_ms);
    try testing.expectEqual(dayStartMs(2014, 1, 24), scheduled[3].start_ms);
    try testing.expectEqual(dayStartMs(2014, 2, 17), scheduled[3].end_ms);
    try testing.expect(scheduled[0].render_end_ms == null);
}

test "docs example 2 schedules after lists and until" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    const model = try parse(arena, docs[2].string);
    try testing.expectEqual(@as(usize, 4), model.tasks.len);
    try testing.expect(model.tasks[1].crit);
    try testing.expect(model.tasks[2].active);
    const scheduled = try schedule(arena, model);
    // apple: 2017-07-20, 1w.
    try testing.expectEqual(dayStartMs(2017, 7, 20), scheduled[0].start_ms);
    try testing.expectEqual(dayStartMs(2017, 7, 27), scheduled[0].end_ms);
    // banana: 2017-07-23, 1d.
    try testing.expectEqual(dayStartMs(2017, 7, 24), scheduled[1].end_ms);
    // cherry: after b a, 1d -> latest of b and a is apple's end.
    try testing.expectEqual(dayStartMs(2017, 7, 27), scheduled[2].start_ms);
    try testing.expectEqual(dayStartMs(2017, 7, 28), scheduled[2].end_ms);
    // kiwi: 2017-07-20, until b c -> earliest start of b and c.
    try testing.expectEqual(dayStartMs(2017, 7, 20), scheduled[3].start_ms);
    try testing.expectEqual(dayStartMs(2017, 7, 23), scheduled[3].end_ms);
}

test "docs example 1 excludes weekends and keeps manual ends" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    const model = try parse(arena, docs[1].string);
    const scheduled = try schedule(arena, model);

    const active_index = taskIndexByName(model, "Active task").?;
    try testing.expectEqual(dayStartMs(2014, 1, 9), scheduled[active_index].start_ms);
    try testing.expectEqual(dayStartMs(2014, 1, 14), scheduled[active_index].end_ms);
    try testing.expectEqual(
        dayStartMs(2014, 1, 14),
        scheduled[active_index].render_end_ms.?,
    );

    const completed_index = taskIndexByName(model, "Completed task").?;
    try testing.expectEqual(dayStartMs(2014, 1, 8), scheduled[completed_index].end_ms);
    try testing.expect(scheduled[completed_index].render_end_ms == null);

    const parser_index = taskIndexByName(model, "Implement parser and jison").?;
    try testing.expectEqual(dayStartMs(2014, 1, 8), scheduled[parser_index].start_ms);
    try testing.expectEqual(dayStartMs(2014, 1, 10), scheduled[parser_index].end_ms);

    const milestone_index = taskIndexByName(model, "Functionality added").?;
    try testing.expect(model.tasks[milestone_index].milestone);
    try testing.expectEqual(dayStartMs(2014, 1, 25), scheduled[milestone_index].start_ms);
    try testing.expectEqual(dayStartMs(2014, 1, 25), scheduled[milestone_index].end_ms);

    const until_index = taskIndexByName(model, "Add to mermaid").?;
    try testing.expectEqual(dayStartMs(2014, 1, 27), scheduled[until_index].end_ms);
    try testing.expectEqual(
        dayStartMs(2014, 1, 25),
        scheduled[until_index].render_end_ms.?,
    );
}

fn chartWithSharedExclusions(arena: Allocator, last_days: u32) !Model {
    var source: Io.Writer.Allocating = .init(arena);
    const writer = &source.writer;
    try writer.writeAll("gantt\nexcludes 1970-01-03,1970-01-02\n");
    try writer.print("Last :after m,{d}d\n", .{last_days});
    try writer.writeAll("Fixed :1970-01-01,1970-01-02\n");
    for (0..199) |_| try writer.writeAll("Task :1970-01-01,4998d\n");
    try writer.writeAll("Marker :milestone,m,1970-01-01,0d\n");
    return parse(arena, source.written());
}

test "Gantt exclusion checks share a chart limit across tasks and dependency passes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The first pass costs 199 × (4,998 + 2) checks. The forward reference gets 5,000 more.
    const at_limit = try chartWithSharedExclusions(arena, 4998);
    const scheduled = try schedule(arena, at_limit);
    try testing.expectEqual(5000 * ms_per_day, scheduled[0].end_ms);
    try testing.expectEqual(ms_per_day, scheduled[1].end_ms);
    _ = try layout(arena, at_limit, .{});

    const over = try chartWithSharedExclusions(arena, 4999);
    try testing.expectError(error.ExcludeLimit, schedule(arena, over));
    try testing.expectError(error.ExcludeLimit, layout(arena, over, .{}));
}

test "Gantt limits each task to 200,000 exclusion checks, not 200,000 days of duration" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prefix = "gantt\nexcludes 1970-01-02\nA :1970-01-01,";
    const at_limit = try parse(arena, prefix ++ "199999d\n");
    const scheduled = try schedule(arena, at_limit);
    try testing.expectEqual(200_000 * ms_per_day, scheduled[0].end_ms);
    const over = try parse(arena, prefix ++ "200000d\n");
    try testing.expectError(error.ExcludeLimit, schedule(arena, over));

    const plain = try parse(arena, "gantt\nA :1970-01-01,1000001d\n");
    const long = try schedule(arena, plain);
    try testing.expectEqual(1_000_001 * ms_per_day, long[0].end_ms);
    try testing.expect(long[0].render_end_ms == null);
}

test "Gantt includes override explicit dates and weekends in both bars and bands" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tasks = "A :a,1969-12-25,1d\nB :b,after a,1d\nC :after b,1d\n";
    const source = "gantt\n" ++
        "excludes weekends,1969-12-30,1969-12-29,1969-12-26,1969/12/26\n" ++
        "includes 1969-12-29,1969-12-27\n" ++ tasks;
    const scheduled = try schedule(arena, try parse(arena, source));
    for (scheduled, [_]u8{ 27, 29, 31 }) |task, day| {
        try testing.expectEqual(dayStartMs(1969, 12, day), task.end_ms);
        try testing.expectEqual(dayStartMs(1969, 12, day - 1), task.render_end_ms.?);
    }

    const effective = "gantt\nexcludes 1969-12-26,1969-12-28,1969-12-30\n" ++ tasks;
    var expected: [16384]u8 = undefined;
    var actual: [16384]u8 = undefined;
    try testing.expectEqualStrings(
        try renderGantt(arena, effective, .{}, &expected),
        try renderGantt(arena, source, .{}, &actual),
    );
}

test "docs example 3 weekend friday shifts the excluded run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    const model = try parse(arena, docs[3].string);
    try testing.expectEqual(@as(u8, 5), model.weekend_start);
    const scheduled = try schedule(arena, model);
    try testing.expectEqual(dayStartMs(2024, 1, 1), scheduled[0].start_ms);
    try testing.expectEqual(dayStartMs(2024, 2, 12), scheduled[0].end_ms);
    try testing.expectEqual(dayStartMs(2024, 2, 12), scheduled[0].render_end_ms.?);
}

test "docs examples 4 and 5 handle HH:mm, milestones, and vertical markers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);

    {
        const model = try parse(arena, docs[4].string);
        try testing.expectEqualStrings("%H:%M", model.axis_format);
        try testing.expectEqual(@as(usize, 4), model.tasks.len);
        try testing.expect(model.tasks[0].milestone);
        try testing.expect(model.tasks[3].milestone);
        const scheduled = try schedule(arena, model);
        const t1749 = 17 * ms_per_hour + 49 * ms_per_minute;
        try testing.expectEqual(t1749, scheduled[0].start_ms);
        try testing.expectEqual(t1749 + 2 * ms_per_minute, scheduled[0].end_ms);
        try testing.expectEqual(t1749 + 2 * ms_per_minute, scheduled[1].start_ms);
        try testing.expectEqual(t1749 + 12 * ms_per_minute, scheduled[1].end_ms);
        try testing.expectEqual(t1749 + 12 * ms_per_minute, scheduled[2].start_ms);
        try testing.expectEqual(t1749 + 17 * ms_per_minute, scheduled[2].end_ms);
        try testing.expectEqual(
            18 * ms_per_hour + 8 * ms_per_minute,
            scheduled[3].start_ms,
        );
        try testing.expectEqual(
            18 * ms_per_hour + 12 * ms_per_minute,
            scheduled[3].end_ms,
        );
        var buffer: [65536]u8 = undefined;
        const rendered = try renderGantt(arena, docs[4].string, .{}, &buffer);
        try testing.expect(mem.find(u8, rendered, ">Initial milestone</text>") != null);
        try testing.expect(mem.find(u8, rendered, ">Final milestone</text>") != null);
        try testing.expect(mem.find(u8, rendered, ">Task A</text>") != null);
        try testing.expect(mem.find(u8, rendered, ">17:50</text>") != null);
    }
    {
        const model = try parse(arena, docs[5].string);
        try testing.expect(model.tasks[0].vert);
        try testing.expect(model.tasks[3].vert);
        const sc = try renderScene(arena, docs[5].string, .{});
        try checkScene(sc);
        var checked_vert = false;
        for (sc.items) |item| {
            switch (item) {
                .path => |p| {
                    if (p.paint.dash.len > 0) {
                        try testing.expectEqual(@as(usize, 4), p.ops.len);
                        checked_vert = true;
                    }
                },
                else => {},
            }
        }
        try testing.expect(checked_vert);
        var buffer: [65536]u8 = undefined;
        const rendered = try renderGantt(arena, docs[5].string, .{}, &buffer);
        try testing.expect(mem.find(u8, rendered, ">Initial vert</text>") != null);
        try testing.expect(mem.find(u8, rendered, ">Final vert</text>") != null);
        try testing.expect(mem.find(u8, rendered, ">Task B</text>") != null);
    }
}

test "docs example 6 with no tasks renders an empty scene" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    const model = try parse(arena, docs[6].string);
    try testing.expectEqual(@as(usize, 0), model.tasks.len);
    try testing.expectEqualStrings("1week", model.tick_interval.?);
    try testing.expectEqual(@as(u8, 1), model.weekday_start);
    const sc = try renderScene(arena, docs[6].string, .{});
    try checkScene(sc);
    try testing.expectEqual(@as(usize, 0), sc.items.len);
    var buffer: [4096]u8 = undefined;
    const rendered = try renderGantt(arena, docs[6].string, .{}, &buffer);
    try testing.expectStringStartsWith(rendered, "<svg ");
    try testing.expectStringEndsWith(rendered, "</svg>");
}

test "docs example 9 uses unix seconds dateFormat X and axisFormat %s" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    const model = try parse(arena, docs[9].string);
    try testing.expectEqualStrings("X", model.date_format);
    try testing.expectEqualStrings("%s", model.axis_format);
    try testing.expectEqual(@as(usize, 5), model.tasks.len);
    const scheduled = try schedule(arena, model);
    try testing.expectEqual(@as(i64, 0), scheduled[0].start_ms);
    try testing.expectEqual(@as(i64, 71_000), scheduled[0].end_ms);
    var buffer: [65536]u8 = undefined;
    const rendered = try renderGantt(arena, docs[9].string, .{}, &buffer);
    try testing.expect(mem.find(u8, rendered, ">71</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">0</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">15</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">60</text>") != null);
    try testing.expect(mem.find(u8, rendered, "Issue19062") != null);
}

test "docs example 10 skips frontmatter, ignores decade ticks, parses YYYY dates" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    const model = try parse(arena, docs[10].string);
    try testing.expectEqualStrings("YYYY", model.date_format);
    try testing.expectEqualStrings("%y", model.axis_format);
    try testing.expectEqualStrings("1decade", model.tick_interval.?);
    try testing.expectEqual(@as(usize, 7), model.tasks.len);
    try testing.expectEqualStrings("workaround", model.tasks[6].id);

    var vert_count: usize = 0;
    for (model.tasks) |task| {
        if (task.vert) vert_count += 1;
    }
    try testing.expectEqual(@as(usize, 1), vert_count);

    const scheduled = try schedule(arena, model);
    try testing.expectEqual(dayStartMs(1900, 1, 1), scheduled[0].start_ms);
    try testing.expectEqual(dayStartMs(1930, 1, 1), scheduled[0].end_ms);
    const milestone_index = taskIndexByName(model, "0").?;
    try testing.expect(model.tasks[milestone_index].milestone);
    try testing.expectEqual(dayStartMs(1918, 1, 1), scheduled[milestone_index].start_ms);
    try testing.expectEqual(
        dayStartMs(1918, 1, 1) + ms_per_second,
        scheduled[milestone_index].end_ms,
    );
    try testing.expectEqual(dayStartMs(1923, 1, 1), scheduled[6].start_ms);
    try testing.expectEqual(dayStartMs(1923, 1, 1) + ms_per_second, scheduled[6].end_ms);

    const sc = try renderScene(arena, docs[10].string, .{});
    try checkScene(sc);
    var buffer: [65536]u8 = undefined;
    const rendered = try renderGantt(arena, docs[10].string, .{}, &buffer);
    try testing.expect(mem.find(u8, rendered, "Timeline - Gantt Sampler") != null);
    try testing.expect(mem.find(u8, rendered, ">71</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">00</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">35</text>") != null);
}

test "parse handles tags, accessors, click lines, inclusive end dates, and errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    {
        const source =
            "gantt\n" ++
            "    accTitle: Gantt Diagram\n" ++
            "    accDescr {\n" ++
            "      Tasks for Q4 row1\n" ++
            "      row2\n" ++
            "    }\n" ++
            "    dateFormat YYYY-MM-DD\n" ++
            "    section Clickable\n" ++
            "    Visit mermaidjs :active, cl1, 2014-01-07, 3d\n" ++
            "    Calling a callback :cl2, after cl1, 3d\n" ++
            "    click cl1 href \"https://mermaidjs.github.io/\"\n" ++
            "    click cl2 call ganttTestClick()\n";
        const model = try parse(arena, source);
        try testing.expectEqualStrings("Gantt Diagram", model.acc_title.?);
        try testing.expectEqualStrings("Tasks for Q4 row1\nrow2", model.acc_descr.?);
        try testing.expectEqual(@as(usize, 2), model.tasks.len);
        try testing.expect(model.tasks[0].active);
        const sc = try layout(arena, model, .{});
        try testing.expectEqualStrings("Gantt Diagram", sc.title.?);
        try testing.expectEqualStrings("Tasks for Q4 row1\nrow2", sc.desc.?);
    }
    {
        const source =
            "gantt\n" ++
            "    dateFormat YYYY-MM-DD\n" ++
            "    inclusiveEndDates\n" ++
            "    test1 :id1, 2019-02-01, 1d\n" ++
            "    test2 :id2, 2019-02-01, 2019-02-03\n";
        const model = try parse(arena, source);
        try testing.expect(model.inclusive_end_dates);
        const scheduled = try schedule(arena, model);
        try testing.expectEqual(dayStartMs(2019, 2, 2), scheduled[0].end_ms);
        try testing.expectEqual(dayStartMs(2019, 2, 4), scheduled[1].end_ms);
    }
    {
        const source =
            "gantt\n" ++
            "    dateFormat YYYY-MM-DD\n" ++
            "    excludes weekends\n" ++
            "    %% week 7 is winter break\n" ++
            "    excludes 2019-02-06,friday\n" ++
            "    includes 2019-02-06\n" ++
            "    excludes weekends 2019-02-07\n";
        const model = try parse(arena, source);
        try testing.expectEqual(@as(usize, 4), model.excludes.len);
        try testing.expectEqualStrings("weekends", model.excludes[0]);
        try testing.expectEqualStrings("2019-02-06", model.excludes[1]);
        try testing.expectEqualStrings("friday", model.excludes[2]);
        try testing.expectEqualStrings("2019-02-07", model.excludes[3]);
        try testing.expectEqual(@as(usize, 1), model.includes.len);
    }
    {
        const source =
            "gantt\n" ++
            "    dateFormat YYYY-MM-DD\n" ++
            "    A :a, after m1, 2d\n";
        const model = try parse(arena, source);
        const scheduled = try schedule(arena, model);
        try testing.expectEqual(@as(i64, 0), scheduled[0].start_ms);
        try testing.expectEqual(2 * ms_per_day, scheduled[0].end_ms);
    }
    {
        const source =
            "gantt\n" ++
            "    dateFormat YYYY-MM-DD\n" ++
            "    M1 :milestone, 2023-01-01, m1\n";
        const model = try parse(arena, source);
        const scheduled = try schedule(arena, model);
        try testing.expectEqual(scheduled[0].start_ms, scheduled[0].end_ms);
    }
    {
        const source =
            "gantt\n" ++
            "    dateFormat YYYY-MM-DD\n" ++
            "    A :a, after b, 1d\n" ++
            "    B :b, after a, 1d\n";
        const model = try parse(arena, source);
        try testing.expectError(error.DependencyCycle, schedule(arena, model));
    }
    {
        try testing.expectError(error.InvalidSyntax, parse(arena, "not a gantt\n"));
        try testing.expectError(error.InvalidSyntax, parse(arena, ""));
        try testing.expectError(error.InvalidSyntax, parse(arena, "gantt\nno colon here\n"));
        try testing.expectError(error.InvalidTask, parse(arena, "gantt\nA : a, b, c, d\n"));
        try testing.expectError(error.InvalidTask, parse(arena, "gantt\nA :done, active\n"));
        try testing.expectError(error.InvalidTask, parse(arena, "gantt\nA :\n"));
        const bad_date = try parse(
            arena,
            "gantt\ndateFormat YYYY-MM-DD\nA :a, 2014-13-40, 1d\n",
        );
        try testing.expectError(error.InvalidDate, schedule(arena, bad_date));
    }
    {
        // Excluding every weekday must terminate with an error, not hang.
        const source =
            "gantt\n" ++
            "    dateFormat YYYY-MM-DD\n" ++
            "    excludes weekends,monday,tuesday,wednesday,thursday,friday\n" ++
            "    weekend saturday\n" ++
            "    A :a, 2019-02-01, 7d\n";
        const model = try parse(arena, source);
        try testing.expectError(error.ExcludeLimit, schedule(arena, model));
    }
}

test "all 11 docs examples render valid deterministic SVG with labels" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    const needles = [_][]const []const u8{
        &.{ "A Gantt Diagram", "A task", "Another task", "Task in Another" },
        &.{
            "Adding GANTT diagram functionality to mermaid",
            "Completed task",
            "Functionality added",
            "Documentation",
        },
        &.{ "apple", "banana", "cherry", "kiwi" },
        &.{ "A Gantt Diagram Excluding Fri - Sat weekends", "A task" },
        &.{ "Initial milestone", "Task A", "Task B", "Final milestone" },
        &.{ "Initial vert", "Final vert", "Task A", "Task B" },
        &.{},
        &.{ "A Gantt Diagram", "A task", "Another one" },
        &.{ "A task", "Another task", "Another" },
        &.{ "Git Issues - days since last update", "Issue19062", "71" },
        &.{ "Timeline - Gantt Sampler", ">71</text>", ">36</text>", ">64</text>" },
    };

    for (docs, 0..) |doc, index| {
        const source = doc.string;
        var sc_arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer sc_arena_state.deinit();
        const sc_arena = sc_arena_state.allocator();
        const sc = try renderScene(sc_arena, source, .{});
        try checkScene(sc);
        var buffer_a: [131072]u8 = undefined;
        const rendered_a = try renderGantt(sc_arena, source, .{}, &buffer_a);
        try testing.expectStringStartsWith(rendered_a, "<svg xmlns=");
        try testing.expectStringEndsWith(rendered_a, "</g></svg>");
        try testing.expect(mem.find(u8, rendered_a, "NaN") == null);
        try testing.expect(mem.find(u8, rendered_a, "inf") == null);
        try testing.expect(mem.find(u8, rendered_a, "-0\"") == null);
        for (needles[index]) |needle| {
            try testing.expect(mem.find(u8, rendered_a, needle) != null);
        }
        var buffer_b: [131072]u8 = undefined;
        const rendered_b = try renderGantt(sc_arena, source, .{}, &buffer_b);
        try testing.expectEqualStrings(rendered_a, rendered_b);
    }
}

fn buildLargeFixture(arena: Allocator) ![]const u8 {
    var buffer: std.ArrayList(u8) = .empty;
    try buffer.appendSlice(
        arena,
        "gantt\n" ++
            "    title Large 50 task chart\n" ++
            "    dateFormat YYYY-MM-DD\n" ++
            "    axisFormat %Y-%m-%d\n" ++
            "    excludes weekends\n",
    );
    var index: usize = 0;
    while (index < 50) : (index += 1) {
        if (index % 10 == 0) {
            try buffer.print(arena, "    section Section {d}\n", .{index / 10 + 1});
        }
        const day = 1 + (index % 20);
        if (index % 7 == 6) {
            try buffer.print(
                arena,
                "    Milestone {d} :milestone, m{d}, 2024-03-{d}, 0d\n",
                .{ index, index, day },
            );
        } else if (index % 11 == 5) {
            try buffer.print(
                arena,
                "    Marker {d} :vert, v{d}, 2024-03-{d}, 1d\n",
                .{ index, index, day },
            );
        } else if (index % 5 == 0) {
            try buffer.print(
                arena,
                "    Task {d} :done, t{d}, 2024-03-{d}, {d}d\n",
                .{ index, index, day, 2 + index % 4 },
            );
        } else if (index % 5 == 1) {
            try buffer.print(
                arena,
                "    Task {d} :active, t{d}, 2024-03-{d}, {d}d\n",
                .{ index, index, day, 2 + index % 3 },
            );
        } else if (index % 5 == 2) {
            try buffer.print(
                arena,
                "    Task {d} :crit, t{d}, 2024-03-{d}, {d}d\n",
                .{ index, index, day, 2 + index % 5 },
            );
        } else if (index % 5 == 3) {
            try buffer.print(
                arena,
                "    Task {d} :t{d}, after t{d}, {d}d\n",
                .{ index, index, index - 1, 2 + index % 4 },
            );
        } else {
            try buffer.print(arena, "    Task {d} :{d}d\n", .{ index, 2 + index % 3 });
        }
    }
    return buffer.toOwnedSlice(arena);
}

test "generated 50 task chart renders deterministically and stays finite" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try buildLargeFixture(arena);
    const model = try parse(arena, source);
    try testing.expectEqual(@as(usize, 50), model.tasks.len);
    try testing.expectEqual(@as(usize, 5), model.sections.len);
    const sc = try renderScene(arena, source, .{});
    try checkScene(sc);
    var buffer_a: [524288]u8 = undefined;
    const rendered_a = try renderGantt(arena, source, .{}, &buffer_a);
    try testing.expectStringStartsWith(rendered_a, "<svg xmlns=");
    try testing.expect(mem.find(u8, rendered_a, ">Marker 49</text>") != null);
    try testing.expect(mem.find(u8, rendered_a, ">Section 5</text>") != null);
    try testing.expect(mem.find(u8, rendered_a, "NaN") == null);
    try testing.expect(mem.find(u8, rendered_a, "-0\"") == null);
    var buffer_b: [524288]u8 = undefined;
    const rendered_b = try renderGantt(arena, source, .{}, &buffer_b);
    try testing.expectEqualStrings(rendered_a, rendered_b);
}

test "axis formatting, tickInterval weeks, and hostile input bounds" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const day = dayStartMs(2014, 1, 6);
    try testing.expectEqualStrings("2014-01-06", try formatAxis(arena, "%Y-%m-%d", day));
    try testing.expectEqualStrings("14", try formatAxis(arena, "%y", day));
    try testing.expectEqualStrings("6", try formatAxis(arena, "%-d", day));
    try testing.expectEqualStrings("Jan 6, 2014", try formatAxis(arena, "%b %-d, %Y", day));
    try testing.expectEqualStrings(
        "17:49",
        try formatAxis(arena, "%H:%M", day + 17 * ms_per_hour + 49 * ms_per_minute),
    );

    const source =
        "gantt\n" ++
        "    dateFormat YYYY-MM-DD\n" ++
        "    tickInterval 1week\n" ++
        "    weekday monday\n" ++
        "    section S\n" ++
        "    A :a, 2024-01-03, 21d\n";
    const model = try parse(arena, source);
    try testing.expectEqual(@as(u8, 1), model.weekday_start);
    var buffer: [65536]u8 = undefined;
    const rendered = try renderGantt(arena, source, .{}, &buffer);
    try testing.expect(mem.find(u8, rendered, ">2024-01-08</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">2024-01-15</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">2024-01-22</text>") != null);
    try testing.expect(mem.find(u8, rendered, ">2024-01-01</text>") == null);

    // Unsupported and absurd tick intervals and durations fail cleanly or fall back.
    const hostile_interval =
        "gantt\ndateFormat YYYY-MM-DD\ntickInterval 9999999week\n" ++
        "A :a, 2024-01-03, 21d\n";
    var hostile_buffer: [65536]u8 = undefined;
    const hostile_rendered = try renderGantt(arena, hostile_interval, .{}, &hostile_buffer);
    try testing.expectStringStartsWith(hostile_rendered, "<svg ");
    const huge_duration = try parse(
        arena,
        "gantt\ndateFormat YYYY-MM-DD\nA :a, 2024-01-03, 999999999y\n",
    );
    try testing.expectError(error.DurationOutOfRange, schedule(arena, huge_duration));
    try testing.expectError(error.InvalidDate, parseDateMs("999999999999999999", "x"));
}

test "vert-only chart and title-only empty chart render" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    {
        const source = "gantt\ndateFormat HH:mm\nMarker :vert, v1, 10:00, 1m\n";
        const sc = try renderScene(arena, source, .{});
        try checkScene(sc);
        var buffer: [32768]u8 = undefined;
        const rendered = try renderGantt(arena, source, .{}, &buffer);
        try testing.expect(mem.find(u8, rendered, ">Marker</text>") != null);
        try testing.expect(mem.find(u8, rendered, "stroke-dasharray=\"4 3\"") != null);
    }
    {
        const source = "gantt\ntitle Only Title\n";
        const model = try parse(arena, source);
        try testing.expectEqual(@as(usize, 0), model.tasks.len);
        const sc = try layout(arena, model, .{});
        try checkScene(sc);
        try testing.expectEqual(@as(usize, 1), sc.items.len);
        var buffer: [16384]u8 = undefined;
        const rendered = try renderGantt(arena, source, .{}, &buffer);
        try testing.expect(mem.find(u8, rendered, ">Only Title</text>") != null);
        try testing.expect(mem.find(u8, rendered, "<title>Only Title</title>") != null);
    }
}

test "section bands follow the theme background and text" {
    const light = theme.default;
    const light_section = sectionBackground(light);
    try testing.expectEqual(@as(u8, 0xEA), light_section.r);
    try testing.expectEqual(@as(u8, 0xEA), light_section.g);
    try testing.expectEqual(@as(u8, 0xEA), light_section.b);
    try testing.expectEqual(@as(u8, 0xEE), excludedBackground(light).r);

    var dark = light;
    dark.background = .{ .r = 0x1D, .g = 0x1F, .b = 0x21, .a = 1.0 };
    dark.text_color = .{ .r = 0xE6, .g = 0xED, .b = 0xF3, .a = 1.0 };
    const dark_section = sectionBackground(dark);
    try testing.expect(dark_section.r < 0x60);
    try testing.expect(dark_section.g < 0x60);
    try testing.expect(dark_section.b < 0x60);
}
