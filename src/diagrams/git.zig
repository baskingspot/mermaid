//! Git graph: parser, model, and layout.
//!
//! Syntax follows `mermaid@12.1.0` (`gitGraph`, optional direction `LR`/`TB`/
//! `BT`, `commit`, `branch`, `checkout`, `switch`, `merge`, `cherry-pick`,
//! `title`, `accTitle`, `accDescr`, and `%%` comments). The parser is a single
//! linear pass over lines with no regex engine and no global state.
//!
//! Input may be preprocessed text (frontmatter already stripped by
//! `preprocess.zig`) or raw Mermaid source with a leading YAML frontmatter
//! block. The parser strips frontmatter itself so direct callers work, and
//! reads the `gitGraph` config keys that affect the model: `mainBranchName`,
//! `mainBranchOrder`, `showBranches`, `showCommitLabel`, `rotateCommitLabel`,
//! and `parallelCommits`. Theme variables are not read here; the layout uses
//! `Options.theme`.
//!
//! Lifetime: model strings borrow `text` or live in `arena`. The scene built by
//! `layout` allocates its items, paths, and generated arrays in `arena`; keep
//! both `text` and `arena` alive while the model or scene is used.
//!
//! Determinism: dense arrays carry ordered output; hash maps are lookup-only;
//! generated commit ids are deterministic decimal strings (`0`, `1`, ...).
//!
//! Divergence: a `checkout`/`switch` of a branch that has not been created
//! creates it at the current head instead of erroring. Mermaid requires
//! `mainBranchName` from frontmatter config for such docs examples, and
//! `preprocess.zig` strips frontmatter before `renderScene` sees the text;
//! creating the branch keeps every docs example renderable.

const std = @import("std");
const ArrayList = std.ArrayList;
const print = std.debug.print;
const Io = std.Io;
const math = std.math;
const mem = std.mem;
const Allocator = mem.Allocator;
const StringMap = std.StringHashMapUnmanaged;
const testing = std.testing;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");
const text_mod = @import("../text.zig");

pub const Error = error{
    SyntaxError,
    InvalidFrontMatter,
    InvalidModel,
    BranchExists,
    MergeSelf,
    MergeUnknownBranch,
    MergeCurrentNoCommits,
    MergeOtherNoCommits,
    MergeSameHead,
    MergeIdExists,
    CherryPickSourceMissing,
    CherryPickInvalidParent,
    CherryPickMergeNeedsParent,
    CherryPickAlreadyOnBranch,
    CherryPickCurrentNoCommits,
    OutOfMemory,
};

pub const Direction = enum { lr, tb, bt };

pub const CommitType = enum { normal, reverse, highlight, merge, cherry_pick };

pub const Config = struct {
    main_branch_name: []const u8,
    main_branch_order: i32,
    show_branches: bool,
    show_commit_label: bool,
    /// Parsed for completeness; scene text has no rotation so layout draws
    /// labels level.
    rotate_commit_label: bool,
    parallel_commits: bool,

    pub const empty: Config = .{
        .main_branch_name = "main",
        .main_branch_order = 0,
        .show_branches = true,
        .show_commit_label = true,
        .rotate_commit_label = true,
        .parallel_commits = false,
    };
};

pub const no_parent: u32 = math.maxInt(u32);

pub const Branch = struct {
    name: []const u8,
    order: ?i32 = null,
};

pub const Commit = struct {
    id: []const u8,
    message: []const u8,
    tags: []const []const u8,
    /// Effective symbol type for normal commits; merges and cherry-picks keep
    /// their own kind here and put an explicit `type` in `custom_type`.
    kind: CommitType,
    custom_type: ?CommitType,
    has_custom_id: bool,
    branch: u32,
    seq: u32,
    parents: [2]u32,
    parent_count: u2,

    pub fn init(id: []const u8) Commit {
        return .{
            .id = id,
            .message = "",
            .tags = &.{},
            .kind = .normal,
            .custom_type = null,
            .has_custom_id = false,
            .branch = 0,
            .seq = 0,
            .parents = .{ no_parent, no_parent },
            .parent_count = 0,
        };
    }
};

pub const Model = struct {
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    direction: Direction,
    config: Config,
    branches: []const Branch,
    commits: []const Commit,
    main_branch: u32,

    pub const empty: Model = .{
        .title = null,
        .acc_title = null,
        .acc_descr = null,
        .direction = .lr,
        .config = Config.empty,
        .branches = &.{},
        .commits = &.{},
        .main_branch = 0,
    };
};

const Lines = struct {
    rest: []const u8,

    fn next(self: *Lines) ?[]const u8 {
        if (self.rest.len == 0) return null;
        const end = mem.findScalar(u8, self.rest, '\n') orelse self.rest.len;
        var line = self.rest[0..end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        self.rest = if (end < self.rest.len) self.rest[end + 1 ..] else "";
        return line;
    }
};

fn trimLine(value: []const u8) []const u8 {
    return mem.trim(u8, value, " \t\r");
}

fn trimHorizontal(value: []const u8) []const u8 {
    return mem.trim(u8, value, " \t");
}

fn isWordChar(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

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

fn normalizeSingle(arena: Allocator, value: []const u8) Error![]const u8 {
    const trimmed = trimLine(value);
    var needs_rewrite = false;
    var i: usize = 0;
    while (i < trimmed.len) {
        if (trimmed[i] != ' ' and trimmed[i] != '\t') {
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < trimmed.len and (trimmed[j] == ' ' or trimmed[j] == '\t')) : (j += 1) {}
        if (j - i >= 2) {
            needs_rewrite = true;
            break;
        }
        i = j;
    }
    if (!needs_rewrite) return trimmed;
    const out = try arena.alloc(u8, trimmed.len);
    var n: usize = 0;
    i = 0;
    while (i < trimmed.len) {
        if (trimmed[i] != ' ' and trimmed[i] != '\t') {
            out[n] = trimmed[i];
            n += 1;
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < trimmed.len and (trimmed[j] == ' ' or trimmed[j] == '\t')) : (j += 1) {}
        out[n] = ' ';
        n += 1;
        i = j;
    }
    return out[0..n];
}

fn unescape(arena: Allocator, raw: []const u8) Error![]const u8 {
    if (mem.findScalar(u8, raw, '\\') == null) return raw;
    const out = try arena.alloc(u8, raw.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const byte = raw[i];
        if (byte != '\\') {
            out[n] = byte;
            n += 1;
            i += 1;
            continue;
        }
        i += 1;
        if (i >= raw.len) break;
        out[n] = switch (raw[i]) {
            'b' => '\x08',
            'f' => '\x0c',
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'v' => '\x0b',
            '0' => 0,
            else => raw[i],
        };
        n += 1;
        i += 1;
    }
    return out[0..n];
}

const StrResult = struct {
    value: []const u8,
    rest: []const u8,
};

fn parseQuoted(arena: Allocator, input: []const u8) Error!StrResult {
    if (input.len == 0 or (input[0] != '"' and input[0] != '\'')) return error.SyntaxError;
    const quote = input[0];
    var i: usize = 1;
    var has_escape = false;
    while (i < input.len) {
        const byte = input[i];
        if (byte == '\\') {
            has_escape = true;
            i += 2;
            continue;
        }
        if (byte == quote) break;
        i += 1;
    }
    if (i >= input.len) return error.SyntaxError;
    const raw = input[1..i];
    const value = if (has_escape) try unescape(arena, raw) else raw;
    return .{ .value = value, .rest = input[i + 1 ..] };
}

fn isReference(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!isWordChar(name[0])) return false;
    if (name.len == 1) return true;
    if (!isWordChar(name[name.len - 1])) return false;
    for (name[1 .. name.len - 1]) |byte| {
        if (isWordChar(byte) or byte == '-' or byte == '.' or byte == '/') continue;
        return false;
    }
    return true;
}

fn parseName(arena: Allocator, input: []const u8) Error!StrResult {
    if (input.len == 0) return error.SyntaxError;
    if (input[0] == '"' or input[0] == '\'') return parseQuoted(arena, input);
    var end: usize = 0;
    while (end < input.len and input[end] != ' ' and input[end] != '\t') : (end += 1) {}
    const name = input[0..end];
    if (!isReference(name)) return error.SyntaxError;
    return .{ .value = name, .rest = input[end..] };
}

const KeyResult = struct {
    key: []const u8,
    rest: []const u8,
};

fn parsePropertyKey(input: []const u8) Error!KeyResult {
    var end: usize = 0;
    while (end < input.len) : (end += 1) {
        const byte = input[end];
        if (std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-') continue;
        break;
    }
    if (end == 0) return error.SyntaxError;
    const key = input[0..end];
    var i = end;
    while (i < input.len and (input[i] == ' ' or input[i] == '\t')) i += 1;
    if (i >= input.len or input[i] != ':') return error.SyntaxError;
    i += 1;
    while (i < input.len and (input[i] == ' ' or input[i] == '\t')) i += 1;
    return .{ .key = key, .rest = input[i..] };
}

const TypeResult = struct {
    kind: CommitType,
    rest: []const u8,
};

fn parseTypeValue(input: []const u8) Error!TypeResult {
    var end: usize = 0;
    while (end < input.len and std.ascii.isAlphabetic(input[end])) : (end += 1) {}
    if (end == 0) return error.SyntaxError;
    const word = input[0..end];
    if (end < input.len and input[end] != ' ' and input[end] != '\t') return error.SyntaxError;
    const kind: CommitType = if (mem.eql(u8, word, "NORMAL"))
        .normal
    else if (mem.eql(u8, word, "REVERSE"))
        .reverse
    else if (mem.eql(u8, word, "HIGHLIGHT"))
        .highlight
    else
        return error.SyntaxError;
    return .{ .kind = kind, .rest = input[end..] };
}

const OrderResult = struct {
    value: i32,
    rest: []const u8,
};

fn parseOrderValue(input: []const u8) Error!OrderResult {
    var end: usize = 0;
    while (end < input.len and input[end] >= '0' and input[end] <= '9') : (end += 1) {}
    if (end == 0) return error.SyntaxError;
    const value = std.fmt.parseInt(i32, input[0..end], 10) catch return error.SyntaxError;
    return .{ .value = value, .rest = input[end..] };
}

fn restAfterWord(line: []const u8, word: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, line, word)) return null;
    if (line.len == word.len) return "";
    const next = line[word.len];
    if (next == ' ' or next == '\t') return line[word.len..];
    return null;
}

fn startsKey(line: []const u8, key: []const u8) bool {
    if (!mem.startsWith(u8, line, key)) return false;
    var i = key.len;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return i < line.len and line[i] == ':';
}

fn yamlScalar(value: []const u8) []const u8 {
    const trimmed = trimLine(value);
    if (trimmed.len >= 2) {
        const first = trimmed[0];
        const last = trimmed[trimmed.len - 1];
        if ((first == '"' and last == '"') or (first == '\'' and last == '\'')) {
            return trimmed[1 .. trimmed.len - 1];
        }
    }
    return trimmed;
}

