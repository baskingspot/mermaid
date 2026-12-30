//! Official corpus visual comparison suite.
//!
//! Every pair in `corpus/official/` is a diagram source next to the SVG that
//! Mermaid itself (mermaid@12.1.0 via mermaid-rs-renderer's comparison set)
//! rendered for it. Three captures are Mermaid syntax-error pages and are
//! skipped; the other 75 pairs run two independent gates:
//!
//! 1. Label parity: every visible text label in Mermaid's render appears in
//!    ours, comparing plain text across `<text>` and `<foreignObject>` labels.
//!    Mermaid's random generated git commit ids are compared by presence only,
//!    because our ids are deterministic decimal strings.
//! 2. Rasterization: pinned `resvg` with the controlled DejaVu font renders our
//!    SVG to a non-empty PNG with the view box's aspect ratio and no warnings.

const std = @import("std");
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;

const mermaid = @import("mermaid");

const Pair = struct {
    name: []const u8,
    source: []const u8,
    reference: []const u8,
};

fn loadPairs(arena: mem.Allocator) ![]Pair {
    const manifest = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/manifest.json",
        arena,
        .limited(1 << 20),
    );
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena, manifest, .{});
    const renders = root.object.get("official_renders") orelse return error.InvalidFixture;
    const diagrams = renders.object.get("diagrams") orelse return error.InvalidFixture;

    var pairs: std.ArrayList(Pair) = .empty;
    for (diagrams.array.items) |entry| {
        const name = entry.string;
        const source_path = try arena.print("corpus/official/{s}.mmd", .{name});
        const reference_path = try arena.print("corpus/official/{s}_official.svg", .{name});
        const reference = try Io.Dir.cwd().readFileAlloc(
            testing.io,
            reference_path,
            arena,
            .limited(8 << 20),
        );
        // Three captures in the upstream comparison set are Mermaid error
        // pages, not rendered diagrams. Skip them instead of demanding their
        // error text from our output.
        if (mem.find(u8, reference, "aria-roledescription=\"error\"") != null) continue;
        try pairs.append(arena, .{
            .name = name,
            .source = try Io.Dir.cwd().readFileAlloc(
                testing.io,
                source_path,
                arena,
                .limited(1 << 20),
            ),
            .reference = reference,
        });
    }
    return pairs.toOwnedSlice(arena);
}

/// Decodes the XML/HTML entities Mermaid labels use, including numeric forms.
/// Unknown entities stay as written.
fn decodeEntities(arena: mem.Allocator, input: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] != '&') {
            try out.append(arena, input[i]);
            i += 1;
            continue;
        }
        const semi = mem.findScalarPos(u8, input, i + 1, ';') orelse {
            try out.append(arena, input[i]);
            i += 1;
            continue;
        };
        const body = input[i + 1 .. semi];
        if (body.len == 0 or body.len > 12) {
            try out.append(arena, input[i]);
            i += 1;
            continue;
        }
        var decoded: ?u21 = null;
        if (body[0] == '#') {
            if (body.len > 1 and (body[1] == 'x' or body[1] == 'X')) {
                decoded = std.fmt.parseInt(u21, body[2..], 16) catch null;
            } else {
                decoded = std.fmt.parseInt(u21, body[1..], 10) catch null;
            }
        } else if (mem.eql(u8, body, "amp")) {
            decoded = '&';
        } else if (mem.eql(u8, body, "lt")) {
            decoded = '<';
        } else if (mem.eql(u8, body, "gt")) {
            decoded = '>';
        } else if (mem.eql(u8, body, "quot")) {
            decoded = '"';
        } else if (mem.eql(u8, body, "apos") or mem.eql(u8, body, "#39")) {
            decoded = '\'';
        } else if (mem.eql(u8, body, "nbsp")) {
            decoded = ' ';
        }
        if (decoded) |cp| {
            if (cp <= 0x10FFFF and !(cp >= 0xD800 and cp <= 0xDFFF)) {
                var buf: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &buf) catch 0;
                if (len > 0) {
                    try out.appendSlice(arena, buf[0..len]);
                    i = semi + 1;
                    continue;
                }
            }
        }
        try out.append(arena, input[i]);
        i += 1;
    }
    return out.toOwnedSlice(arena);
}

/// Collapses whitespace, decodes entities, and trims. NBSP counts as space.
fn normalizeLabel(arena: mem.Allocator, raw: []const u8) ![]const u8 {
    const decoded = try decodeEntities(arena, raw);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var pending_space = false;
    while (i < decoded.len) {
        const b = decoded[i];
        const nbsp = b == 0xC2 and i + 1 < decoded.len and decoded[i + 1] == 0xA0;
        if (nbsp or b == ' ' or b == '\t' or b == '\r' or b == '\n') {
            if (out.items.len > 0) pending_space = true;
            i += if (nbsp) 2 else 1;
            continue;
        }
        if (pending_space) {
            try out.append(arena, ' ');
            pending_space = false;
        }
        try out.append(arena, b);
        i += 1;
    }
    return out.toOwnedSlice(arena);
}

