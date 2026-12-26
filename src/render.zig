//! Render pipeline: preprocess, detect the diagram type, parse and lay out,
//! then write the scene as SVG.
//!
//! `renderTo` writes through the caller's writer and enforces the source and
//! output limits from `Options`. `render` owns an arena over `gpa` and
//! returns a gpa-owned byte slice; the caller frees it.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const detect = @import("detect.zig");
const agentflow = @import("diagrams/agentflow.zig");
const architecture = @import("diagrams/architecture.zig");
const block = @import("diagrams/block.zig");
const c4 = @import("diagrams/c4.zig");
const class = @import("diagrams/class.zig");
const cynefin = @import("diagrams/cynefin.zig");
const er = @import("diagrams/er.zig");
const eventmodeling = @import("diagrams/eventmodeling.zig");
const flowchart = @import("diagrams/flowchart.zig");
const gantt = @import("diagrams/gantt.zig");
const git = @import("diagrams/git.zig");
const info = @import("diagrams/info.zig");
const ishikawa = @import("diagrams/ishikawa.zig");
const journey = @import("diagrams/journey.zig");
const kanban = @import("diagrams/kanban.zig");
const mindmap = @import("diagrams/mindmap.zig");
const packet = @import("diagrams/packet.zig");
const pie = @import("diagrams/pie.zig");
const quadrant = @import("diagrams/quadrant.zig");
const radar = @import("diagrams/radar.zig");
const railroad = @import("diagrams/railroad.zig");
const requirement = @import("diagrams/requirement.zig");
const sankey = @import("diagrams/sankey.zig");
const sequence = @import("diagrams/sequence.zig");
const state = @import("diagrams/state.zig");
const swimlane = @import("diagrams/swimlane.zig");
const timeline = @import("diagrams/timeline.zig");
const treemap = @import("diagrams/treemap.zig");
const treeview = @import("diagrams/treeview.zig");
const usecase = @import("diagrams/usecase.zig");
const venn = @import("diagrams/venn.zig");
const wardley = @import("diagrams/wardley.zig");
const xychart = @import("diagrams/xychart.zig");
const Options = @import("options.zig").Options;
const preprocess = @import("preprocess.zig");
const svg = @import("svg.zig");

/// Forwards to the caller's writer while counting bytes against the output
/// limit. Unbuffered, so `renderTo` needs no final flush and an overflow is
/// reported on the write that crosses the limit.
const LimitWriter = struct {
    child: *Io.Writer,
    limit: usize,
    written: usize = 0,
    exceeded: bool = false,
    interface: Io.Writer,

    fn init(child: *Io.Writer, limit: usize) LimitWriter {
        return .{
            .child = child,
            .limit = limit,
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = &.{},
            },
        };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *LimitWriter = @alignCast(@fieldParentPtr("interface", w));
        const total = Io.Writer.countSplat(data, splat);
        if (total > self.limit - self.written) {
            self.exceeded = true;
            return error.WriteFailed;
        }
        for (data[0 .. data.len - 1]) |bytes| {
            self.child.writeAll(bytes) catch return error.WriteFailed;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            self.child.writeAll(pattern) catch return error.WriteFailed;
        }
        self.written += total;
        return total;
    }
};

/// Renders `source` to `writer`. Parse and layout storage lives in `arena`;
/// nothing outlives the call except the bytes written to `writer`.
pub fn renderTo(
    arena: Allocator,
    writer: *Io.Writer,
    source: []const u8,
    opts: Options,
) !void {
    if (source.len > opts.limits.max_source_bytes) return error.SourceTooLong;
    const pre = try preprocess.run(arena, source);
    const sc = switch (detect.detect(pre.text)) {
        .diagram => |kind| switch (kind) {
            .agentflow => try agentflow.renderScene(arena, pre.text, opts),
            .architecture => try architecture.renderScene(arena, pre.text, opts),
            .block => try block.renderScene(arena, pre.text, opts),
            .c4 => try c4.renderScene(arena, pre.text, opts),
            .class => try class.renderScene(arena, pre.text, opts),
            .cynefin => try cynefin.renderScene(arena, pre.text, opts),
            .er => try er.renderScene(arena, pre.text, opts),
            .eventmodeling => try eventmodeling.renderScene(arena, pre.text, opts),
            .flowchart => try flowchart.renderScene(arena, pre.text, opts),
            .gantt => try gantt.renderScene(arena, pre.text, opts),
            .git => try git.renderScene(arena, pre.text, opts),
            .info => try info.renderScene(arena, pre.text, opts),
            .ishikawa => try ishikawa.renderScene(arena, pre.text, opts),
            .journey => try journey.renderScene(arena, pre.text, opts),
            .kanban => try kanban.renderScene(arena, pre.text, opts),
            .mindmap => try mindmap.renderScene(arena, pre.text, opts),
            .packet => try packet.renderScene(arena, pre.text, opts),
            .pie => try pie.renderScene(arena, pre.text, opts),
            .quadrant => try quadrant.renderScene(arena, pre.text, opts),
            .radar => try radar.renderScene(arena, pre.text, opts),
            .railroad => try railroad.renderScene(arena, pre.text, opts),
            .requirement => try requirement.renderScene(arena, pre.text, opts),
            .sankey => try sankey.renderScene(arena, pre.text, opts),
            .sequence => try sequence.renderScene(arena, pre.text, opts),
            .state => try state.renderScene(arena, pre.text, opts),
            .swimlane => try swimlane.renderScene(arena, pre.text, opts),
            .timeline => try timeline.renderScene(arena, pre.text, opts),
            .treemap => try treemap.renderScene(arena, pre.text, opts),
            .treeview => try treeview.renderScene(arena, pre.text, opts),
            .usecase => try usecase.renderScene(arena, pre.text, opts),
            .venn => try venn.renderScene(arena, pre.text, opts),
            .wardley => try wardley.renderScene(arena, pre.text, opts),
            .xychart => try xychart.renderScene(arena, pre.text, opts),
        },
        .unknown => return error.UnknownDiagram,
        .malformed_frontmatter => return error.MalformedFrontMatter,
        .error_diagram => return error.ErrorDiagram,
    };
    var limited: LimitWriter = .init(writer, opts.limits.max_output_bytes);
    svg.write(&sc, &limited.interface) catch |err| {
        if (err == error.WriteFailed and limited.exceeded) return error.OutputTooLong;
        return err;
    };
}