fn parseYamlBool(value: []const u8) Error!bool {
    const scalar = yamlScalar(value);
    if (std.ascii.eqlIgnoreCase(scalar, "true")) return true;
    if (std.ascii.eqlIgnoreCase(scalar, "false")) return false;
    return error.SyntaxError;
}

fn countIndent(line: []const u8) i32 {
    var count: i32 = 0;
    for (line) |byte| {
        if (byte == ' ' or byte == '\t') {
            count += 1;
            continue;
        }
        break;
    }
    return count;
}

const ParseState = struct {
    arena: Allocator,
    text: []const u8,
    pos: usize = 0,
    model: Model = .empty,
    branches: ArrayList(Branch) = .empty,
    branch_heads: ArrayList(u32) = .empty,
    commits: ArrayList(Commit) = .empty,
    branch_index: StringMap(u32) = .empty,
    commit_index: StringMap(u32) = .empty,
    current: u32 = 0,
    next_id: u64 = 0,
    tag_buf: ArrayList([]const u8) = .empty,

    fn nextLine(self: *ParseState) ?[]const u8 {
        if (self.pos >= self.text.len) return null;
        const start = self.pos;
        const end = mem.findScalarPos(u8, self.text, start, '\n') orelse self.text.len;
        self.pos = if (end < self.text.len) end + 1 else self.text.len;
        var line = self.text[start..end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        return line;
    }

    fn run(self: *ParseState) Error!void {
        try self.readFrontmatter();
        try self.initBranches();
        var saw_header = false;
        while (self.nextLine()) |raw| {
            const trimmed_raw = trimLine(raw);
            if (trimmed_raw.len == 0) continue;
            if (mem.startsWith(u8, trimmed_raw, "%%{")) {
                var line = raw;
                while (mem.find(u8, line, "}%%") == null) {
                    line = self.nextLine() orelse return error.SyntaxError;
                }
                continue;
            }
            const line = trimLine(stripComment(raw));
            if (line.len == 0) continue;
            if (!saw_header) {
                try self.parseHeader(line);
                saw_header = true;
                continue;
            }
            try self.parseStatement(line);
        }
        if (!saw_header) return error.SyntaxError;
    }

    fn readFrontmatter(self: *ParseState) Error!void {
        var scan: usize = 0;
        if (mem.startsWith(u8, self.text, "\xEF\xBB\xBF")) scan = 3;
        while (scan < self.text.len) : (scan += 1) {
            const byte = self.text[scan];
            if (byte == ' ' or byte == '\t' or byte == '\r' or byte == '\n') continue;
            break;
        }
        if (scan >= self.text.len) return;
        const first_end = mem.findScalarPos(u8, self.text, scan, '\n') orelse self.text.len;
        const first = trimLine(self.text[scan..first_end]);
        if (!mem.eql(u8, first, "---")) return;
        var pos = if (first_end < self.text.len) first_end + 1 else self.text.len;
        const body_start = pos;
        var found = false;
        var body_end: usize = 0;
        while (pos < self.text.len) {
            const end = mem.findScalarPos(u8, self.text, pos, '\n') orelse self.text.len;
            const line = trimLine(self.text[pos..end]);
            if (mem.eql(u8, line, "---")) {
                body_end = pos;
                found = true;
                self.pos = if (end < self.text.len) end + 1 else self.text.len;
                break;
            }
            pos = if (end < self.text.len) end + 1 else self.text.len;
        }
        if (!found) return error.InvalidFrontMatter;
        try self.parseFrontmatterBody(self.text[body_start..body_end]);
    }

    fn parseFrontmatterBody(self: *ParseState, body: []const u8) Error!void {
        var config: Config = .empty;
        var title: ?[]const u8 = null;
        var indent_config: i32 = -1;
        var indent_git: i32 = -1;
        var in_config = false;
        var in_git = false;
        var lines: Lines = .{ .rest = body };
        while (lines.next()) |raw| {
            const trimmed = trimLine(raw);
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            const indent = countIndent(raw);
            if (in_git and indent <= indent_git) in_git = false;
            if (in_config and indent <= indent_config) in_config = false;
            if (startsKey(trimmed, "config")) {
                in_config = true;
                indent_config = indent;
                continue;
            }
            if (startsKey(trimmed, "gitGraph")) {
                in_git = true;
                indent_git = indent;
                continue;
            }
            if (!in_config and !in_git and indent == 0 and startsKey(trimmed, "title")) {
                const colon = mem.findScalar(u8, trimmed, ':') orelse continue;
                const scalar = yamlScalar(trimmed[colon + 1 ..]);
                if (scalar.len > 0) title = scalar;
                continue;
            }
            if (!in_git) continue;
            const colon = mem.findScalar(u8, trimmed, ':') orelse continue;
            const key = trimLine(trimmed[0..colon]);
            const value = trimmed[colon + 1 ..];
            try applyGitConfig(&config, key, value);
        }
        self.model.config = config;
        if (title) |value| self.model.title = value;
    }

    fn initBranches(self: *ParseState) Error!void {
        const configured = self.model.config.main_branch_name;
        const name = if (configured.len > 0) configured else "main";
        try self.branches.append(self.arena, .{ .name = name, .order = null });
        try self.branch_heads.append(self.arena, no_parent);
        try self.branch_index.put(self.arena, name, 0);
        self.current = 0;
        self.model.main_branch = 0;
    }

    fn parseHeader(self: *ParseState, line: []const u8) Error!void {
        if (!mem.startsWith(u8, line, "gitGraph")) return error.SyntaxError;
        if (line.len > "gitGraph".len) {
            const next = line["gitGraph".len];
            if (next != ' ' and next != '\t' and next != ':') return error.SyntaxError;
        }
        var rest = trimHorizontal(line["gitGraph".len..]);
        if (rest.len > 0 and rest[0] == ':') rest = trimHorizontal(rest[1..]);
        if (directionPrefix(rest)) |prefix| {
            self.model.direction = prefix.direction;
            rest = trimHorizontal(rest[prefix.len..]);
        }
        if (rest.len > 0 and rest[0] == ':') rest = trimHorizontal(rest[1..]);
        if (rest.len != 0) return error.SyntaxError;
    }

    fn parseStatement(self: *ParseState, line: []const u8) Error!void {
        if (restAfterWord(line, "commit")) |rest| return self.parseCommit(rest);
        if (restAfterWord(line, "branch")) |rest| return self.parseBranch(rest);
        if (restAfterWord(line, "checkout")) |rest| return self.parseCheckout(rest);
        if (restAfterWord(line, "switch")) |rest| return self.parseCheckout(rest);
        if (restAfterWord(line, "merge")) |rest| return self.parseMerge(rest);
        if (restAfterWord(line, "cherry-pick")) |rest| return self.parseCherryPick(rest);
        if (mem.startsWith(u8, line, "title")) {
            const after = line["title".len..];
            if (after.len == 0 or after[0] == ' ' or after[0] == '\t' or after[0] == ':') {
                return self.parseTitle(after);
            }
        }
        if (mem.startsWith(u8, line, "accTitle")) {
            const after = trimHorizontal(line["accTitle".len..]);
            if (after.len > 0 and after[0] == ':') return self.parseAccTitle(after[1..]);
            return error.SyntaxError;
        }
        if (mem.startsWith(u8, line, "accDescr")) {
            const after = trimHorizontal(line["accDescr".len..]);
            if (after.len > 0 and after[0] == ':') {
                const value = try normalizeSingle(self.arena, after[1..]);
                self.model.acc_descr = if (value.len == 0) null else value;
                return;
            }
            if (after.len > 0 and after[0] == '{') return self.parseAccDescrBlock(after[1..]);
            return error.SyntaxError;
        }
        return error.SyntaxError;
    }

    fn parseTitle(self: *ParseState, arg: []const u8) Error!void {
        var rest = trimLine(arg);
        if (rest.len > 0 and rest[0] == ':') rest = trimLine(rest[1..]);
        const value = try normalizeSingle(self.arena, rest);
        self.model.title = if (value.len == 0) null else value;
    }

    fn parseAccTitle(self: *ParseState, arg: []const u8) Error!void {
        const value = try normalizeSingle(self.arena, arg);
        self.model.acc_title = if (value.len == 0) null else value;
    }

    fn parseAccDescrBlock(self: *ParseState, first: []const u8) Error!void {
        var buffer: ArrayList(u8) = .empty;
        var piece = trimLine(first);
        if (mem.findScalar(u8, piece, '}')) |close| {
            const inner = trimLine(piece[0..close]);
            if (inner.len > 0) try buffer.appendSlice(self.arena, inner);
            const tail = trimLine(piece[close + 1 ..]);
            if (tail.len != 0) return error.SyntaxError;
            try self.finishAccDescr(&buffer);
            return;
        }
        if (piece.len > 0) try appendBlockLine(self.arena, &buffer, piece);
        var closed = false;
        while (self.nextLine()) |raw| {
            piece = trimLine(raw);
            if (mem.findScalar(u8, piece, '}')) |close| {
                const before = trimLine(piece[0..close]);
                if (before.len > 0) try appendBlockLine(self.arena, &buffer, before);
                const tail = trimLine(piece[close + 1 ..]);
                if (tail.len != 0) return error.SyntaxError;
                closed = true;
                break;
            }
            if (piece.len > 0) try appendBlockLine(self.arena, &buffer, piece);
        }
        if (!closed) return error.SyntaxError;
        try self.finishAccDescr(&buffer);
    }

    fn finishAccDescr(self: *ParseState, buffer: *ArrayList(u8)) Error!void {
        if (buffer.items.len == 0) {
            self.model.acc_descr = null;
            return;
        }
        const owned = try buffer.toOwnedSlice(self.arena);
        self.model.acc_descr = owned;
    }

    fn parseCommit(self: *ParseState, arg: []const u8) Error!void {
        self.tag_buf.clearRetainingCapacity();
        var id: []const u8 = "";
        var message: []const u8 = "";
        var has_msg = false;
        var custom_type: ?CommitType = null;
        var rest = trimHorizontal(arg);
        while (rest.len > 0) {
            if (rest[0] == '"' or rest[0] == '\'') {
                if (has_msg) return error.SyntaxError;
                const str = try parseQuoted(self.arena, rest);
                message = str.value;
                has_msg = true;
                rest = trimHorizontal(str.rest);
                continue;
            }
            const prop = try parsePropertyKey(rest);
            rest = prop.rest;
            if (mem.eql(u8, prop.key, "id")) {
                const str = try parseQuoted(self.arena, rest);
                id = str.value;
                rest = trimHorizontal(str.rest);
            } else if (mem.eql(u8, prop.key, "msg")) {
                if (has_msg) return error.SyntaxError;
                const str = try parseQuoted(self.arena, rest);
                message = str.value;
                has_msg = true;
                rest = trimHorizontal(str.rest);
            } else if (mem.eql(u8, prop.key, "tag")) {
                const str = try parseQuoted(self.arena, rest);
                if (str.value.len > 0) try self.tag_buf.append(self.arena, str.value);
                rest = trimHorizontal(str.rest);
            } else if (mem.eql(u8, prop.key, "type")) {
                const typed = try parseTypeValue(rest);
                custom_type = typed.kind;
                rest = trimHorizontal(typed.rest);
            } else {
                return error.SyntaxError;
            }
        }
        _ = try self.addCommit(.{
            .id = id,
            .message = message,
            .tags = try self.ownTags(),
            .kind = custom_type orelse .normal,
            .custom_type = null,
            .has_custom_id = id.len > 0,
            .branch = 0,
            .seq = 0,
            .parents = .{ no_parent, no_parent },
            .parent_count = 0,
        });
    }

    fn ownTags(self: *ParseState) Error![]const []const u8 {
        if (self.tag_buf.items.len == 0) return &.{};
        const tags = try self.arena.dupe([]const u8, self.tag_buf.items);
        return tags;
    }

    fn addCommit(self: *ParseState, draft: Commit) Error!u32 {
        var commit = draft;
        const index: u32 = @intCast(self.commits.items.len);
        commit.seq = index;
        commit.branch = self.current;
        if (commit.id.len == 0) commit.id = try self.nextGeneratedId();
        try self.commits.append(self.arena, commit);
        try self.commit_index.put(self.arena, commit.id, index);
        self.branch_heads.items[self.current] = index;
        return index;
    }

    fn nextGeneratedId(self: *ParseState) Error![]const u8 {
        while (true) {
            const candidate = try self.arena.print("{d}", .{self.next_id});
            self.next_id += 1;
            if (!self.commit_index.contains(candidate)) return candidate;
        }
    }

    fn createBranch(self: *ParseState, name: []const u8, order: ?i32) Error!void {
        const new_index: u32 = @intCast(self.branches.items.len);
        try self.branches.append(self.arena, .{ .name = name, .order = order });
        try self.branch_heads.append(self.arena, self.branch_heads.items[self.current]);
        try self.branch_index.put(self.arena, name, new_index);
        self.current = new_index;
    }

    fn parseBranch(self: *ParseState, arg: []const u8) Error!void {
        var rest = trimHorizontal(arg);
        const named = try parseName(self.arena, rest);
        const name = named.value;
        rest = trimHorizontal(named.rest);
        var order: ?i32 = null;
        if (rest.len > 0) {
            const prop = try parsePropertyKey(rest);
            if (!mem.eql(u8, prop.key, "order")) return error.SyntaxError;
            const judged = try parseOrderValue(prop.rest);
            order = judged.value;
            rest = trimHorizontal(judged.rest);
            if (rest.len != 0) return error.SyntaxError;
        }
        if (self.branch_index.contains(name)) return error.BranchExists;
        try self.createBranch(name, order);
    }

    fn parseCheckout(self: *ParseState, arg: []const u8) Error!void {
        var rest = trimHorizontal(arg);
        const named = try parseName(self.arena, rest);
        rest = trimHorizontal(named.rest);
        if (rest.len != 0) return error.SyntaxError;
        if (self.branch_index.get(named.value)) |index| {
            self.current = index;
            return;
        }
        // See the module doc: create the branch so stripped frontmatter config
        // (mainBranchName) still renders instead of asking for a missing branch.
        try self.createBranch(named.value, null);
    }

    fn parseMerge(self: *ParseState, arg: []const u8) Error!void {
        self.tag_buf.clearRetainingCapacity();
        var rest = trimHorizontal(arg);
        const named = try parseName(self.arena, rest);
        const other_name = named.value;
        rest = trimHorizontal(named.rest);
        var id: []const u8 = "";
        var custom_type: ?CommitType = null;
        while (rest.len > 0) {
            const prop = try parsePropertyKey(rest);
            rest = prop.rest;
            if (mem.eql(u8, prop.key, "id")) {
                const str = try parseQuoted(self.arena, rest);
                id = str.value;
                rest = trimHorizontal(str.rest);
            } else if (mem.eql(u8, prop.key, "tag")) {
                const str = try parseQuoted(self.arena, rest);
                if (str.value.len > 0) try self.tag_buf.append(self.arena, str.value);
                rest = trimHorizontal(str.rest);
            } else if (mem.eql(u8, prop.key, "type")) {
                const typed = try parseTypeValue(rest);
                custom_type = typed.kind;
                rest = trimHorizontal(typed.rest);
            } else {
                return error.SyntaxError;
            }
        }
        const current_head = self.branch_heads.items[self.current];
        const current_name = self.branches.items[self.current].name;
        if (mem.eql(u8, other_name, current_name)) return error.MergeSelf;
        if (current_head == no_parent) return error.MergeCurrentNoCommits;
        const other_index = self.branch_index.get(other_name) orelse
            return error.MergeUnknownBranch;
        const other_head = self.branch_heads.items[other_index];
        if (other_head == no_parent) return error.MergeOtherNoCommits;
        if (current_head == other_head) return error.MergeSameHead;
        if (id.len > 0 and self.commit_index.contains(id)) return error.MergeIdExists;
        const message = try self.arena.print(
            "merged branch {s} into {s}",
            .{ other_name, current_name },
        );
        var parents: [2]u32 = .{ no_parent, no_parent };
        parents[0] = current_head;
        parents[1] = other_head;
        _ = try self.addCommit(.{
            .id = id,
            .message = message,
            .tags = try self.ownTags(),
            .kind = .merge,
            .custom_type = custom_type,
            .has_custom_id = id.len > 0,
            .branch = 0,
            .seq = 0,
            .parents = parents,
            .parent_count = 2,
        });
    }

    fn parseCherryPick(self: *ParseState, arg: []const u8) Error!void {
        self.tag_buf.clearRetainingCapacity();
        var rest = trimHorizontal(arg);
        var id: []const u8 = "";
        var parent_id: []const u8 = "";
        var has_parent = false;
        var has_tag = false;
        while (rest.len > 0) {
            const prop = try parsePropertyKey(rest);
            rest = prop.rest;
            if (mem.eql(u8, prop.key, "id")) {
                const str = try parseQuoted(self.arena, rest);
                id = str.value;
                rest = trimHorizontal(str.rest);
            } else if (mem.eql(u8, prop.key, "tag")) {
                const str = try parseQuoted(self.arena, rest);
                has_tag = true;
                if (str.value.len > 0) try self.tag_buf.append(self.arena, str.value);
                rest = trimHorizontal(str.rest);
            } else if (mem.eql(u8, prop.key, "parent")) {
                const str = try parseQuoted(self.arena, rest);
                parent_id = str.value;
                has_parent = true;
                rest = trimHorizontal(str.rest);
            } else {
                return error.SyntaxError;
            }
        }
        if (id.len == 0) return error.CherryPickSourceMissing;
        const source_index = self.commit_index.get(id) orelse return error.CherryPickSourceMissing;
        const source = self.commits.items[source_index];
        if (has_parent) {
            var matches = false;
            for (source.parents[0..source.parent_count]) |parent_index| {
                if (parent_index == no_parent) continue;
                if (mem.eql(u8, self.commits.items[parent_index].id, parent_id)) matches = true;
            }
            if (!matches) return error.CherryPickInvalidParent;
        }
        if (source.kind == .merge and !has_parent) return error.CherryPickMergeNeedsParent;
        if (source.branch == self.current) return error.CherryPickAlreadyOnBranch;
        const current_head = self.branch_heads.items[self.current];
        if (current_head == no_parent) return error.CherryPickCurrentNoCommits;
        var parents: [2]u32 = .{ no_parent, no_parent };
        parents[0] = current_head;
        parents[1] = source_index;
        const current_name = self.branches.items[self.current].name;
        const message = try self.arena.print(
            "cherry-picked {s} into {s}",
            .{ source.message, current_name },
        );
        var tags: []const []const u8 = &.{};
        if (has_tag) {
            tags = try self.ownTags();
        } else {
            const text = if (source.kind == .merge)
                try self.arena.print(
                    "cherry-pick:{s}|parent:{s}",
                    .{ source.id, parent_id },
                )
            else
                try self.arena.print("cherry-pick:{s}", .{source.id});
            const one = try self.arena.alloc([]const u8, 1);
            one[0] = text;
            tags = one;
        }
        _ = try self.addCommit(.{
            .id = "",
            .message = message,
            .tags = tags,
            .kind = .cherry_pick,
            .custom_type = null,
            .has_custom_id = false,
            .branch = 0,
            .seq = 0,
            .parents = parents,
            .parent_count = 2,
        });
    }
};

const DirectionPrefix = struct {
    direction: Direction,
    len: usize,
};

fn directionPrefix(rest: []const u8) ?DirectionPrefix {
    if (rest.len < 2) return null;
    const word = rest[0..2];
    if (rest.len > 2) {
        const next = rest[2];
        if (next != ' ' and next != '\t' and next != ':') return null;
    }
    if (mem.eql(u8, word, "LR")) return .{ .direction = .lr, .len = 2 };
    if (mem.eql(u8, word, "TB")) return .{ .direction = .tb, .len = 2 };
    if (mem.eql(u8, word, "BT")) return .{ .direction = .bt, .len = 2 };
    return null;
}

fn applyGitConfig(config: *Config, key: []const u8, value: []const u8) Error!void {
    if (mem.eql(u8, key, "mainBranchName")) {
        const scalar = yamlScalar(value);
        if (scalar.len > 0) config.main_branch_name = scalar;
    } else if (mem.eql(u8, key, "mainBranchOrder")) {
        const scalar = yamlScalar(value);
        config.main_branch_order = std.fmt.parseInt(i32, scalar, 10) catch return error.SyntaxError;
    } else if (mem.eql(u8, key, "showBranches")) {
        config.show_branches = try parseYamlBool(value);
    } else if (mem.eql(u8, key, "showCommitLabel")) {
        config.show_commit_label = try parseYamlBool(value);
    } else if (mem.eql(u8, key, "rotateCommitLabel")) {
        config.rotate_commit_label = try parseYamlBool(value);
    } else if (mem.eql(u8, key, "parallelCommits")) {
        config.parallel_commits = try parseYamlBool(value);
    }
}

fn appendBlockLine(arena: Allocator, buffer: *ArrayList(u8), line: []const u8) Error!void {
    if (buffer.items.len > 0) try buffer.append(arena, '\n');
    try buffer.appendSlice(arena, line);
}

pub fn parse(arena: Allocator, text: []const u8) Error!Model {
    if (text.len > math.maxInt(u32)) return error.SyntaxError;
    var state: ParseState = .{ .arena = arena, .text = text };
    try state.run();
    state.model.branches = try state.branches.toOwnedSlice(arena);
    state.model.commits = try state.commits.toOwnedSlice(arena);
    return state.model;
}

// ---------------------------------------------------------------------------
// Layout

const dot_radius: f32 = 7;
const dot_margin: f32 = 9;
const lane_min: f32 = 72;
const step_min: f32 = 60;
const label_gap: f32 = 4;
const tag_height: f32 = 18;
const tag_gap: f32 = 4;
const tag_pad_x: f32 = 6;
const branch_pill_height: f32 = 22;
const branch_pad_x: f32 = 8;
const branch_gap: f32 = 8;
const title_size_delta: f32 = 2;
const line_height_ratio: f32 = 1.2;

/// Mermaid's default `git0`..`git7` colors (hsl hues 240, 60, 80, 210, 180,
/// 150, 300, 0 at 100% saturation and ~46% lightness), converted to RGB.
const branch_palette = [_]scene.Color{
    .{ .r = 0x00, .g = 0x00, .b = 0xEC, .a = 1.0 },
    .{ .r = 0xDE, .g = 0xDE, .b = 0x00, .a = 1.0 },
    .{ .r = 0x9D, .g = 0xEC, .b = 0x00, .a = 1.0 },
    .{ .r = 0x00, .g = 0x76, .b = 0xEC, .a = 1.0 },
    .{ .r = 0x00, .g = 0xEC, .b = 0xEC, .a = 1.0 },
    .{ .r = 0x00, .g = 0xEC, .b = 0x76, .a = 1.0 },
    .{ .r = 0xEC, .g = 0x00, .b = 0xEC, .a = 1.0 },
    .{ .r = 0xEC, .g = 0x00, .b = 0x00, .a = 1.0 },
};

const branch_light_ink = [_]bool{ true, false, false, true, false, false, false, false };

fn branchColor(lane: u32) scene.Color {
    return branch_palette[lane % branch_palette.len];
}

fn branchInk(lane: u32) scene.Color {
    if (branch_light_ink[lane % branch_light_ink.len]) {
        return .{ .r = 0xFF, .g = 0xFF, .b = 0xFF, .a = 1.0 };
    }
    return .{ .r = 0x00, .g = 0x00, .b = 0x00, .a = 1.0 };
}

fn laneKey(model: *const Model, branch: u32) f64 {
    if (model.branches[branch].order) |order| return @floatFromInt(order);
    if (branch == model.main_branch) return @floatFromInt(model.config.main_branch_order);
    var digits: u32 = 0;
    var value = branch;
    if (value == 0) return 0;
    while (value > 0) {
        digits += 1;
        value /= 10;
    }
    var scale: f64 = 1;
    var d: u32 = 0;
    while (d < digits) : (d += 1) scale *= 10;
    return @as(f64, @floatFromInt(branch)) / scale;
}

fn laneLess(model: *const Model, a: u32, b: u32) bool {
    const left = laneKey(model, a);
    const right = laneKey(model, b);
    if (left < right) return true;
    if (left > right) return false;
    return a < b;
}

const Bounds = struct {
    min_x: f32 = 0,
    min_y: f32 = 0,
    max_x: f32 = 0,
    max_y: f32 = 0,
    seen: bool = false,

    fn addPoint(self: *Bounds, point: scene.Point) void {
        if (!self.seen) {
            self.min_x = point.x;
            self.max_x = point.x;
            self.min_y = point.y;
            self.max_y = point.y;
            self.seen = true;
            return;
        }
        self.min_x = @min(self.min_x, point.x);
        self.min_y = @min(self.min_y, point.y);
        self.max_x = @max(self.max_x, point.x);
        self.max_y = @max(self.max_y, point.y);
    }

    fn addBox(self: *Bounds, cx: f32, cy: f32, w: f32, h: f32) void {
        self.addPoint(.{ .x = cx - w / 2, .y = cy - h / 2 });
        self.addPoint(.{ .x = cx + w / 2, .y = cy + h / 2 });
    }

    fn addRect(self: *Bounds, x0: f32, y0: f32, x1: f32, y1: f32) void {
        self.addPoint(.{ .x = x0, .y = y0 });
        self.addPoint(.{ .x = x1, .y = y1 });
    }
};

fn mapPoint(direction: Direction, time: f32, cross: f32) scene.Point {
    return switch (direction) {
        .lr => .{ .x = time, .y = cross },
        .tb => .{ .x = cross, .y = time },
        .bt => .{ .x = cross, .y = -time },
    };
}

fn shiftPoint(point: scene.Point, dx: f32, dy: f32) scene.Point {
    return .{ .x = point.x + dx, .y = point.y + dy };
}

fn branchPillCenter(
    direction: Direction,
    cross: f32,
    pill_w: f32,
    graph_top_y: f32,
) scene.Point {
    return switch (direction) {
        .lr => .{ .x = -branch_gap - pill_w / 2, .y = cross },
        .tb, .bt => .{ .x = cross, .y = graph_top_y - branch_gap - branch_pill_height / 2 },
    };
}

const Segment = struct {
    a: scene.Point,
    b: scene.Point,
};

fn laneSegment(
    direction: Direction,
    cross: f32,
    max_time: f32,
    graph_top_y: f32,
    graph_bottom_y: f32,
) Segment {
    return switch (direction) {
        .lr => .{
            .a = .{ .x = -branch_gap, .y = cross },
            .b = .{ .x = max_time, .y = cross },
        },
        .tb, .bt => .{
            .a = .{ .x = cross, .y = graph_top_y - branch_gap },
            .b = .{ .x = cross, .y = graph_bottom_y },
        },
    };
}

fn branchPillWidth(measurer: text_mod.TextMeasurer, name: []const u8, size: f32) f32 {
    return measurer.width(name, size, .{}) + 2 * branch_pad_x;
}

fn commitLabelCenter(point: scene.Point, label_line_h: f32) scene.Point {
    return .{ .x = point.x, .y = point.y - dot_radius - label_gap - label_line_h / 2 };
}

fn tagsTop(point: scene.Point) f32 {
    return point.y + dot_radius + label_gap;
}

fn tagPillWidth(measurer: text_mod.TextMeasurer, tag: []const u8, size: f32) f32 {
    return measurer.width(tag, size, .{}) + 2 * tag_pad_x;
}

fn tagRowWidth(measurer: text_mod.TextMeasurer, tags: []const []const u8, size: f32) f32 {
    if (tags.len == 0) return 0;
    var total: f32 = 0;
    for (tags) |tag| total += tagPillWidth(measurer, tag, size);
    const gaps: f32 = @as(f32, @floatFromInt(tags.len - 1)) * tag_gap;
    return total + gaps;
}

const CommitLayout = struct {
    lane: u32 = 0,
    time: f32 = 0,
    label: ?[]const u8 = null,
    label_w: f32 = 0,
    tag_row_w: f32 = 0,
    half: f32 = 0,
    up: f32 = 0,
    down: f32 = 0,
};

pub fn layout(arena: Allocator, model: Model, opts: Options) Error!scene.Scene {
    if (model.branches.len == 0) return error.InvalidModel;
    if (model.branches.len > math.maxInt(u32)) return error.InvalidModel;
    if (model.commits.len > math.maxInt(u32)) return error.InvalidModel;
    const th = opts.theme;
    const measurer = opts.measurer;
    const branch_count: u32 = @intCast(model.branches.len);
    const commit_count: u32 = @intCast(model.commits.len);

    const label_size: f32 = @round(@max(10, th.font_size * 0.75));
    const branch_size: f32 = @round(@max(11, th.font_size * 0.875));
    const tag_size: f32 = @round(@max(9, th.font_size * 0.7));
    const title_size: f32 = th.font_size + title_size_delta;
    const label_line_h: f32 = label_size * line_height_ratio;

    // Lane order: explicit `order`, then main order, then creation order among
    // unordered branches (Mermaid's `0.<index>` fractional keys).
    const lane_order = try arena.alloc(u32, branch_count);
    for (lane_order, 0..) |*slot, index| slot.* = @intCast(index);
    mem.sort(u32, lane_order, &model, laneLess);
    const branch_lane = try arena.alloc(u32, branch_count);
    for (lane_order, 0..) |branch, lane| branch_lane[branch] = @intCast(lane);

    const layouts = try arena.alloc(CommitLayout, commit_count);
    var tag_total: usize = 0;
    var parent_total: usize = 0;
    for (model.commits, 0..) |commit, index| {
        if (commit.branch >= branch_count) return error.InvalidModel;
        var item: CommitLayout = .{ .lane = branch_lane[commit.branch] };
        if (model.config.show_commit_label and commit.id.len > 0) {
            item.label = commit.id;
            item.label_w = measurer.width(commit.id, label_size, .{});
        }
        item.tag_row_w = tagRowWidth(measurer, commit.tags, tag_size);
        item.half = @max(dot_margin, @max(item.label_w / 2, item.tag_row_w / 2));
        item.up = dot_radius + if (item.label != null) label_gap + label_line_h else 0;
        item.down = dot_radius + if (commit.tags.len > 0) label_gap + tag_height else 0;
        layouts[index] = item;
        tag_total += commit.tags.len;
        parent_total += commit.parent_count;
    }

    const vertical = model.direction != .lr;

    // Cross positions for lanes.
    const cross = try arena.alloc(f32, branch_count);
    if (vertical) {
        const lane_half = try arena.alloc(f32, branch_count);
        @memset(lane_half, 0);
        if (model.config.show_branches) {
            for (lane_order, 0..) |branch, lane| {
                lane_half[lane] = branchPillWidth(
                    measurer,
                    model.branches[branch].name,
                    branch_size,
                ) / 2;
            }
        }
        for (layouts) |item| {
            lane_half[item.lane] = @max(lane_half[item.lane], item.half);
        }
        cross[0] = 0;
        var lane: usize = 1;
        while (lane < branch_count) : (lane += 1) {
            cross[lane] = cross[lane - 1] + @max(
                lane_min,
                lane_half[lane - 1] + lane_half[lane] + label_gap,
            );
        }
    } else {
        const lane_up = try arena.alloc(f32, branch_count);
        const lane_down = try arena.alloc(f32, branch_count);
        @memset(lane_up, dot_margin);
        @memset(lane_down, dot_margin);
        for (layouts) |item| {
            lane_up[item.lane] = @max(lane_up[item.lane], item.up);
            lane_down[item.lane] = @max(lane_down[item.lane], item.down);
        }
        cross[0] = 0;
        var lane: usize = 1;
        while (lane < branch_count) : (lane += 1) {
            cross[lane] = cross[lane - 1] + @max(
                lane_min,
                lane_down[lane - 1] + lane_up[lane] + label_gap,
            );
        }
    }

    // Time positions.
    const time_pos = try arena.alloc(f32, commit_count);
    if (model.config.parallel_commits) {
        for (model.commits, 0..) |commit, index| {
            var best: f32 = 0;
            var has = false;
            for (commit.parents[0..commit.parent_count]) |parent| {
                if (parent == no_parent or parent >= index) continue;
                const gap = if (vertical)
                    @max(step_min, layouts[parent].down + layouts[index].up + label_gap)
                else
                    @max(step_min, layouts[parent].half + layouts[index].half + label_gap);
                const candidate = time_pos[parent] + gap;
                if (!has or candidate > best) {
                    best = candidate;
                    has = true;
                }
            }
            time_pos[index] = if (has) best else 0;
        }
    } else {
        var index: usize = 0;
        while (index < commit_count) : (index += 1) {
            if (index == 0) {
                time_pos[0] = 0;
                continue;
            }
            const gap = if (vertical)
                @max(step_min, layouts[index - 1].down + layouts[index].up + label_gap)
            else
                @max(step_min, layouts[index - 1].half + layouts[index].half + label_gap);
            time_pos[index] = time_pos[index - 1] + gap;
        }
    }
    var max_time: f32 = 0;
    for (time_pos) |value| max_time = @max(max_time, value);

    const graph_top_y: f32 = if (model.direction == .bt) -max_time else 0;
    const graph_bottom_y: f32 = if (model.direction == .bt) 0 else max_time;
    const show_branches = model.config.show_branches;
    const show_labels = model.config.show_commit_label;

    // Raw bounds over every element, before translation.
    var bounds: Bounds = .{};
    if (show_branches) {
        for (lane_order, 0..) |branch, lane| {
            const pill_w = branchPillWidth(measurer, model.branches[branch].name, branch_size);
            const center = branchPillCenter(
                model.direction,
                cross[lane],
                pill_w,
                graph_top_y,
            );
            bounds.addBox(center.x, center.y, pill_w, branch_pill_height);
            const segment = laneSegment(
                model.direction,
                cross[lane],
                max_time,
                graph_top_y,
                graph_bottom_y,
            );
            bounds.addPoint(segment.a);
            bounds.addPoint(segment.b);
        }
    }
    for (model.commits, 0..) |commit, index| {
        const item = layouts[index];
        const point = mapPoint(model.direction, time_pos[index], cross[item.lane]);
        bounds.addBox(point.x, point.y, dot_margin * 2, dot_margin * 2);
        if (show_labels and item.label != null) {
            const center = commitLabelCenter(point, label_line_h);
            bounds.addBox(center.x, center.y, item.label_w, label_line_h);
        }
        if (commit.tags.len > 0) {
            const top = tagsTop(point);
            bounds.addRect(
                point.x - item.tag_row_w / 2,
                top,
                point.x + item.tag_row_w / 2,
                top + tag_height,
            );
        }
        for (commit.parents[0..commit.parent_count]) |parent| {
            if (parent == no_parent) continue;
            if (parent >= commit_count) return error.InvalidModel;
            const parent_item = layouts[parent];
            const parent_point = mapPoint(
                model.direction,
                time_pos[parent],
                cross[parent_item.lane],
            );
            bounds.addPoint(parent_point);
            bounds.addPoint(point);
            if (parent_item.lane != item.lane) {
                const mid_time = (time_pos[parent] + time_pos[index]) / 2;
                const c1 = mapPoint(model.direction, mid_time, cross[parent_item.lane]);
                const c2 = mapPoint(model.direction, mid_time, cross[item.lane]);
                bounds.addPoint(c1);
                bounds.addPoint(c2);
            }
        }
    }

    const title_text: ?[]const u8 = if (model.title) |title|
        (if (title.len > 0) title else null)
    else
        null;
    const title_w: f32 = if (title_text) |title|
        measurer.width(title, title_size, .{ .bold = true })
    else
        0;
    const title_h: f32 = if (title_text != null) title_size * th.label_line_height else 0;

    var content_w: f32 = 0;
    var content_h: f32 = 0;
    var raw_min_x: f32 = 0;
    var raw_min_y: f32 = 0;
    if (bounds.seen) {
        content_w = bounds.max_x - bounds.min_x;
        content_h = bounds.max_y - bounds.min_y;
        raw_min_x = bounds.min_x;
        raw_min_y = bounds.min_y;
    }
    const pad = th.diagram_padding;
    const inner_w = @max(content_w, title_w);
    const width = inner_w + 2 * pad;
    const height = title_h + content_h + 2 * pad;
    if (!math.isFinite(width) or !math.isFinite(height)) return error.InvalidModel;
    const shift_x = pad + (inner_w - content_w) / 2 - raw_min_x;
    const shift_y = pad + title_h - raw_min_y;

    var items: ArrayList(scene.Item) = .empty;
    const estimate = 1 + branch_count * 3 + commit_count * 4 + parent_total + tag_total * 2;
    try items.ensureTotalCapacity(arena, estimate);

    if (title_text) |title| {
        try items.append(arena, .{ .text = .{
            .pos = .{ .x = width / 2, .y = pad + title_h / 2 },
            .text = title,
            .size = title_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } });
    }

    if (show_branches) {
        for (lane_order, 0..) |branch, lane| {
            const name = model.branches[branch].name;
            const pill_w = branchPillWidth(measurer, name, branch_size);
            const center = branchPillCenter(model.direction, cross[lane], pill_w, graph_top_y);
            const shifted_center = shiftPoint(center, shift_x, shift_y);
            const segment = laneSegment(
                model.direction,
                cross[lane],
                max_time,
                graph_top_y,
                graph_bottom_y,
            );
            const ops = try arena.alloc(scene.PathOp, 2);
            ops[0] = .{ .move_to = shiftPoint(segment.a, shift_x, shift_y) };
            ops[1] = .{ .line_to = shiftPoint(segment.b, shift_x, shift_y) };
            try items.append(arena, .{ .path = .{
                .ops = ops,
                .paint = .{
                    .stroke = branchColor(@intCast(lane)),
                    .stroke_width = 2,
                    .line_cap = .round,
                },
            } });
            try items.append(arena, .{ .rect = .{
                .rect = .{
                    .x = shifted_center.x - pill_w / 2,
                    .y = shifted_center.y - branch_pill_height / 2,
                    .w = pill_w,
                    .h = branch_pill_height,
                },
                .radius = 4,
                .paint = .{ .fill = branchColor(@intCast(lane)) },
            } });
            try items.append(arena, .{ .text = .{
                .pos = shifted_center,
                .text = name,
                .size = branch_size,
                .anchor = .middle,
                .baseline = .middle,
                .color = branchInk(@intCast(lane)),
            } });
        }
    }

    // Edges, parent first. Straight along a lane, cubic between lanes.
    for (model.commits, 0..) |commit, index| {
        const item = layouts[index];
        const point = shiftPoint(
            mapPoint(model.direction, time_pos[index], cross[item.lane]),
            shift_x,
            shift_y,
        );
        for (commit.parents[0..commit.parent_count], 0..) |parent, slot| {
            if (parent == no_parent) continue;
            const parent_item = layouts[parent];
            const parent_point = shiftPoint(
                mapPoint(model.direction, time_pos[parent], cross[parent_item.lane]),
                shift_x,
                shift_y,
            );
            const merged_second = slot == 1 and
                (commit.kind == .merge or commit.kind == .cherry_pick);
            const edge_lane: u32 = if (merged_second) parent_item.lane else item.lane;
            var paint: scene.Paint = .{
                .stroke = branchColor(edge_lane),
                .stroke_width = 2,
                .line_cap = .round,
            };
            if (slot == 1 and commit.kind == .cherry_pick) {
                paint.dash = &.{ 4, 3 };
            }
            if (parent_item.lane == item.lane) {
                const ops = try arena.alloc(scene.PathOp, 2);
                ops[0] = .{ .move_to = parent_point };
                ops[1] = .{ .line_to = point };
                try items.append(arena, .{ .path = .{ .ops = ops, .paint = paint } });
            } else {
                const mid_time = (time_pos[parent] + time_pos[index]) / 2;
                const c1 = shiftPoint(
                    mapPoint(model.direction, mid_time, cross[parent_item.lane]),
                    shift_x,
                    shift_y,
                );
                const c2 = shiftPoint(
                    mapPoint(model.direction, mid_time, cross[item.lane]),
                    shift_x,
                    shift_y,
                );
                const ops = try arena.alloc(scene.PathOp, 2);
                ops[0] = .{ .move_to = parent_point };
                ops[1] = .{ .cubic_to = .{ .c1 = c1, .c2 = c2, .to = point } };
                try items.append(arena, .{ .path = .{ .ops = ops, .paint = paint } });
            }
        }
    }

    // Commit symbols, labels, and tags.
    const background = th.background;
    for (model.commits, 0..) |commit, index| {
        const item = layouts[index];
        const point = shiftPoint(
            mapPoint(model.direction, time_pos[index], cross[item.lane]),
            shift_x,
            shift_y,
        );
        const color = branchColor(item.lane);
        const display = commit.custom_type orelse commit.kind;
        const dot_rect: scene.Rect = .{
            .x = point.x - dot_radius,
            .y = point.y - dot_radius,
            .w = dot_radius * 2,
            .h = dot_radius * 2,
        };
        switch (display) {
            .highlight => {
                try items.append(arena, .{ .rect = .{
                    .rect = .{
                        .x = point.x - dot_radius - 1,
                        .y = point.y - dot_radius - 1,
                        .w = dot_radius * 2 + 2,
                        .h = dot_radius * 2 + 2,
                    },
                    .radius = 2,
                    .paint = .{
                        .fill = color,
                        .stroke = background,
                        .stroke_width = 1,
                    },
                } });
            },
            .merge => {
                try items.append(arena, .{ .ellipse = .{
                    .rect = dot_rect,
                    .paint = .{
                        .fill = background,
                        .stroke = color,
                        .stroke_width = 2,
                    },
                } });
                try items.append(arena, .{ .ellipse = .{
                    .rect = .{
                        .x = point.x - 2.5,
                        .y = point.y - 2.5,
                        .w = 5,
                        .h = 5,
                    },
                    .paint = .{ .fill = color },
                } });
            },
            .reverse => {
                try items.append(arena, .{ .ellipse = .{
                    .rect = dot_rect,
                    .paint = .{ .fill = color },
                } });
                const ops = try arena.alloc(scene.PathOp, 4);
                ops[0] = .{ .move_to = .{ .x = point.x - 3, .y = point.y - 3 } };
                ops[1] = .{ .line_to = .{ .x = point.x + 3, .y = point.y + 3 } };
                ops[2] = .{ .move_to = .{ .x = point.x - 3, .y = point.y + 3 } };
                ops[3] = .{ .line_to = .{ .x = point.x + 3, .y = point.y - 3 } };
                try items.append(arena, .{ .path = .{
                    .ops = ops,
                    .paint = .{
                        .stroke = background,
                        .stroke_width = 1.5,
                        .line_cap = .round,
                    },
                } });
            },
            .cherry_pick => {
                try items.append(arena, .{ .ellipse = .{
                    .rect = dot_rect,
                    .paint = .{ .fill = color },
                } });
                const ops = try arena.alloc(scene.PathOp, 5);
                ops[0] = .{ .move_to = .{ .x = point.x, .y = point.y - 3 } };
                ops[1] = .{ .line_to = .{ .x = point.x + 3, .y = point.y } };
                ops[2] = .{ .line_to = .{ .x = point.x, .y = point.y + 3 } };
                ops[3] = .{ .line_to = .{ .x = point.x - 3, .y = point.y } };
                ops[4] = .close;
                try items.append(arena, .{ .path = .{
                    .ops = ops,
                    .paint = .{
                        .stroke = background,
                        .stroke_width = 1.2,
                        .line_join = .round,
                    },
                } });
            },
            .normal => {
                try items.append(arena, .{ .ellipse = .{
                    .rect = dot_rect,
                    .paint = .{ .fill = color },
                } });
            },
        }

        if (show_labels) {
            if (item.label) |label| {
                const center = commitLabelCenter(point, label_line_h);
                try items.append(arena, .{ .text = .{
                    .pos = center,
                    .text = label,
                    .size = label_size,
                    .anchor = .middle,
                    .baseline = .middle,
                    .color = th.text_color,
                } });
            }
        }
        if (commit.tags.len > 0) {
            const top = tagsTop(point);
            var cursor = point.x - item.tag_row_w / 2;
            for (commit.tags) |tag| {
                const pill_w = tagPillWidth(measurer, tag, tag_size);
                try items.append(arena, .{ .rect = .{
                    .rect = .{ .x = cursor, .y = top, .w = pill_w, .h = tag_height },
                    .radius = 3,
                    .paint = .{
                        .fill = th.primary_color,
                        .stroke = th.primary_border,
                        .stroke_width = 1,
                    },
                } });
                try items.append(arena, .{ .text = .{
                    .pos = .{ .x = cursor + pill_w / 2, .y = top + tag_height / 2 },
                    .text = tag,
                    .size = tag_size,
                    .anchor = .middle,
                    .baseline = .middle,
                    .color = th.primary_text,
                } });
                cursor += pill_w + tag_gap;
            }
        }
    }

    const final_title = model.acc_title orelse model.title;
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = width, .h = height },
        .items = try items.toOwnedSlice(arena),
        .background = th.sceneBackground(),
        .font_family = th.font_family,
        .title = final_title,
        .desc = model.acc_descr,
    };
}

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) Error!scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

