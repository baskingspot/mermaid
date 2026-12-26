//! Per-diagram phase rows: Parser, Layout, and Write over every docs example
//! of a kind, for modules that expose `parse` and `layout`. Splitting the
//! pipeline shows where a render row's time goes without timers inside the
//! library. `Write` reuses scenes built in setup, so it should report zero
//! allocations.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const mermaid = @import("mermaid");
const testingx = @import("testingx");

const diagram_table = @import("diagram_table.zig");
const fixtures = @import("fixtures.zig");

const Phase = enum { parse, layout, write };

pub fn register(b: *testingx.B) !void {
    inline for (diagram_table.all) |d| {
        if (comptime hasPhase(d.mod)) {
            try b.add("Parse/" ++ d.name, PhaseRow(d, .parse).run);
            try b.add("Layout/" ++ d.name, PhaseRow(d, .layout).run);
            try b.add("Write/" ++ d.name, PhaseRow(d, .write).run);
        }
    }
}

fn hasPhase(comptime mod: type) bool {
    return @hasDecl(mod, "parse") and @hasDecl(mod, "layout");
}

/// Diagram modules return concrete error sets that usually do not name
/// `UnsupportedDiagram`; widen before testing so the check compiles for all.
fn isUnsupported(err: anyerror) bool {
    return err == error.UnsupportedDiagram;
}

fn ModelOf(comptime mod: type) type {
    const parse_fn = @typeInfo(@TypeOf(mod.parse)).@"fn";
    const return_type = parse_fn.return_type.?;
    return @typeInfo(return_type).error_union.payload;
}

/// Calls `mod.layout` with a pointer for the two pointer-taking modules and
/// by value for the rest, so one compiles against every module's signature.
fn layoutCall(
    comptime mod: type,
    arena: Allocator,
    model: anytype,
    opts: mermaid.options.Options,
) !mermaid.scene.Scene {
    const Model = @typeInfo(@TypeOf(model)).pointer.child;
    const second = @typeInfo(@TypeOf(mod.layout)).@"fn".param_types[1].?;
    if (comptime second == *const Model) {
        return mod.layout(arena, model, opts);
    } else {
        return mod.layout(arena, model.*, opts);
    }
}

fn PhaseRow(comptime d: diagram_table.Diagram, comptime phase: Phase) type {
    return struct {
        fn run(b: *testingx.B) anyerror!void {
            switch (phase) {
                .parse => try runParse(b, d),
                .layout => try runLayout(b, d),
                .write => try runWrite(b, d),
            }
        }
    };
}

fn runParse(b: *testingx.B, comptime d: diagram_table.Diagram) !void {
    var setup_state: std.heap.ArenaAllocator = .init(b.allocator);
    defer setup_state.deinit();
    const setup_arena = setup_state.allocator();
    const examples = try fixtures.loadDocs(b, setup_arena, d.name);
    if (examples.len == 0) return error.EmptyDocsFixture;

    const cleaned = try setup_arena.alloc([]const u8, examples.len);
    var total: usize = 0;
    for (examples, 0..) |raw, i| {
        const pre = mermaid.preprocess.run(setup_arena, raw) catch |err| {
            std.debug.print(
                "bench: Parse/{s}: preprocess failed: {s}\n",
                .{ d.name, @errorName(err) },
            );
            return err;
        };
        cleaned[i] = pre.text;
        total += raw.len;
    }
    b.setBytes(@intCast(total));
    const hidden = b.blackBox(cleaned);

    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        for (hidden) |text| {
            var arena_state: std.heap.ArenaAllocator = .init(b.allocator);
            defer arena_state.deinit();
            var model = d.mod.parse(arena_state.allocator(), text) catch |err| {
                if (isUnsupported(err)) return b.skip();
                std.debug.print("bench: Parse/{s}: failed: {s}\n", .{ d.name, @errorName(err) });
                return err;
            };
            b.keepAlive(&model);
            sink +%= 1;
        }
    }
}

fn runLayout(b: *testingx.B, comptime d: diagram_table.Diagram) !void {
    const Model = ModelOf(d.mod);
    var setup_state: std.heap.ArenaAllocator = .init(b.allocator);
    defer setup_state.deinit();
    const setup_arena = setup_state.allocator();
    const examples = try fixtures.loadDocs(b, setup_arena, d.name);
    if (examples.len == 0) return error.EmptyDocsFixture;

    const models = try setup_arena.alloc(Model, examples.len);
    for (examples, 0..) |raw, i| {
        const pre = mermaid.preprocess.run(setup_arena, raw) catch |err| {
            std.debug.print(
                "bench: Layout/{s}: preprocess failed: {s}\n",
                .{ d.name, @errorName(err) },
            );
            return err;
        };
        models[i] = d.mod.parse(setup_arena, pre.text) catch |err| {
            if (isUnsupported(err)) return b.skip();
            std.debug.print("bench: Layout/{s}: parse failed: {s}\n", .{ d.name, @errorName(err) });
            return err;
        };
    }
    const hidden = b.blackBox(models);

    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        for (hidden) |*model| {
            var arena_state: std.heap.ArenaAllocator = .init(b.allocator);
            defer arena_state.deinit();
            const sc = layoutCall(d.mod, arena_state.allocator(), model, .{}) catch |err| {
                if (isUnsupported(err)) return b.skip();
                std.debug.print("bench: Layout/{s}: failed: {s}\n", .{ d.name, @errorName(err) });
                return err;
            };
            b.keepAlive(&sc);
            sink +%= sc.items.len;
        }
    }
}

fn runWrite(b: *testingx.B, comptime d: diagram_table.Diagram) !void {
    const Model = ModelOf(d.mod);
    var setup_state: std.heap.ArenaAllocator = .init(b.allocator);
    defer setup_state.deinit();
    const setup_arena = setup_state.allocator();
    const examples = try fixtures.loadDocs(b, setup_arena, d.name);
    if (examples.len == 0) return error.EmptyDocsFixture;

    const models = try setup_arena.alloc(Model, examples.len);
    const scenes = try setup_arena.alloc(mermaid.scene.Scene, examples.len);
    for (examples, 0..) |raw, i| {
        const pre = mermaid.preprocess.run(setup_arena, raw) catch |err| {
            std.debug.print(
                "bench: Write/{s}: preprocess failed: {s}\n",
                .{ d.name, @errorName(err) },
            );
            return err;
        };
        models[i] = d.mod.parse(setup_arena, pre.text) catch |err| {
            if (isUnsupported(err)) return b.skip();
            std.debug.print("bench: Write/{s}: parse failed: {s}\n", .{ d.name, @errorName(err) });
            return err;
        };
        scenes[i] = layoutCall(d.mod, setup_arena, &models[i], .{}) catch |err| {
            if (isUnsupported(err)) return b.skip();
            std.debug.print("bench: Write/{s}: layout failed: {s}\n", .{ d.name, @errorName(err) });
            return err;
        };
    }
    const buffer = try setup_arena.alloc(u8, fixtures.render_buffer_bytes);
    const hidden = b.blackBox(scenes);

    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        for (hidden) |*sc| {
            var writer: Io.Writer = .fixed(buffer);
            mermaid.svg.write(sc, &writer) catch |err| {
                std.debug.print(
                    "bench: Write/{s}: svg.write failed: {s}\n",
                    .{ d.name, @errorName(err) },
                );
                return err;
            };
            sink +%= writer.end;
        }
    }
}