fn appendPiece(
    arena: mem.Allocator,
    labels: *std.ArrayList([]const u8),
    raw: []const u8,
) !void {
    var start: usize = 0;
    while (start <= raw.len) {
        const end = mem.findScalarPos(u8, raw, start, '\n') orelse raw.len;
        const normalized = try normalizeLabel(arena, raw[start..end]);
        if (normalized.len > 0) try labels.append(arena, normalized);
        if (end >= raw.len) break;
        start = end + 1;
    }
}

/// Extracts visible labels from an SVG. `<text>` content is always read;
/// `<foreignObject>` HTML is read when `foreign` is true. Style, script,
/// title, desc, and definitions are skipped.
fn extractLabels(
    arena: mem.Allocator,
    svg: []const u8,
    foreign: bool,
) ![]const []const u8 {
    const State = enum { normal, skip, text, foreign_object };
    var state: State = .normal;
    var skip_name: []const u8 = "";
    var labels: std.ArrayList([]const u8) = .empty;
    var buffer: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < svg.len) {
        const lt = mem.findScalarPos(u8, svg, i, '<') orelse svg.len;
        const text = svg[i..lt];
        switch (state) {
            .text, .foreign_object => try buffer.appendSlice(arena, text),
            else => {},
        }
        i = lt;
        if (i >= svg.len) break;
        if (mem.startsWith(u8, svg[i..], "<!--")) {
            i = (mem.find(u8, svg[i..], "-->") orelse svg.len - i) + i + 3;
            continue;
        }
        const gt = mem.findScalarPos(u8, svg, i + 1, '>') orelse break;
        const tag = mem.trim(u8, svg[i + 1 .. gt], " \t\r\n");
        i = gt + 1;
        const closing = tag.len > 0 and tag[0] == '/';
        var j: usize = if (closing) 1 else 0;
        const name_start = j;
        while (j < tag.len and tag[j] != ' ' and tag[j] != '\t' and tag[j] != '/') j += 1;
        const name = tag[name_start..j];

        switch (state) {
            .normal => {
                if (closing) continue;
                if (mem.eql(u8, name, "text")) {
                    buffer.clearRetainingCapacity();
                    state = .text;
                } else if (foreign and mem.eql(u8, name, "foreignObject")) {
                    buffer.clearRetainingCapacity();
                    state = .foreign_object;
                } else if (mem.eql(u8, name, "style") or
                    mem.eql(u8, name, "script") or
                    mem.eql(u8, name, "title") or
                    mem.eql(u8, name, "desc") or
                    mem.eql(u8, name, "defs"))
                {
                    skip_name = name;
                    state = .skip;
                }
            },
            .skip => {
                if (closing and mem.eql(u8, name, skip_name)) state = .normal;
            },
            .text => {
                if (closing and mem.eql(u8, name, "text")) {
                    try appendPiece(arena, &labels, buffer.items);
                    buffer.clearRetainingCapacity();
                    state = .normal;
                } else if (mem.eql(u8, name, "br") or mem.eql(u8, name, "br/")) {
                    try buffer.append(arena, '\n');
                } else if (mem.eql(u8, name, "tspan")) {
                    try buffer.append(arena, '\n');
                }
            },
            .foreign_object => {
                if (closing and mem.eql(u8, name, "foreignObject")) {
                    try appendPiece(arena, &labels, buffer.items);
                    buffer.clearRetainingCapacity();
                    state = .normal;
                } else if (mem.eql(u8, name, "br")) {
                    try buffer.append(arena, '\n');
                } else if (closing and (mem.eql(u8, name, "p") or
                    mem.eql(u8, name, "div") or
                    mem.eql(u8, name, "li")))
                {
                    try buffer.append(arena, '\n');
                }
            },
        }
    }
    return labels.toOwnedSlice(arena);
}

fn containsLabel(ours_joined: []const u8, needle: []const u8) bool {
    return mem.find(u8, ours_joined, needle) != null;
}

/// Mermaid generates `commit` ids as `<seq>-<7 random hex digits>`. The
/// suffix changes every run, so a reference capture cannot be compared by
/// value. Our renderer uses deterministic decimal ids by design.
fn isGeneratedGitCommitId(pair_name: []const u8, label: []const u8) bool {
    if (!mem.startsWith(u8, pair_name, "gitgraph_")) return false;
    const dash = mem.findScalar(u8, label, '-') orelse return false;
    if (dash == 0 or label.len - dash - 1 != 7) return false;
    for (label[0..dash]) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
    }
    for (label[dash + 1 ..]) |byte| {
        if (!std.ascii.isHex(byte)) return false;
    }
    return true;
}