fn loadDocs(arena: Allocator) ![]const []const u8 {
    const data = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/git-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{});
    const items = parsed.array.items;
    const docs = try arena.alloc([]const u8, items.len);
    for (items, 0..) |item, index| docs[index] = item.string;
    return docs;
}

fn stripDoc(arena: Allocator, input: []const u8) Error![]const u8 {
    var pos: usize = 0;
    if (mem.startsWith(u8, input, "---")) {
        const first_end = mem.findScalar(u8, input, '\n') orelse input.len;
        if (mem.eql(u8, trimLine(input[0..first_end]), "---")) {
            var scan = if (first_end < input.len) first_end + 1 else input.len;
            while (scan < input.len) {
                const end = mem.findScalarPos(u8, input, scan, '\n') orelse input.len;
                if (mem.eql(u8, trimLine(input[scan..end]), "---")) {
                    pos = if (end < input.len) end + 1 else input.len;
                    break;
                }
                scan = if (end < input.len) end + 1 else input.len;
            }
        }
    }
    var out: ArrayList(u8) = .empty;
    var at = pos;
    while (at < input.len) {
        const end = mem.findScalarPos(u8, input, at, '\n') orelse input.len;
        const raw_line = input[at..end];
        const trimmed = trimLine(raw_line);
        const is_comment = mem.startsWith(u8, trimmed, "%%") and
            !mem.startsWith(u8, trimmed, "%%{");
        if (!is_comment) {
            try out.appendSlice(arena, raw_line);
            if (end < input.len) try out.append(arena, '\n');
        }
        at = if (end < input.len) end + 1 else input.len;
    }
    return out.toOwnedSlice(arena);
}