/// Renders `source` into a newly allocated byte slice owned by the caller.
/// The arena lives for the call, so no parse or layout memory escapes.
pub fn render(gpa: Allocator, source: []const u8, opts: Options) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try renderTo(arena, &out.writer, source, opts);
    return out.toOwnedSlice();
}

fn renderFixed(source: []const u8, opts: Options, buffer: []u8) ![]const u8 {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var writer: Io.Writer = .fixed(buffer);
    try renderTo(arena_state.allocator(), &writer, source, opts);
    return writer.buffered();
}

test "renderTo writes SVG and matches render" {
    const source = "pie title Pets adopted by volunteers\n" ++
        "    \"Dogs\" : 386\n    \"Cats\" : 85\n    \"Rats\" : 15\n";
    const opts: Options = .{};
    var buffer: [8192]u8 = undefined;
    const bytes = try renderFixed(source, opts, &buffer);

    const owned = try render(std.testing.allocator, source, opts);
    defer std.testing.allocator.free(owned);
    try std.testing.expectEqualStrings(owned, bytes);
    try std.testing.expectStringStartsWith(bytes, "<svg ");
    try std.testing.expect(mem.find(u8, bytes, ">Dogs</text>") != null);
}

test "render strips comments and frontmatter before pie parse" {
    const source = "---\n" ++
        "config:\n" ++
        "  pie:\n" ++
        "    donutHole: 0.2\n" ++
        "---\n" ++
        "pie showData\n" ++
        "    %% a comment\n" ++
        "    \"Calcium\" : 42.96\n" ++
        "    \"Iron\" : 5\n";
    const bytes = try render(std.testing.allocator, source, .{});
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(mem.find(u8, bytes, "Calcium: 42.96 (90%)") != null);
    try std.testing.expect(mem.find(u8, bytes, "Iron: 5 (10%)") != null);
}

test "error mapping" {
    var buffer: [256]u8 = undefined;
    const gpa = std.testing.allocator;

    try std.testing.expectError(
        error.SourceTooLong,
        renderFixed("pie\n\"a\" : 1\n", .{ .limits = .{ .max_source_bytes = 4 } }, &buffer),
    );
    try std.testing.expectError(error.UnknownDiagram, renderFixed("not a diagram", .{}, &buffer));
    try std.testing.expectError(
        error.MalformedFrontMatter,
        renderFixed("---\nno closing fence", .{}, &buffer),
    );
    try std.testing.expectError(error.ErrorDiagram, renderFixed("error", .{}, &buffer));
    try std.testing.expectError(
        error.OutputTooLong,
        renderFixed("pie\n\"a\" : 1\n", .{ .limits = .{ .max_output_bytes = 16 } }, &buffer),
    );
    // Pie errors propagate unchanged.
    try std.testing.expectError(
        error.NegativeValue,
        renderFixed("pie\n\"a\" : -1\n", .{}, &buffer),
    );
    // `render` frees its arena and output on failure.
    try std.testing.expectError(error.UnknownDiagram, render(gpa, "not a diagram", .{}));
    try std.testing.expectError(error.OutputTooLong, render(gpa, "pie\n\"a\" : 1\n", .{
        .limits = .{ .max_output_bytes = 16 },
    }));
}