test "official: every reference pair renders and has Mermaid's labels" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const pairs = try loadPairs(arena);
    try testing.expect(pairs.len >= 70);

    var missing_count: usize = 0;
    for (pairs) |pair| {
        const rendered = mermaid.render(gpa, pair.source, .{}) catch |err| {
            print("official {s}: render failed: {s}\n", .{ pair.name, @errorName(err) });
            return err;
        };
        defer gpa.free(rendered);

        const ours_labels = try extractLabels(arena, rendered, false);
        const ref_labels = try extractLabels(arena, pair.reference, true);
        var joined: std.ArrayList(u8) = .empty;
        for (ours_labels) |label| {
            if (joined.items.len > 0) try joined.append(arena, ' ');
            try joined.appendSlice(arena, label);
        }

        for (ref_labels) |label| {
            if (label.len == 0) continue;
            if (isGeneratedGitCommitId(pair.name, label)) continue;
            if (!containsLabel(joined.items, label)) {
                print("official {s}: missing label '{s}'\n", .{ pair.name, label });
                missing_count += 1;
                if (missing_count >= 20) return error.VisualMismatch;
            }
        }
    }
    if (missing_count != 0) return error.VisualMismatch;
    print("official: {d} pairs, label parity ok\n", .{pairs.len});
}

fn parseViewBox(svg: []const u8) ?[4]f32 {
    const marker = "viewBox=\"";
    const start = (mem.find(u8, svg, marker) orelse return null) + marker.len;
    const end = mem.findScalarPos(u8, svg, start, '"') orelse return null;
    var values: [4]f32 = undefined;
    var tokens = mem.tokenizeScalar(u8, svg[start..end], ' ');
    for (&values) |*value| {
        const token = tokens.next() orelse return null;
        value.* = std.fmt.parseFloat(f32, token) catch return null;
    }
    return values;
}

fn checkPngHeader(bytes: []const u8) ?struct { width: u32, height: u32 } {
    if (bytes.len < 24) return null;
    if (!mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return null;
    if (!mem.eql(u8, bytes[12..16], "IHDR")) return null;
    const width = mem.readInt(u32, bytes[16..20], .big);
    const height = mem.readInt(u32, bytes[20..24], .big);
    if (width == 0 or height == 0) return null;
    return .{ .width = width, .height = height };
}

test "official: resvg renders our output with the pinned font" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const font = testing.environ.getPosix("MERMAID_TEST_FONT") orelse {
        print("MERMAID_TEST_FONT is not set; run inside the dev shell\n", .{});
        return error.TestUnexpectedResult;
    };
    const pairs = try loadPairs(arena);
    try Io.Dir.cwd().createDirPath(testing.io, "zig-out/visual");

    for (pairs) |pair| {
        const rendered = try mermaid.render(gpa, pair.source, .{});
        defer gpa.free(rendered);
        const svg_path = try arena.print("zig-out/visual/{s}.svg", .{pair.name});
        const png_path = try arena.print("zig-out/visual/{s}.png", .{pair.name});
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = svg_path, .data = rendered });

        const run = try std.process.run(gpa, testing.io, .{
            .argv = &.{
                "resvg",
                "--use-font-file",
                font,
                "--skip-system-fonts",
                "--sans-serif-family",
                "DejaVu Sans",
                "--font-family",
                "DejaVu Sans",
                svg_path,
                png_path,
            },
        });
        defer gpa.free(run.stdout);
        defer gpa.free(run.stderr);
        if (!run.term.success()) {
            print("official {s}: resvg failed ({any}): {s}\n", .{
                pair.name, run.term, run.stderr,
            });
            return error.VisualMismatch;
        }
        if (run.stderr.len != 0) {
            print("official {s}: resvg warnings: {s}\n", .{ pair.name, run.stderr });
            return error.VisualMismatch;
        }
        const png = try Io.Dir.cwd().readFileAlloc(
            testing.io,
            png_path,
            arena,
            .limited(64 << 20),
        );
        const dims = checkPngHeader(png) orelse {
            print("official {s}: invalid PNG output\n", .{pair.name});
            return error.VisualMismatch;
        };
        const view_box = parseViewBox(rendered) orelse {
            print("official {s}: missing viewBox\n", .{pair.name});
            return error.VisualMismatch;
        };
        if (view_box[2] <= 0 or view_box[3] <= 0) {
            print("official {s}: invalid viewBox\n", .{pair.name});
            return error.VisualMismatch;
        }
        const want_ratio = view_box[2] / view_box[3];
        const got_ratio = @as(f32, @floatFromInt(dims.width)) /
            @as(f32, @floatFromInt(dims.height));
        if (@abs(want_ratio - got_ratio) > 0.08) {
            print("official {s}: PNG aspect {d}x{d} does not match viewBox\n", .{
                pair.name, dims.width, dims.height,
            });
            return error.VisualMismatch;
        }
    }
    print("official: {d} pairs rasterized by resvg with DejaVu\n", .{pairs.len});
}