fn renderSvg(arena: Allocator, source: []const u8, opts: Options) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var out: Io.Writer.Allocating = .init(arena);
    try svg_mod.write(&sc, &out.writer);
    return out.written();
}

fn checkInside(point: scene.Point, box: scene.Rect) !void {
    const tolerance: f32 = 0.01;
    try testing.expect(point.isFinite());
    try testing.expect(point.x >= box.x - tolerance);
    try testing.expect(point.x <= box.x + box.w + tolerance);
    try testing.expect(point.y >= box.y - tolerance);
    try testing.expect(point.y <= box.y + box.h + tolerance);
}

fn checkRectInside(rect: scene.Rect, box: scene.Rect) !void {
    try testing.expect(rect.isFinite());
    try checkInside(.{ .x = rect.x, .y = rect.y }, box);
    try checkInside(.{ .x = rect.x + rect.w, .y = rect.y + rect.h }, box);
}

fn checkScene(sc: scene.Scene) !void {
    const box = sc.view_box;
    try testing.expect(box.isFinite());
    try testing.expect(box.w > 0);
    try testing.expect(box.h > 0);
    for (sc.items) |item| switch (item) {
        .rect => |rect| try checkRectInside(rect.rect, box),
        .ellipse => |ellipse| try checkRectInside(ellipse.rect, box),
        .path => |path| {
            for (path.ops) |op| switch (op) {
                .move_to => |point| try checkInside(point, box),
                .line_to => |point| try checkInside(point, box),
                .quad_to => |quad| {
                    try checkInside(quad.ctrl, box);
                    try checkInside(quad.to, box);
                },
                .cubic_to => |cubic| {
                    try checkInside(cubic.c1, box);
                    try checkInside(cubic.c2, box);
                    try checkInside(cubic.to, box);
                },
                .arc_to => |arc| {
                    try testing.expect(math.isFinite(arc.rx));
                    try testing.expect(math.isFinite(arc.ry));
                    try checkInside(arc.to, box);
                },
                .close => {},
            };
        },
        .text => |text| try checkInside(text.pos, box),
    };
}

