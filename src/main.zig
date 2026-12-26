//! `mermaid`: render a Mermaid diagram to SVG from the command line.
//!
//! Reads the input file, or stdin when no input (or `-`) is given, and writes
//! the SVG to stdout unless `-o PATH` is set. Exit status: 0 on success, 1 on
//! render or I/O error, 2 on a usage error. Errors go to stderr, never stdout.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const cli = @import("cli");
const mermaid = @import("mermaid");

const usage =
    \\usage: mermaid [-o PATH] [input]
    \\
    \\Render a Mermaid diagram to SVG. Reads [input], or stdin when it is
    \\omitted or `-`, and writes to stdout unless -o is given.
    \\
    \\options:
    \\  -o, --output PATH   write the SVG to PATH
    \\  -h, --help          show this help
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file: Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buffer);
    const stdout = &stdout_file.interface;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file: Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buffer);
    const stderr = &stderr_file.interface;

    var args: cli.Args = .init(init.minimal.args);
    defer args.deinit();

    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var help = false;
    while (args.next()) |token| switch (token) {
        .positional => |value| {
            if (input != null) {
                return usageError(stderr, "unexpected argument '{s}'", .{value});
            }
            input = value;
        },
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) {
                help = true;
            } else if (opt.is("output", 'o')) {
                output = args.takeValue(opt) orelse
                    return usageError(stderr, "option '{f}' requires a path", .{opt});
            } else {
                return usageError(stderr, "unknown option '{f}'", .{opt});
            }
        },
    };
    if (help) {
        try stdout.writeAll(usage);
        try stdout.flush();
        return 0;
    }

    const opts: mermaid.Options = .{};
    const max_source = opts.limits.max_source_bytes;
    const source = readSource(gpa, io, input, max_source + 1) catch |err| switch (err) {
        error.StreamTooLong => return fail(stderr, "source exceeds {d} bytes", .{max_source}),
        else => return fail(stderr, "cannot read input: {s}", .{@errorName(err)}),
    };
    defer gpa.free(source);

    const rendered = mermaid.render(gpa, source, opts) catch |err| switch (err) {
        error.SourceTooLong => return fail(stderr, "source exceeds {d} bytes", .{max_source}),
        else => return fail(stderr, "{s}", .{@errorName(err)}),
    };
    defer gpa.free(rendered);

    if (output) |path| {
        Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = rendered }) catch |err| {
            return fail(stderr, "cannot write {s}: {s}", .{ path, @errorName(err) });
        };
        return 0;
    }
    stdout.writeAll(rendered) catch |err| {
        return fail(stderr, "cannot write stdout: {s}", .{@errorName(err)});
    };
    stdout.flush() catch |err| {
        return fail(stderr, "cannot write stdout: {s}", .{@errorName(err)});
    };
    return 0;
}

/// Reads `path`, or stdin when `path` is null or `-`, up to `limit` bytes.
fn readSource(
    gpa: Allocator,
    io: Io,
    path: ?[]const u8,
    limit: usize,
) ![]u8 {
    if (path) |p| {
        if (!std.mem.eql(u8, p, "-")) {
            return Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(limit));
        }
    }
    var buffer: [4096]u8 = undefined;
    var reader: Io.File.Reader = .initStreaming(.stdin(), io, &buffer);
    return reader.interface.allocRemaining(gpa, .limited(limit));
}

fn fail(stderr: *Io.Writer, comptime format: []const u8, args: anytype) !u8 {
    try stderr.print("mermaid: " ++ format ++ "\n", args);
    try stderr.flush();
    return 1;
}

fn usageError(stderr: *Io.Writer, comptime format: []const u8, args: anytype) !u8 {
    try stderr.print("mermaid: " ++ format ++ "\n", args);
    try stderr.writeAll(usage);
    try stderr.flush();
    return 2;
}