fn hasText(sc: scene.Scene, needle: []const u8) bool {
    for (sc.items) |item| switch (item) {
        .text => |text| if (mem.eql(u8, text.text, needle)) return true,
        else => {},
    };
    return false;
}

fn findTextPos(sc: scene.Scene, needle: []const u8) ?scene.Point {
    for (sc.items) |item| switch (item) {
        .text => |text| if (mem.eql(u8, text.text, needle)) return text.pos,
        else => {},
    };
    return null;
}

fn hasKind(model: Model, kind: CommitType, id: []const u8) bool {
    for (model.commits) |commit| {
        if (commit.kind == kind and mem.eql(u8, commit.id, id)) return true;
    }
    return false;
}

test "render smoke" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const sc = try renderScene(arena, "gitGraph\n commit\n", .{});
    try checkScene(sc);
    const svg = try renderSvg(arena, "gitGraph\n commit\n", .{});
    try testing.expectStringStartsWith(svg, "<svg ");
    try testing.expectStringEndsWith(svg, "</g></svg>");
}

test "parses all 35 docs examples raw and stripped" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    try testing.expectEqual(@as(usize, 35), docs.len);
    for (docs, 0..) |raw, index| {
        const raw_model = parse(arena, raw) catch |err| {
            print("raw docs[{d}] failed: {s}\n", .{ index, @errorName(err) });
            return err;
        };
        const stripped = try stripDoc(arena, raw);
        const stripped_model = parse(arena, stripped) catch |err| {
            print("stripped docs[{d}] failed: {s}\n", .{ index, @errorName(err) });
            return err;
        };
        for ([_]Model{ raw_model, stripped_model }) |model| {
            try testing.expect(model.branches.len >= 1);
            try testing.expect(model.commits.len >= 1);
            for (model.commits, 0..) |commit, commit_index| {
                try testing.expectEqual(@as(u32, @intCast(commit_index)), commit.seq);
                try testing.expect(commit.branch < model.branches.len);
                for (commit.parents[0..commit.parent_count]) |parent| {
                    try testing.expect(parent < commit_index);
                }
            }
        }
    }
}

test "renders all 35 docs examples raw and stripped deterministically" {
    const gpa = testing.allocator;
    var doc_arena: std.heap.ArenaAllocator = .init(gpa);
    defer doc_arena.deinit();
    const docs = try loadDocs(doc_arena.allocator());
    try testing.expectEqual(@as(usize, 35), docs.len);
    for (docs, 0..) |raw, index| {
        var first_arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer first_arena_state.deinit();
        const first_arena = first_arena_state.allocator();
        const stripped = try stripDoc(first_arena, raw);

        const variants: [2][]const u8 = .{ raw, stripped };
        for (variants, 0..) |source, variant| {
            var second_arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer second_arena_state.deinit();
            const second_arena = second_arena_state.allocator();
            const scene_one = renderScene(first_arena, source, .{}) catch |err| {
                print("render docs[{d}] variant {d}: {s}\n", .{
                    index, variant, @errorName(err),
                });
                return err;
            };
            try checkScene(scene_one);
            const scene_two = try renderScene(second_arena, source, .{});
            try checkScene(scene_two);
            var out_one: Io.Writer.Allocating = .init(first_arena);
            try svg_mod.write(&scene_one, &out_one.writer);
            var out_two: Io.Writer.Allocating = .init(second_arena);
            try svg_mod.write(&scene_two, &out_two.writer);
            const svg_one = out_one.written();
            const svg_two = out_two.written();
            try testing.expectEqualStrings(svg_one, svg_two);
            try testing.expectStringStartsWith(svg_one, "<svg ");
            try testing.expectStringEndsWith(svg_one, "</g></svg>");
            try testing.expect(mem.find(u8, svg_one, "NaN") == null);
            try testing.expect(mem.find(u8, svg_one, "inf") == null);
            try testing.expect(mem.find(u8, svg_one, "-0\"") == null);
        }
    }
}

test "docs spot checks: ids, types, tags, merge, cherry-pick" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);

    {
        const source = try stripDoc(arena, docs[2]);
        const model = try parse(arena, source);
        try testing.expectEqual(@as(usize, 3), model.commits.len);
        try testing.expectEqualStrings("Alpha", model.commits[0].id);
        try testing.expectEqualStrings("Beta", model.commits[1].id);
        try testing.expectEqualStrings("Gamma", model.commits[2].id);
        const sc = try renderScene(arena, source, .{});
        try testing.expect(hasText(sc, "Alpha"));
        try testing.expect(hasText(sc, "Beta"));
        try testing.expect(hasText(sc, "Gamma"));
        try testing.expect(hasText(sc, "main"));
    }
    {
        const source = try stripDoc(arena, docs[3]);
        const model = try parse(arena, source);
        try testing.expectEqual(@as(usize, 6), model.commits.len);
        try testing.expectEqual(CommitType.normal, model.commits[0].kind);
        try testing.expectEqual(CommitType.normal, model.commits[1].kind);
        try testing.expectEqual(CommitType.reverse, model.commits[2].kind);
        try testing.expectEqual(CommitType.normal, model.commits[3].kind);
        try testing.expectEqual(CommitType.highlight, model.commits[4].kind);
        try testing.expectEqual(CommitType.normal, model.commits[5].kind);
        try testing.expectEqualStrings("Reverse", model.commits[2].id);
        try testing.expectEqualStrings("Highlight", model.commits[4].id);
    }
    {
        const source = try stripDoc(arena, docs[4]);
        const model = try parse(arena, source);
        try testing.expectEqual(@as(usize, 7), model.commits.len);
        try testing.expectEqualStrings("v1.0.0", model.commits[1].tags[0]);
        try testing.expectEqual(CommitType.reverse, model.commits[3].kind);
        try testing.expectEqualStrings("RC_1", model.commits[3].tags[0]);
        try testing.expectEqual(CommitType.highlight, model.commits[5].kind);
        try testing.expectEqualStrings("8.8.4", model.commits[5].tags[0]);
        const sc = try renderScene(arena, source, .{});
        try testing.expect(hasText(sc, "v1.0.0"));
        try testing.expect(hasText(sc, "RC_1"));
        try testing.expect(hasText(sc, "8.8.4"));
        try testing.expect(hasText(sc, "Normal"));
        try testing.expect(hasText(sc, "Reverse"));
        try testing.expect(hasText(sc, "Highlight"));
    }
    {
        const source = try stripDoc(arena, docs[7]);
        const model = try parse(arena, source);
        try testing.expectEqual(@as(usize, 2), model.branches.len);
        try testing.expectEqualStrings("develop", model.branches[1].name);
        try testing.expectEqual(@as(usize, 10), model.commits.len);
        const merge_commit = model.commits[7];
        try testing.expectEqual(CommitType.merge, merge_commit.kind);
        try testing.expectEqual(@as(u2, 2), merge_commit.parent_count);
        try testing.expectEqual(@as(u32, 6), merge_commit.parents[0]);
        try testing.expectEqual(@as(u32, 4), merge_commit.parents[1]);
        const sc = try renderScene(arena, source, .{});
        try testing.expect(hasText(sc, "main"));
        try testing.expect(hasText(sc, "develop"));
        try testing.expect(hasText(sc, "7"));
    }
    {
        const source = try stripDoc(arena, docs[9]);
        const model = try parse(arena, source);
        try testing.expectEqual(@as(usize, 9), model.commits.len);
        try testing.expect(hasKind(model, .merge, "MERGE"));
        var picked: ?Commit = null;
        for (model.commits) |commit| {
            if (commit.kind == .cherry_pick) picked = commit;
        }
        try testing.expect(picked != null);
        const cherry = picked.?;
        try testing.expectEqualStrings("cherry-pick:MERGE|parent:B", cherry.tags[0]);
        try testing.expectEqualStrings("release", model.branches[cherry.branch].name);
        const sc = try renderScene(arena, source, .{});
        try testing.expect(hasText(sc, "cherry-pick:MERGE|parent:B"));
        try testing.expect(hasText(sc, "MERGE"));
        try testing.expect(hasText(sc, "release"));
    }
    {
        const source = try stripDoc(arena, docs[8]);
        const model = try parse(arena, source);
        try testing.expectEqual(@as(usize, 10), model.commits.len);
        var merge_commit: ?Commit = null;
        for (model.commits) |commit| {
            if (mem.eql(u8, commit.id, "customID")) merge_commit = commit;
        }
        try testing.expect(merge_commit != null);
        const custom = merge_commit.?;
        try testing.expectEqual(CommitType.merge, custom.kind);
        try testing.expectEqual(CommitType.reverse, custom.custom_type.?);
        try testing.expectEqualStrings("customTag", custom.tags[0]);
        const sc = try renderScene(arena, source, .{});
        try testing.expect(hasText(sc, "customID"));
        try testing.expect(hasText(sc, "customTag"));
    }
}

test "docs config variants: frontmatter main branch, order, parallel" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);

    {
        const model = try parse(arena, docs[0]);
        try testing.expectEqualStrings("Example Git diagram", model.title.?);
        const stripped = try stripDoc(arena, docs[0]);
        const stripped_model = try parse(arena, stripped);
        try testing.expect(stripped_model.title == null);
        const sc = try renderScene(arena, docs[0], .{});
        try testing.expect(hasText(sc, "Example Git diagram"));
    }
    {
        const raw_model = try parse(arena, docs[14]);
        try testing.expectEqualStrings("MetroLine1", raw_model.config.main_branch_name);
        try testing.expectEqual(@as(usize, 3), raw_model.branches.len);
        try testing.expectEqualStrings("MetroLine1", raw_model.branches[0].name);
        try testing.expectEqualStrings("MetroLine2", raw_model.branches[1].name);
        try testing.expectEqualStrings("MetroLine3", raw_model.branches[2].name);
        try testing.expectEqual(@as(usize, 16), raw_model.commits.len);
        const stripped = try stripDoc(arena, docs[14]);
        const stripped_model = try parse(arena, stripped);
        try testing.expectEqual(@as(usize, 16), stripped_model.commits.len);
        const sc = try renderScene(arena, stripped, .{});
        try checkScene(sc);
        try testing.expect(hasText(sc, "MetroLine1"));
        try testing.expect(hasText(sc, "MetroLine2"));
        try testing.expect(hasText(sc, "MetroLine3"));
    }
    {
        const raw_model = try parse(arena, docs[15]);
        const raw_sc = try layout(arena, raw_model, .{});
        const main_pos = findTextPos(raw_sc, "main").?;
        const test3_pos = findTextPos(raw_sc, "test3").?;
        const test2_pos = findTextPos(raw_sc, "test2").?;
        const test1_pos = findTextPos(raw_sc, "test1").?;
        try testing.expect(main_pos.y < test3_pos.y);
        try testing.expect(test3_pos.y < test2_pos.y);
        try testing.expect(test2_pos.y < test1_pos.y);
    }
    {
        const raw_model = try parse(arena, docs[16]);
        try testing.expectEqual(@as(i32, 2), raw_model.config.main_branch_order);
        const raw_sc = try layout(arena, raw_model, .{});
        const test2_pos = findTextPos(raw_sc, "test2").?;
        const test3_pos = findTextPos(raw_sc, "test3").?;
        const test4_pos = findTextPos(raw_sc, "test4").?;
        const main_pos = findTextPos(raw_sc, "main").?;
        const test1_pos = findTextPos(raw_sc, "test1").?;
        try testing.expect(test2_pos.y < test3_pos.y);
        try testing.expect(test3_pos.y < test4_pos.y);
        try testing.expect(test4_pos.y < main_pos.y);
        try testing.expect(main_pos.y < test1_pos.y);
    }
    {
        const serial_model = try parse(arena, docs[20]);
        const parallel_model = try parse(arena, docs[21]);
        try testing.expect(!serial_model.config.parallel_commits);
        try testing.expect(parallel_model.config.parallel_commits);
        const serial_sc = try layout(arena, serial_model, .{});
        const parallel_sc = try layout(arena, parallel_model, .{});
        try testing.expect(parallel_sc.view_box.w < serial_sc.view_box.w);
        try checkScene(parallel_sc);
    }
}

test "docs directions LR, TB, BT" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try loadDocs(arena);
    const lr_model = try parse(arena, docs[17]);
    try testing.expectEqual(Direction.lr, lr_model.direction);
    const tb_model = try parse(arena, docs[18]);
    try testing.expectEqual(Direction.tb, tb_model.direction);
    const bt_model = try parse(arena, docs[19]);
    try testing.expectEqual(Direction.bt, bt_model.direction);
    const lr_sc = try layout(arena, lr_model, .{});
    const tb_sc = try layout(arena, tb_model, .{});
    const bt_sc = try layout(arena, bt_model, .{});
    try checkScene(lr_sc);
    try checkScene(tb_sc);
    try checkScene(bt_sc);
    const lr0 = findTextPos(lr_sc, "0").?;
    const lr1 = findTextPos(lr_sc, "1").?;
    try testing.expect(lr1.x > lr0.x);
    try testing.expectEqual(lr0.y, lr1.y);
    const tb0 = findTextPos(tb_sc, "0").?;
    const tb1 = findTextPos(tb_sc, "1").?;
    try testing.expect(tb1.y > tb0.y);
    try testing.expectEqual(tb0.x, tb1.x);
    const bt0 = findTextPos(bt_sc, "0").?;
    const bt1 = findTextPos(bt_sc, "1").?;
    try testing.expect(bt1.y < bt0.y);
    try testing.expectEqual(bt0.x, bt1.x);
    try testing.expect(tb_sc.view_box.h > tb_sc.view_box.w);
    try testing.expectEqual(tb_sc.view_box.h, bt_sc.view_box.h);
}

test "cherry-pick custom tags, parents, and errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = "gitGraph\n" ++
        "  commit id: \"ZERO\"\n" ++
        "  branch feature\n" ++
        "  branch release\n" ++
        "  checkout feature\n" ++
        "  commit id: \"A\"\n" ++
        "  commit id: \"B\"\n" ++
        "  checkout main\n" ++
        "  merge feature id: \"M\"\n" ++
        "  checkout release\n";
    {
        const source = base ++ "  cherry-pick id: \"M\" parent: \"B\" tag: \"MyTag\"\n";
        const model = try parse(arena, source);
        var found = false;
        for (model.commits) |commit| {
            if (commit.kind == .cherry_pick) {
                found = true;
                try testing.expectEqualStrings("MyTag", commit.tags[0]);
                try testing.expectEqual(@as(u2, 2), commit.parent_count);
            }
        }
        try testing.expect(found);
    }
    {
        const source = base ++ "  cherry-pick id: \"M\" parent: \"B\" tag: \"\"\n";
        const model = try parse(arena, source);
        var found = false;
        for (model.commits) |commit| {
            if (commit.kind == .cherry_pick) {
                found = true;
                try testing.expectEqual(@as(usize, 0), commit.tags.len);
            }
        }
        try testing.expect(found);
    }
    try testing.expectError(
        error.CherryPickMergeNeedsParent,
        parse(arena, base ++ "  cherry-pick id: \"M\"\n"),
    );
    try testing.expectError(
        error.CherryPickInvalidParent,
        parse(arena, base ++ "  cherry-pick id: \"M\" parent: \"A\"\n"),
    );
    try testing.expectError(
        error.CherryPickSourceMissing,
        parse(arena, "gitGraph\n commit id: \"A\"\n cherry-pick id: \"nope\"\n"),
    );
    try testing.expectError(
        error.CherryPickSourceMissing,
        parse(arena, "gitGraph\n commit\n cherry-pick\n"),
    );
    try testing.expectError(
        error.CherryPickAlreadyOnBranch,
        parse(arena, "gitGraph\n commit id: \"a\"\n cherry-pick id: \"a\"\n"),
    );
    const no_commit_source = "gitGraph\n branch b\n commit id: \"a\"\n" ++
        " checkout main\n cherry-pick id: \"a\"\n";
    try testing.expectError(
        error.CherryPickCurrentNoCommits,
        parse(arena, no_commit_source),
    );
}

test "parser errors and unknown checkout divergence" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.SyntaxError, parse(arena, ""));
    try testing.expectError(error.SyntaxError, parse(arena, "commit\n"));
    try testing.expectError(error.SyntaxError, parse(arena, "gitGraph bogus\n"));
    try testing.expectError(error.SyntaxError, parse(arena, "gitGraph\n commit bogus\n"));
    try testing.expectError(error.SyntaxError, parse(arena, "gitGraph\n commit id:\"open\n"));
    try testing.expectError(error.SyntaxError, parse(arena, "gitGraph\n commit type:BOGUS\n"));
    try testing.expectError(error.SyntaxError, parse(arena, "gitGraph\n branch title.\n"));
    const bad_frontmatter = "---\ntitle: x\ngitGraph\n commit\n";
    try testing.expectError(error.InvalidFrontMatter, parse(arena, bad_frontmatter));
    try testing.expectError(error.SyntaxError, parse(arena, "gitGraph\n accDescr {\n  open\n"));
    try testing.expectError(
        error.BranchExists,
        parse(arena, "gitGraph\n commit\n branch testBranch\n branch testBranch\n"),
    );
    try testing.expectError(
        error.BranchExists,
        parse(arena, "gitGraph\n commit\n branch b\n commit\n branch main\n"),
    );
    try testing.expectError(
        error.MergeSelf,
        parse(arena, "gitGraph\n commit\n branch b\n merge b\n"),
    );
    try testing.expectError(
        error.MergeUnknownBranch,
        parse(arena, "gitGraph\n commit\n merge nope\n"),
    );
    try testing.expectError(
        error.MergeCurrentNoCommits,
        parse(arena, "gitGraph\n merge testBranch\n commit\n"),
    );
    try testing.expectError(
        error.MergeOtherNoCommits,
        parse(arena, "gitGraph\n branch test1\n checkout main\n commit\n merge test1\n"),
    );
    try testing.expectError(
        error.MergeSameHead,
        parse(arena, "gitGraph\n commit\n branch testBranch\n checkout main\n merge testBranch\n"),
    );
    const duplicate_merge_id = "gitGraph\n commit id:\"1-111\"\n branch b\n" ++
        " commit\n checkout main\n merge b id:\"1-111\"\n";
    try testing.expectError(
        error.MergeIdExists,
        parse(arena, duplicate_merge_id),
    );

    // Divergence: checkout/switch of a missing branch creates it.
    const model = try parse(arena, "gitGraph\n commit\n checkout ghost\n commit\n");
    try testing.expectEqual(@as(usize, 2), model.branches.len);
    try testing.expectEqualStrings("ghost", model.branches[1].name);
    try testing.expectEqual(@as(usize, 2), model.commits.len);
    try testing.expectEqual(@as(u32, 1), model.commits[1].branch);
    const switch_model = try parse(arena, "gitGraph\n commit\n switch ghost\n");
    try testing.expectEqual(@as(usize, 2), switch_model.branches.len);
}

test "edge cases, escaping, accessibility, and comments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const empty_sources = [_][]const u8{
        "gitGraph",
        "gitGraph:",
        "gitGraph\n",
        "gitGraph LR:\n",
        "gitGraph TB:\n",
        "gitGraph BT :\n",
        "gitGraph\n branch a\n branch \"b c\"\n",
        "gitGraph\n branch b order: 3\n",
        "gitGraph\n %% comment\n commit %% trailing\n",
    };
    for (empty_sources) |source| {
        const sc = try renderScene(arena, source, .{});
        try checkScene(sc);
        const svg = try renderSvg(arena, source, .{});
        try testing.expectStringStartsWith(svg, "<svg ");
        try testing.expect(mem.find(u8, svg, "NaN") == null);
    }
    {
        const sc = try renderScene(arena, "gitGraph\n branch a\n branch \"b c\"\n", .{});
        try testing.expect(hasText(sc, "main"));
        try testing.expect(hasText(sc, "a"));
        try testing.expect(hasText(sc, "b c"));
    }
    {
        const source = "gitGraph\n" ++
            "  accTitle: History\n" ++
            "  accDescr: Two branches\n" ++
            "  title History title\n" ++
            "  commit id:\"<script>alert(1)</script>\" tag:\"\\\"><img src=x>\"\n" ++
            "  branch \"</text><script>\"\n" ++
            "  commit\n";
        const model = try parse(arena, source);
        try testing.expectEqualStrings("History", model.acc_title.?);
        try testing.expectEqualStrings("Two branches", model.acc_descr.?);
        try testing.expectEqualStrings("History title", model.title.?);
        const sc = try renderScene(arena, source, .{});
        try testing.expectEqualStrings("History", sc.title.?);
        try testing.expectEqualStrings("Two branches", sc.desc.?);
        try testing.expect(hasText(sc, "History title"));
        const svg = try renderSvg(arena, source, .{});
        try testing.expect(mem.find(u8, svg, "<script") == null);
        try testing.expect(mem.find(u8, svg, "<img") == null);
        try testing.expect(mem.find(u8, svg, "&lt;script&gt;") != null);
        try testing.expect(mem.find(u8, svg, "&lt;img src=x&gt;") != null);
    }
    {
        const source = "gitGraph:\n" ++
            "  accTitle: This is a title\n" ++
            "  accDescr {\n" ++
            "    This is a description\n" ++
            "    using multiple lines\n" ++
            "  }\n" ++
            "  commit\n";
        const model = try parse(arena, source);
        try testing.expectEqualStrings("This is a title", model.acc_title.?);
        try testing.expectEqualStrings(
            "This is a description\nusing multiple lines",
            model.acc_descr.?,
        );
    }
    {
        const source = "gitGraph\n commit\n branch title.v2\n commit\n" ++
            " branch titles\n checkout titles\n commit\n branch title/x\n commit\n";
        const model = try parse(arena, source);
        try testing.expectEqual(@as(usize, 4), model.branches.len);
        try testing.expectEqualStrings("title.v2", model.branches[1].name);
        try testing.expectEqualStrings("titles", model.branches[2].name);
        try testing.expectEqualStrings("title/x", model.branches[3].name);
    }
    {
        const source = "gitGraph:\n commit\n branch azAZ_-./test\n branch 1.0.1\n" ++
            " branch branch01\n branch checkout02\n branch cherry-pick03\n" ++
            " branch branch/example-branch\n branch merge/test_merge\n branch A\n";
        const model = try parse(arena, source);
        try testing.expectEqual(@as(usize, 9), model.branches.len);
        try testing.expectEqualStrings("azAZ_-./test", model.branches[1].name);
        try testing.expectEqualStrings("1.0.1", model.branches[2].name);
        try testing.expectEqualStrings("A", model.branches[8].name);
        const sc = try renderScene(arena, source, .{});
        try checkScene(sc);
    }
    {
        const source = "gitGraph\n commit\n branch \"branch\"\n checkout \"branch\"\n" ++
            " commit\n checkout main\n merge \"branch\"\n";
        const model = try parse(arena, source);
        try testing.expectEqual(@as(usize, 3), model.commits.len);
        try testing.expectEqual(@as(usize, 2), model.branches.len);
        try testing.expectEqualStrings("branch", model.branches[1].name);
        try testing.expectEqual(CommitType.merge, model.commits[2].kind);
        try testing.expectEqualStrings("branch", model.branches[model.commits[1].branch].name);
    }
    {
        const source = "gitGraph\n" ++
            "  commit \"hello\" tag:\"a\" tag:\"b\"\n" ++
            "  commit msg:\"world\" type:REVERSE\n";
        const model = try parse(arena, source);
        try testing.expectEqualStrings("hello", model.commits[0].message);
        try testing.expectEqual(@as(usize, 2), model.commits[0].tags.len);
        try testing.expectEqualStrings("a", model.commits[0].tags[0]);
        try testing.expectEqualStrings("b", model.commits[0].tags[1]);
        try testing.expectEqualStrings("world", model.commits[1].message);
        try testing.expectEqual(CommitType.reverse, model.commits[1].kind);
        const sc = try renderScene(arena, source, .{});
        try testing.expect(hasText(sc, "a"));
        try testing.expect(hasText(sc, "b"));
        try checkScene(sc);
    }
    {
        const source = "---\nconfig:\n  gitGraph:\n    showBranches: false\n" ++
            "    showCommitLabel: false\n---\ngitGraph\n commit id:\"A\" tag:\"t\"\n" ++
            " branch b\n commit\n";
        const model = try parse(arena, source);
        try testing.expect(!model.config.show_branches);
        try testing.expect(!model.config.show_commit_label);
        const sc = try renderScene(arena, source, .{});
        try testing.expect(!hasText(sc, "main"));
        try testing.expect(!hasText(sc, "b"));
        try testing.expect(!hasText(sc, "A"));
        try testing.expect(hasText(sc, "t"));
        try checkScene(sc);
    }
    {
        const source = "---\nconfig:\n  gitGraph:\n    showBranches: false\n" ++
            "---\ngitGraph\n";
        const sc = try renderScene(arena, source, .{});
        try checkScene(sc);
        try testing.expectEqual(@as(usize, 0), sc.items.len);
    }
}

fn buildLargeSource(arena: Allocator) ![]const u8 {
    var out: ArrayList(u8) = .empty;
    try out.appendSlice(arena, "gitGraph\n");
    try out.appendSlice(arena, "  commit\n");
    var branch: u32 = 0;
    while (branch < 20) : (branch += 1) {
        try out.appendSlice(arena, try arena.print("  branch b{d}\n", .{branch}));
        var offset: u32 = 0;
        while (offset < 9) : (offset += 1) {
            try out.appendSlice(arena, "  commit\n");
        }
        try out.appendSlice(arena, "  checkout main\n");
        try out.appendSlice(arena, try arena.print(
            "  merge b{d} tag:\"m{d}\"\n",
            .{ branch, branch },
        ));
    }
    return out.toOwnedSlice(arena);
}

test "generated larger graph: 20 branches and 200+ commits" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try buildLargeSource(arena);
    const model = try parse(arena, source);
    try testing.expectEqual(@as(usize, 21), model.branches.len);
    try testing.expectEqual(@as(usize, 201), model.commits.len);
    const sc = try renderScene(arena, source, .{});
    try checkScene(sc);
    try testing.expect(hasText(sc, "b19"));
    try testing.expect(hasText(sc, "m19"));
    try testing.expect(hasText(sc, "main"));
    const svg = try renderSvg(arena, source, .{});
    try testing.expectStringStartsWith(svg, "<svg ");
    try testing.expectStringEndsWith(svg, "</g></svg>");
    try testing.expect(mem.find(u8, svg, "NaN") == null);
    try testing.expect(mem.find(u8, svg, "inf") == null);

    var other_arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer other_arena_state.deinit();
    const other_arena = other_arena_state.allocator();
    const source_copy = try buildLargeSource(other_arena);
    const other_svg = try renderSvg(other_arena, source_copy, .{});
    try testing.expectEqualStrings(svg, other_svg);
}
