//! Mermaid source preprocessing: text cleanup, frontmatter, directives, comments.
//!
//! Returned slices borrow either `source` (clean-input fast path) or the
//! caller's `arena`. They stay valid until the arena is reset or `source` is
//! invalidated. Clean input performs no allocation.

const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const max_source_len: usize = 50_000;

pub const Result = struct {
    text: []const u8,
    with_comments: []const u8,
    title: ?[]const u8,
    frontmatter_line_offset: usize,
    wrap: ?bool,
    html_labels: ?bool,
    show_sequence_numbers: ?bool,
    mirror_actors: ?bool,

    pub const empty: Result = .{
        .text = "",
        .with_comments = "",
        .title = null,
        .frontmatter_line_offset = 0,
        .wrap = null,
        .html_labels = null,
        .show_sequence_numbers = null,
        .mirror_actors = null,
    };
};

const Flags = struct {
    wrap: ?bool = null,
    html_labels: ?bool = null,
    show_sequence_numbers: ?bool = null,
    mirror_actors: ?bool = null,

    fn set(self: *Flags, key: []const u8, value: bool) void {
        if (mem.eql(u8, key, "wrap")) {
            self.wrap = value;
        } else if (mem.eql(u8, key, "htmlLabels")) {
            self.html_labels = value;
        } else if (mem.eql(u8, key, "showSequenceNumbers")) {
            self.show_sequence_numbers = value;
        } else if (mem.eql(u8, key, "mirrorActors")) {
            self.mirror_actors = value;
        }
    }

    fn merge(self: *Flags, other: Flags) void {
        if (other.wrap) |value| self.wrap = value;
        if (other.html_labels) |value| self.html_labels = value;
        if (other.show_sequence_numbers) |value| self.show_sequence_numbers = value;
        if (other.mirror_actors) |value| self.mirror_actors = value;
    }
};

/// Preprocess `source` (Mermaid 12.1.0 pipeline). Errors: `SourceTooLong`,
/// `InvalidFrontMatter`, `OutOfMemory`.
pub fn run(arena: Allocator, source: []const u8) !Result {
    return runWithLimit(arena, source, max_source_len);
}

/// Preprocess `source` with a caller-supplied byte cap. `renderTo` passes
/// `Options.limits.max_source_bytes` here so raising that limit works.
pub fn runWithLimit(arena: Allocator, source: []const u8, max_len: usize) !Result {
    if (source.len > max_len) return error.SourceTooLong;
    if (isClean(source)) return .{
        .text = source,
        .with_comments = source,
        .title = null,
        .frontmatter_line_offset = 0,
        .wrap = null,
        .html_labels = null,
        .show_sequence_numbers = null,
        .mirror_actors = null,
    };
    return runSlow(arena, source);
}

fn isClean(source: []const u8) bool {
    if (source.len == 0) return true;
    if (startsWithBom(source)) return false;
    if (std.ascii.isWhitespace(source[0])) return false;
    if (mem.findScalar(u8, source, '\r') != null) return false;
    if (mem.startsWith(u8, source, "---") and matchFrontMatter(source) != null) return false;
    if (mem.find(u8, source, "%%{") != null) return false;
    if (mem.findScalar(u8, source, '%') != null and containsCommentLine(source)) return false;
    if (mem.findScalar(u8, source, '<') != null and scanHtmlQuotes(source, null)) return false;
    return true;
}

fn runSlow(arena: Allocator, source: []const u8) !Result {
    const cleaned = try cleanupText(arena, source);
    const normalized = cleaned.text;
    var flags: Flags = .{};
    var title: ?[]const u8 = null;
    var offset: usize = 0;
    var rest = normalized;
    if (matchFrontMatter(normalized)) |front| {
        const body = try dedentBody(arena, front.body, front.indent);
        var parser: YamlParser = .init(arena, body, &flags);
        try parser.parse();
        title = parser.title;
        offset = countNewlines(normalized[0..front.length]);
        rest = normalized[front.length..];
    }
    var with_comments = rest;
    var owned = cleaned.owned;
    if (mem.find(u8, rest, "%%{") != null) {
        with_comments = try stripDirectives(arena, rest, &flags);
        owned = true;
    }
    if (!owned) with_comments = try arena.dupe(u8, with_comments);
    const text = try cleanupComments(arena, with_comments);
    return .{
        .text = text,
        .with_comments = with_comments,
        .title = title,
        .frontmatter_line_offset = offset,
        .wrap = flags.wrap,
        .html_labels = flags.html_labels,
        .show_sequence_numbers = flags.show_sequence_numbers,
        .mirror_actors = flags.mirror_actors,
    };
}

fn startsWithBom(source: []const u8) bool {
    return source.len >= 3 and source[0] == 0xEF and source[1] == 0xBB and source[2] == 0xBF;
}

const Cleaned = struct {
    text: []const u8,
    owned: bool,
};

fn cleanupText(arena: Allocator, source: []const u8) !Cleaned {
    const has_bom = startsWithBom(source);
    const has_cr = mem.findScalar(u8, source, '\r') != null;
    var text: []const u8 = source;
    var mutable: ?[]u8 = null;
    if (has_bom or has_cr) {
        const buf = try arena.alloc(u8, source.len);
        const len = normalizeInto(buf, source, has_bom);
        mutable = buf;
        text = buf[0..len];
    }
    if (mem.findScalar(u8, text, '<') != null and scanHtmlQuotes(text, null)) {
        if (mutable == null) {
            const copy = try arena.dupe(u8, text);
            mutable = copy;
            text = copy;
        }
        _ = scanHtmlQuotes(text, mutable.?[0..text.len]);
    }
    return .{ .text = text, .owned = mutable != null };
}

fn normalizeInto(buf: []u8, source: []const u8, has_bom: bool) usize {
    var out: usize = 0;
    var i: usize = if (has_bom) 3 else 0;
    while (i < source.len) {
        const c = source[i];
        if (c == '\r') {
            buf[out] = '\n';
            out += 1;
            i += if (i + 1 < source.len and source[i + 1] == '\n') 2 else 1;
        } else {
            buf[out] = c;
            out += 1;
            i += 1;
        }
    }
    return out;
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn scanHtmlQuotes(text: []const u8, out: ?[]u8) bool {
    var changed = false;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '<' or i + 1 >= text.len or !isWordChar(text[i + 1])) {
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < text.len and isWordChar(text[j])) j += 1;
        const gt = mem.findScalarPos(u8, text, j, '>') orelse break;
        var k = j;
        while (k + 1 < gt) {
            if (text[k] == '=' and text[k + 1] == '"') {
                const close = mem.findScalarPos(u8, text, k + 2, '"') orelse break;
                if (close >= gt) break;
                changed = true;
                if (out) |o| {
                    o[k + 1] = '\'';
                    o[close] = '\'';
                }
                k = close + 1;
                continue;
            }
            k += 1;
        }
        i = gt + 1;
    }
    return changed;
}

const FrontMatterMatch = struct {
    indent: []const u8,
    body: []const u8,
    length: usize,
};

fn matchFrontMatter(text: []const u8) ?FrontMatterMatch {
    var cursor: usize = 0;
    while (cursor < text.len and isHorizontalWhitespace(text[cursor])) cursor += 1;
    const indent = text[0..cursor];
    if (cursor + 3 > text.len or !mem.eql(u8, text[cursor .. cursor + 3], "---")) return null;
    var run_end = cursor + 3;
    while (run_end < text.len and std.ascii.isWhitespace(text[run_end])) run_end += 1;
    const first_break = mem.findScalarPos(u8, text, cursor + 3, '\n') orelse return null;
    if (first_break >= run_end) return null;
    const earliest_body = first_break + 1;
    var last_closing: ?usize = null;
    var pos = earliest_body;
    while (mem.findScalarPos(u8, text, pos, '\n')) |lb| {
        if (closingFenceEnd(text, lb, indent) != null) last_closing = lb;
        pos = lb + 1;
    }
    const last_fence = last_closing orelse return null;
    var opening_end = first_break;
    var i = cursor + 3;
    while (i < run_end) : (i += 1) {
        if (text[i] == '\n' and i < last_fence) opening_end = i;
    }
    const body_start = opening_end + 1;
    pos = body_start;
    while (mem.findScalarPos(u8, text, pos, '\n')) |lb| {
        if (lb > last_fence) break;
        if (closingFenceEnd(text, lb, indent)) |end| {
            return .{ .indent = indent, .body = text[body_start..lb], .length = end + 1 };
        }
        pos = lb + 1;
    }
    return null;
}

fn closingFenceEnd(text: []const u8, lb: usize, indent: []const u8) ?usize {
    const fence_start = lb + 1;
    const after_indent = fence_start + indent.len;
    if (after_indent + 3 > text.len) return null;
    if (!mem.eql(u8, text[fence_start..after_indent], indent)) return null;
    if (!mem.eql(u8, text[after_indent .. after_indent + 3], "---")) return null;
    var j = after_indent + 3;
    var last_break: ?usize = null;
    while (j < text.len and std.ascii.isWhitespace(text[j])) : (j += 1) {
        if (text[j] == '\n') last_break = j;
    }
    return last_break;
}

fn isHorizontalWhitespace(c: u8) bool {
    return std.ascii.isWhitespace(c) and c != '\n' and c != '\r';
}

fn countNewlines(text: []const u8) usize {
    var count: usize = 0;
    for (text) |c| {
        if (c == '\n') count += 1;
    }
    return count;
}

fn dedentBody(arena: Allocator, body: []const u8, indent: []const u8) ![]const u8 {
    if (indent.len == 0) return body;
    const buf = try arena.alloc(u8, body.len);
    var out: usize = 0;
    var pos: usize = 0;
    while (pos < body.len) {
        const line_end = mem.findScalarPos(u8, body, pos, '\n') orelse body.len;
        const line = body[pos..line_end];
        const content = if (mem.startsWith(u8, line, indent)) line[indent.len..] else line;
        if (content.len > 0) {
            @memcpy(buf[out .. out + content.len], content);
            out += content.len;
        }
        if (line_end < body.len) {
            buf[out] = '\n';
            out += 1;
            pos = line_end + 1;
        } else {
            pos = body.len;
        }
    }
    return buf[0..out];
}

const YamlError = error{ InvalidFrontMatter, OutOfMemory };

const Quoted = struct {
    raw: []const u8,
    end: usize,
};

fn consumeQuoted(text: []const u8, start: usize) YamlError!Quoted {
    const quote = text[start];
    var i = start + 1;
    while (i < text.len) {
        const c = text[i];
        if (quote == '"') {
            if (c == '\\') {
                if (i + 1 >= text.len) return error.InvalidFrontMatter;
                const esc = text[i + 1];
                if (isSimpleEscape(esc)) {
                    i += 2;
                    continue;
                }
                switch (esc) {
                    'x' => {
                        if (!checkHex(text, i + 2, 2)) return error.InvalidFrontMatter;
                        i += 4;
                    },
                    'u' => {
                        if (!checkHex(text, i + 2, 4)) return error.InvalidFrontMatter;
                        i += 6;
                    },
                    'U' => {
                        if (!checkHex(text, i + 2, 8)) return error.InvalidFrontMatter;
                        i += 10;
                    },
                    else => return error.InvalidFrontMatter,
                }
                continue;
            }
            if (c == '"') return .{ .raw = text[start + 1 .. i], .end = i + 1 };
            i += 1;
        } else {
            if (c == '\'') {
                if (i + 1 < text.len and text[i + 1] == '\'') {
                    i += 2;
                    continue;
                }
                return .{ .raw = text[start + 1 .. i], .end = i + 1 };
            }
            i += 1;
        }
    }
    return error.InvalidFrontMatter;
}

fn isSimpleEscape(c: u8) bool {
    return switch (c) {
        '0', 'a', 'b', 't', 'n', 'v', 'f', 'r', 'e', ' ' => true,
        '"', '/', '\\', 'N', '_', 'L', 'P', '\n' => true,
        else => false,
    };
}

fn checkHex(text: []const u8, start: usize, count: usize) bool {
    if (start + count > text.len) return false;
    for (text[start .. start + count]) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

fn decodeQuoted(arena: Allocator, raw: []const u8, quote: u8) YamlError![]const u8 {
    if (quote == '\'') return decodeSingleQuoted(arena, raw);
    return decodeDoubleQuoted(arena, raw);
}

fn decodeSingleQuoted(arena: Allocator, raw: []const u8) YamlError![]const u8 {
    const buf = try arena.alloc(u8, raw.len);
    var out: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c == '\'' and i + 1 < raw.len and raw[i + 1] == '\'') {
            buf[out] = '\'';
            out += 1;
            i += 2;
        } else if (c == '\n') {
            buf[out] = ' ';
            out += 1;
            i += 1;
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) i += 1;
        } else {
            buf[out] = c;
            out += 1;
            i += 1;
        }
    }
    return buf[0..out];
}

fn decodeDoubleQuoted(arena: Allocator, raw: []const u8) YamlError![]const u8 {
    const buf = try arena.alloc(u8, raw.len + 4);
    var out: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c == '\\') {
            if (i + 1 >= raw.len) return error.InvalidFrontMatter;
            const esc = raw[i + 1];
            i += 2;
            try appendEscape(buf, &out, raw, &i, esc);
        } else if (c == '\n') {
            buf[out] = ' ';
            out += 1;
            i += 1;
            while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t')) i += 1;
        } else {
            buf[out] = c;
            out += 1;
            i += 1;
        }
    }
    return buf[0..out];
}

fn appendEscape(buf: []u8, out: *usize, raw: []const u8, i: *usize, esc: u8) YamlError!void {
    switch (esc) {
        '0' => try putByte(buf, out, 0),
        'a' => try putByte(buf, out, 7),
        'b' => try putByte(buf, out, 8),
        't' => try putByte(buf, out, 9),
        'n' => try putByte(buf, out, 10),
        'v' => try putByte(buf, out, 11),
        'f' => try putByte(buf, out, 12),
        'r' => try putByte(buf, out, 13),
        'e' => try putByte(buf, out, 27),
        ' ' => try putByte(buf, out, ' '),
        '"' => try putByte(buf, out, '"'),
        '/' => try putByte(buf, out, '/'),
        '\\' => try putByte(buf, out, '\\'),
        'N' => try appendCodePoint(buf, out, 0x85),
        '_' => try appendCodePoint(buf, out, 0xA0),
        'L' => try appendCodePoint(buf, out, 0x2028),
        'P' => try appendCodePoint(buf, out, 0x2029),
        'x' => {
            const cp = try parseHex(raw, i.*, 2);
            i.* += 2;
            try appendCodePoint(buf, out, @intCast(cp));
        },
        'u' => {
            const cp = try parseHex(raw, i.*, 4);
            i.* += 4;
            try appendCodePoint(buf, out, @intCast(cp));
        },
        'U' => {
            const cp = try parseHex(raw, i.*, 8);
            i.* += 8;
            try appendCodePoint(buf, out, @intCast(cp));
        },
        '\n' => {
            while (i.* < raw.len and (raw[i.*] == ' ' or raw[i.*] == '\t')) i.* += 1;
        },
        else => return error.InvalidFrontMatter,
    }
}

fn putByte(buf: []u8, out: *usize, value: u8) YamlError!void {
    if (out.* >= buf.len) return error.InvalidFrontMatter;
    buf[out.*] = value;
    out.* += 1;
}

fn parseHex(text: []const u8, start: usize, count: usize) YamlError!u32 {
    if (start + count > text.len) return error.InvalidFrontMatter;
    var value: u32 = 0;
    for (text[start .. start + count]) |c| {
        const digit: u32 = if (c >= '0' and c <= '9')
            c - '0'
        else if (c >= 'a' and c <= 'f')
            c - 'a' + 10
        else if (c >= 'A' and c <= 'F')
            c - 'A' + 10
        else
            return error.InvalidFrontMatter;
        value = value * 16 + digit;
    }
    return value;
}

fn appendCodePoint(buf: []u8, out: *usize, cp: u21) YamlError!void {
    if (cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return error.InvalidFrontMatter;
    if (cp <= 0x7F) {
        try putByte(buf, out, @intCast(cp));
    } else if (cp <= 0x7FF) {
        try putByte(buf, out, @intCast(0xC0 | (cp >> 6)));
        try putByte(buf, out, @intCast(0x80 | (cp & 0x3F)));
    } else if (cp <= 0xFFFF) {
        try putByte(buf, out, @intCast(0xE0 | (cp >> 12)));
        try putByte(buf, out, @intCast(0x80 | ((cp >> 6) & 0x3F)));
        try putByte(buf, out, @intCast(0x80 | (cp & 0x3F)));
    } else {
        try putByte(buf, out, @intCast(0xF0 | (cp >> 18)));
        try putByte(buf, out, @intCast(0x80 | ((cp >> 12) & 0x3F)));
        try putByte(buf, out, @intCast(0x80 | ((cp >> 6) & 0x3F)));
        try putByte(buf, out, @intCast(0x80 | (cp & 0x3F)));
    }
}

const YamlParser = struct {
    const Context = enum { root, config, ignore };
    const Target = enum {
        none,
        title,
        config,
        flag_html_labels,
        flag_wrap,
        flag_show_sequence_numbers,
        flag_mirror_actors,
    };
    const Entry = struct { key: []const u8, value_start: usize };

    arena: Allocator,
    body: []const u8,
    pos: usize = 0,
    flags: *Flags,
    title: ?[]const u8 = null,

    fn init(arena: Allocator, body: []const u8, flags: *Flags) YamlParser {
        return .{ .arena = arena, .body = body, .flags = flags };
    }

    fn parse(self: *YamlParser) YamlError!void {
        self.skipIgnorable();
        if (self.pos >= self.body.len) return;
        const line = self.currentLine();
        const indent = try countIndent(line);
        if (isSequenceItem(line[indent..])) {
            self.pos = self.body.len;
            return;
        }
        try self.parseMapping(indent, .root);
        self.skipIgnorable();
        if (self.pos < self.body.len) return error.InvalidFrontMatter;
    }

    fn parseMapping(self: *YamlParser, indent: usize, context: Context) YamlError!void {
        while (true) {
            self.skipIgnorable();
            if (self.pos >= self.body.len) break;
            const line = self.currentLine();
            const line_indent = try countIndent(line);
            if (line_indent < indent) break;
            if (line_indent > indent) return error.InvalidFrontMatter;
            try self.parseEntry(indent, line[line_indent..], context);
        }
    }

    fn parseEntry(
        self: *YamlParser,
        indent: usize,
        content: []const u8,
        context: Context,
    ) YamlError!void {
        const line = self.currentLine();
        const line_end = self.pos + line.len;
        const entry = try splitEntry(content);
        const value_abs = self.pos + indent + entry.value_start;
        const target = resolveTarget(context, entry.key);
        if (value_abs >= line_end or self.body[value_abs] == '#') {
            self.pos = if (line_end < self.body.len) line_end + 1 else self.body.len;
            try self.parseNested(indent, context, target);
            return;
        }
        const first = self.body[value_abs];
        if (first == '"' or first == '\'') {
            const quoted = try consumeQuoted(self.body, value_abs);
            try self.finishValue(quoted.end);
            try self.applyQuoted(target, quoted.raw, first);
        } else if (first == '{' or first == '[') {
            const end = try scanFlow(self.body, value_abs);
            try self.finishValue(end);
            if (context == .config or target == .config) {
                var scanner: FlowFlagScanner = .{
                    .text = self.body[value_abs..end],
                    .flags = self.flags,
                };
                scanner.scan();
            }
        } else if (first == '|' or first == '>') {
            try validateBlockHeader(self.body[value_abs + 1 .. line_end]);
            self.pos = if (line_end < self.body.len) line_end + 1 else self.body.len;
            try self.skipBlockScalar(indent);
        } else {
            const raw = plainScalar(self.body, value_abs, line_end);
            if (hasPlainMappingColon(raw)) return error.InvalidFrontMatter;
            try self.finishValue(line_end);
            try self.applyPlain(target, raw);
        }
    }

    fn parseNested(
        self: *YamlParser,
        parent_indent: usize,
        context: Context,
        target: Target,
    ) YamlError!void {
        self.skipIgnorable();
        if (self.pos >= self.body.len) return;
        const line = self.currentLine();
        const next_indent = try countIndent(line);
        if (next_indent <= parent_indent) return;
        if (isSequenceItem(line[next_indent..])) {
            self.skipIndentedBlock(next_indent);
            return;
        }
        const child: Context = switch (context) {
            .ignore => .ignore,
            .root => if (target == .config) .config else .ignore,
            .config => if (isFlagTarget(target)) .ignore else .config,
        };
        try self.parseMapping(next_indent, child);
    }

    fn finishValue(self: *YamlParser, end_abs: usize) YamlError!void {
        const line_end = mem.findScalarPos(u8, self.body, end_abs, '\n') orelse self.body.len;
        const tail = mem.trimStart(u8, self.body[end_abs..line_end], " \t");
        if (tail.len != 0 and tail[0] != '#') return error.InvalidFrontMatter;
        self.pos = if (line_end < self.body.len) line_end + 1 else self.body.len;
    }

    fn applyQuoted(self: *YamlParser, target: Target, raw: []const u8, quote: u8) YamlError!void {
        if (target != .title) return;
        const decoded = try decodeQuoted(self.arena, raw, quote);
        if (decoded.len > 0) self.title = decoded;
    }

    fn applyPlain(self: *YamlParser, target: Target, raw: []const u8) YamlError!void {
        if (target == .title) {
            if (raw.len > 0 and !isYamlNull(raw)) self.title = try self.arena.dupe(u8, raw);
            return;
        }
        self.setFlagScalar(target, raw);
    }

    fn setFlagScalar(self: *YamlParser, target: Target, raw: []const u8) void {
        const value = parseBoolScalar(raw) orelse return;
        switch (target) {
            .flag_html_labels => self.flags.html_labels = value,
            .flag_wrap => self.flags.wrap = value,
            .flag_show_sequence_numbers => self.flags.show_sequence_numbers = value,
            .flag_mirror_actors => self.flags.mirror_actors = value,
            else => {},
        }
    }

    fn skipBlockScalar(self: *YamlParser, parent_indent: usize) YamlError!void {
        while (self.pos < self.body.len) {
            const line = self.currentLine();
            if (isBlankLine(line)) {
                self.advanceLine();
                continue;
            }
            const indent = try countIndent(line);
            if (indent <= parent_indent) break;
            self.advanceLine();
        }
    }

    fn skipIndentedBlock(self: *YamlParser, min_indent: usize) void {
        while (true) {
            self.skipIgnorable();
            if (self.pos >= self.body.len) break;
            const line = self.currentLine();
            const indent = countIndent(line) catch break;
            if (indent < min_indent) break;
            self.advanceLine();
        }
    }

    fn skipIgnorable(self: *YamlParser) void {
        while (self.pos < self.body.len) {
            const line = self.currentLine();
            if (!isBlankLine(line) and !isYamlComment(line)) return;
            self.advanceLine();
        }
    }

    fn currentLine(self: *YamlParser) []const u8 {
        const line_end = mem.findScalarPos(u8, self.body, self.pos, '\n') orelse self.body.len;
        return self.body[self.pos..line_end];
    }

    fn advanceLine(self: *YamlParser) void {
        const line = self.currentLine();
        const line_end = self.pos + line.len;
        self.pos = if (line_end < self.body.len) line_end + 1 else self.body.len;
    }
};

const FlowFlagScanner = struct {
    text: []const u8,
    pos: usize = 0,
    flags: *Flags,

    fn scan(self: *FlowFlagScanner) void {
        if (self.pos >= self.text.len) return;
        if (self.text[self.pos] == '{') {
            self.scanMap();
        } else if (self.text[self.pos] == '[') {
            self.scanSeq();
        } else {
            self.scanValue("");
        }
    }

    fn scanMap(self: *FlowFlagScanner) void {
        if (!self.eat('{')) return;
        while (self.pos < self.text.len) {
            self.skipSpace();
            if (self.eat('}')) return;
            const key = self.readKey() orelse return;
            self.skipSpace();
            if (!self.eat(':')) return;
            self.skipSpace();
            self.scanValue(key);
            self.skipSpace();
            if (self.eat(',')) continue;
            if (self.eat('}')) return;
            return;
        }
    }

    fn scanSeq(self: *FlowFlagScanner) void {
        if (!self.eat('[')) return;
        while (self.pos < self.text.len) {
            self.skipSpace();
            if (self.eat(']')) return;
            self.scanValue("");
            self.skipSpace();
            if (self.eat(',')) continue;
            if (self.eat(']')) return;
            return;
        }
    }

    fn scanValue(self: *FlowFlagScanner, key: []const u8) void {
        self.skipSpace();
        if (self.pos >= self.text.len) return;
        const c = self.text[self.pos];
        if (c == '{') {
            self.scanMap();
            return;
        }
        if (c == '[') {
            self.scanSeq();
            return;
        }
        if (c == '"' or c == '\'') {
            const quoted = consumeQuoted(self.text, self.pos) catch return;
            self.pos = quoted.end;
            return;
        }
        const start = self.pos;
        while (self.pos < self.text.len) : (self.pos += 1) {
            const ch = self.text[self.pos];
            if (ch == ',' or ch == '}' or ch == ']') break;
            if (ch == '#') {
                if (self.pos == start) break;
                const prev = self.text[self.pos - 1];
                if (prev == ' ' or prev == '\t') break;
            }
        }
        const raw = mem.trim(u8, self.text[start..self.pos], " \t\n\r");
        if (parseBoolScalar(raw)) |value| self.flags.set(key, value);
    }

    fn readKey(self: *FlowFlagScanner) ?[]const u8 {
        self.skipSpace();
        if (self.pos >= self.text.len) return null;
        const c = self.text[self.pos];
        if (c == '"' or c == '\'') {
            const quoted = consumeQuoted(self.text, self.pos) catch return null;
            self.pos = quoted.end;
            return quoted.raw;
        }
        const start = self.pos;
        while (self.pos < self.text.len) : (self.pos += 1) {
            const ch = self.text[self.pos];
            if (ch == ':' or ch == ',' or ch == '}' or ch == ']' or ch == '{' or ch == '[') break;
            if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') break;
        }
        if (self.pos == start) return null;
        return self.text[start..self.pos];
    }

    fn skipSpace(self: *FlowFlagScanner) void {
        while (self.pos < self.text.len) {
            const c = self.text[self.pos];
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
                self.pos += 1;
            } else if (c == '#') {
                self.pos = mem.findScalarPos(u8, self.text, self.pos, '\n') orelse self.text.len;
            } else {
                return;
            }
        }
    }

    fn eat(self: *FlowFlagScanner, c: u8) bool {
        if (self.pos < self.text.len and self.text[self.pos] == c) {
            self.pos += 1;
            return true;
        }
        return false;
    }
};

fn isBlankLine(line: []const u8) bool {
    for (line) |c| {
        if (c != ' ' and c != '\t') return false;
    }
    return true;
}

fn isYamlComment(line: []const u8) bool {
    const trimmed = mem.trimStart(u8, line, " \t");
    return trimmed.len > 0 and trimmed[0] == '#';
}

fn countIndent(line: []const u8) YamlError!usize {
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == ' ') continue;
        if (line[i] == '\t') return error.InvalidFrontMatter;
        break;
    }
    return i;
}

fn isSequenceItem(content: []const u8) bool {
    if (content.len == 0 or content[0] != '-') return false;
    return content.len == 1 or content[1] == ' ' or content[1] == '\t';
}

fn splitEntry(content: []const u8) YamlError!YamlParser.Entry {
    if (content.len == 0 or isSequenceItem(content)) return error.InvalidFrontMatter;
    if (content[0] == '"' or content[0] == '\'') {
        const quoted = try consumeQuoted(content, 0);
        var i = quoted.end;
        while (i < content.len and (content[i] == ' ' or content[i] == '\t')) i += 1;
        if (i >= content.len or content[i] != ':') return error.InvalidFrontMatter;
        var value_start = i + 1;
        while (value_start < content.len and
            (content[value_start] == ' ' or content[value_start] == '\t'))
        {
            value_start += 1;
        }
        return .{ .key = quoted.raw, .value_start = value_start };
    }
    const colon = mem.findScalar(u8, content, ':') orelse return error.InvalidFrontMatter;
    const key = mem.trimEnd(u8, content[0..colon], " \t");
    if (key.len == 0) return error.InvalidFrontMatter;
    var value_start = colon + 1;
    while (value_start < content.len and
        (content[value_start] == ' ' or content[value_start] == '\t'))
    {
        value_start += 1;
    }
    return .{ .key = key, .value_start = value_start };
}

fn plainScalar(body: []const u8, start: usize, line_end: usize) []const u8 {
    var end = line_end;
    var i = start;
    while (i < line_end) : (i += 1) {
        if (body[i] == '#' and (i == start or body[i - 1] == ' ' or body[i - 1] == '\t')) {
            end = i;
            break;
        }
    }
    return mem.trimEnd(u8, body[start..end], " \t");
}

fn hasPlainMappingColon(raw: []const u8) bool {
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] != ':') continue;
        if (i + 1 == raw.len) return true;
        const next = raw[i + 1];
        if (next == ' ' or next == '\t') return true;
    }
    return false;
}

fn isYamlNull(raw: []const u8) bool {
    if (mem.eql(u8, raw, "~")) return true;
    return std.ascii.eqlIgnoreCase(raw, "null");
}

fn parseBoolScalar(raw: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(raw, "true")) return true;
    if (std.ascii.eqlIgnoreCase(raw, "false")) return false;
    return null;
}

fn isFlagTarget(target: YamlParser.Target) bool {
    return switch (target) {
        .flag_html_labels, .flag_wrap, .flag_show_sequence_numbers, .flag_mirror_actors => true,
        else => false,
    };
}

fn resolveTarget(context: YamlParser.Context, key: []const u8) YamlParser.Target {
    switch (context) {
        .root => {
            if (mem.eql(u8, key, "title")) return .title;
            if (mem.eql(u8, key, "config")) return .config;
            return .none;
        },
        .config => {
            if (mem.eql(u8, key, "htmlLabels")) return .flag_html_labels;
            if (mem.eql(u8, key, "wrap")) return .flag_wrap;
            if (mem.eql(u8, key, "showSequenceNumbers")) return .flag_show_sequence_numbers;
            if (mem.eql(u8, key, "mirrorActors")) return .flag_mirror_actors;
            return .none;
        },
        .ignore => return .none,
    }
}

fn validateBlockHeader(tail: []const u8) YamlError!void {
    const trimmed = mem.trimStart(u8, tail, " \t");
    if (trimmed.len == 0 or trimmed[0] == '#') return;
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        const c = trimmed[i];
        if (c == '-' or c == '+' or std.ascii.isDigit(c)) continue;
        break;
    }
    const rest = mem.trimStart(u8, trimmed[i..], " \t");
    if (rest.len != 0 and rest[0] != '#') return error.InvalidFrontMatter;
}

fn scanFlow(text: []const u8, start: usize) YamlError!usize {
    var stack: [64]u8 = undefined;
    var depth: usize = 0;
    var i = start;
    while (i < text.len) {
        const c = text[i];
        switch (c) {
            '"', '\'' => {
                const quoted = try consumeQuoted(text, i);
                i = quoted.end;
            },
            '{' => {
                if (depth >= stack.len) return error.InvalidFrontMatter;
                stack[depth] = '}';
                depth += 1;
                i += 1;
            },
            '[' => {
                if (depth >= stack.len) return error.InvalidFrontMatter;
                stack[depth] = ']';
                depth += 1;
                i += 1;
            },
            '}', ']' => {
                if (depth == 0 or stack[depth - 1] != c) return error.InvalidFrontMatter;
                depth -= 1;
                i += 1;
                if (depth == 0) return i;
            },
            '#' => {
                if (i > start) {
                    const prev = text[i - 1];
                    if (prev == ' ' or prev == '\t' or prev == '\n') {
                        i = mem.findScalarPos(u8, text, i, '\n') orelse text.len;
                        continue;
                    }
                }
                i += 1;
            },
            else => i += 1,
        }
    }
    return error.InvalidFrontMatter;
}

fn stripDirectives(arena: Allocator, text: []const u8, flags: *Flags) ![]const u8 {
    // Only closed %%{...}%% blocks are removed; an unclosed marker stays so the
    // comment pass, which skips %%{, leaves malformed directives visible.
    const buf = try arena.alloc(u8, text.len);
    var out: usize = 0;
    var copy_from: usize = 0;
    var search_from: usize = 0;
    while (mem.findPos(u8, text, search_from, "%%{")) |marker| {
        const close = mem.findPos(u8, text, marker + 3, "}%%") orelse break;
        const prefix_len = marker - copy_from;
        if (prefix_len > 0) {
            @memcpy(buf[out .. out + prefix_len], text[copy_from..marker]);
            out += prefix_len;
        }
        processDirective(text[marker + 3 .. close], flags);
        const span_end = close + 3;
        copy_from = span_end;
        search_from = span_end;
    }
    const tail_len = text.len - copy_from;
    if (tail_len > 0) {
        @memcpy(buf[out .. out + tail_len], text[copy_from..]);
        out += tail_len;
    }
    return buf[0..out];
}

fn processDirective(content: []const u8, flags: *Flags) void {
    const trimmed = mem.trim(u8, content, " \t\n\r\x0b\x0c");
    if (trimmed.len == 0) return;
    var end: usize = 0;
    while (end < trimmed.len and isWordChar(trimmed[end])) end += 1;
    if (end == 0) return;
    const kind = trimmed[0..end];
    var pos = end;
    while (pos < trimmed.len and std.ascii.isWhitespace(trimmed[pos])) pos += 1;
    const rest = if (pos < trimmed.len and trimmed[pos] == ':')
        mem.trimStart(u8, trimmed[pos + 1 ..], " \t\n\r\x0b\x0c")
    else
        mem.trim(u8, trimmed[end..], " \t\n\r\x0b\x0c");
    if (mem.eql(u8, kind, "wrap")) {
        flags.wrap = true;
        return;
    }
    if (!mem.eql(u8, kind, "init") and !mem.eql(u8, kind, "initialize")) return;
    var local: Flags = .{};
    var parser: JsonParser = .{ .text = rest, .flags = &local };
    parser.parseDocument() catch return;
    flags.merge(local);
}

const JsonParser = struct {
    const Err = error{InvalidJson};

    text: []const u8,
    pos: usize = 0,
    flags: *Flags,

    fn parseDocument(self: *JsonParser) Err!void {
        self.skipWhitespace();
        _ = try self.parseValue(0);
        self.skipWhitespace();
        if (self.pos != self.text.len) return error.InvalidJson;
    }

    fn parseValue(self: *JsonParser, depth: usize) Err!?bool {
        if (depth > 32) return error.InvalidJson;
        self.skipWhitespace();
        if (self.pos >= self.text.len) return error.InvalidJson;
        return switch (self.text[self.pos]) {
            '{' => blk: {
                try self.parseObject(depth + 1);
                break :blk null;
            },
            '[' => blk: {
                try self.parseArray(depth + 1);
                break :blk null;
            },
            '"', '\'' => blk: {
                _ = try self.parseString();
                break :blk null;
            },
            't' => blk: {
                try self.expectLiteral("true");
                break :blk true;
            },
            'f' => blk: {
                try self.expectLiteral("false");
                break :blk false;
            },
            'n' => blk: {
                try self.expectLiteral("null");
                break :blk null;
            },
            '-', '0'...'9' => blk: {
                try self.parseNumber();
                break :blk null;
            },
            else => error.InvalidJson,
        };
    }

    fn parseObject(self: *JsonParser, depth: usize) Err!void {
        self.pos += 1;
        self.skipWhitespace();
        if (self.pos < self.text.len and self.text[self.pos] == '}') {
            self.pos += 1;
            return;
        }
        while (true) {
            self.skipWhitespace();
            const key = try self.parseString();
            self.skipWhitespace();
            if (self.pos >= self.text.len or self.text[self.pos] != ':') return error.InvalidJson;
            self.pos += 1;
            if (try self.parseValue(depth)) |value| self.flags.set(key, value);
            self.skipWhitespace();
            if (self.pos >= self.text.len) return error.InvalidJson;
            const c = self.text[self.pos];
            if (c == ',') {
                self.pos += 1;
                self.skipWhitespace();
                if (self.pos < self.text.len and self.text[self.pos] == '}') {
                    return error.InvalidJson;
                }
                continue;
            }
            if (c == '}') {
                self.pos += 1;
                return;
            }
            return error.InvalidJson;
        }
    }

    fn parseArray(self: *JsonParser, depth: usize) Err!void {
        self.pos += 1;
        self.skipWhitespace();
        if (self.pos < self.text.len and self.text[self.pos] == ']') {
            self.pos += 1;
            return;
        }
        while (true) {
            _ = try self.parseValue(depth);
            self.skipWhitespace();
            if (self.pos >= self.text.len) return error.InvalidJson;
            const c = self.text[self.pos];
            if (c == ',') {
                self.pos += 1;
                self.skipWhitespace();
                if (self.pos < self.text.len and self.text[self.pos] == ']') {
                    return error.InvalidJson;
                }
                continue;
            }
            if (c == ']') {
                self.pos += 1;
                return;
            }
            return error.InvalidJson;
        }
    }

    fn parseString(self: *JsonParser) Err![]const u8 {
        if (self.pos >= self.text.len) return error.InvalidJson;
        const quote = self.text[self.pos];
        if (quote != '"' and quote != '\'') return error.InvalidJson;
        var i = self.pos + 1;
        while (i < self.text.len) {
            const c = self.text[i];
            if (c == '\\') {
                if (i + 1 >= self.text.len) return error.InvalidJson;
                switch (self.text[i + 1]) {
                    '"', '\'', '\\', '/', 'b', 'f', 'n', 'r', 't' => i += 2,
                    'u' => {
                        if (!checkHex(self.text, i + 2, 4)) return error.InvalidJson;
                        i += 6;
                    },
                    else => return error.InvalidJson,
                }
                continue;
            }
            if (c == quote) {
                const inner = self.text[self.pos + 1 .. i];
                self.pos = i + 1;
                return inner;
            }
            if (c < 0x20) return error.InvalidJson;
            i += 1;
        }
        return error.InvalidJson;
    }

    fn expectLiteral(self: *JsonParser, literal: []const u8) Err!void {
        if (!mem.startsWith(u8, self.text[self.pos..], literal)) return error.InvalidJson;
        self.pos += literal.len;
    }

    fn parseNumber(self: *JsonParser) Err!void {
        var i = self.pos;
        if (self.text[i] == '-') i += 1;
        if (i >= self.text.len) return error.InvalidJson;
        if (self.text[i] == '0') {
            i += 1;
        } else if (self.text[i] >= '1' and self.text[i] <= '9') {
            while (i < self.text.len and std.ascii.isDigit(self.text[i])) i += 1;
        } else {
            return error.InvalidJson;
        }
        if (i < self.text.len and self.text[i] == '.') {
            i += 1;
            if (i >= self.text.len or !std.ascii.isDigit(self.text[i])) return error.InvalidJson;
            while (i < self.text.len and std.ascii.isDigit(self.text[i])) i += 1;
        }
        if (i < self.text.len and (self.text[i] == 'e' or self.text[i] == 'E')) {
            i += 1;
            if (i < self.text.len and (self.text[i] == '+' or self.text[i] == '-')) i += 1;
            if (i >= self.text.len or !std.ascii.isDigit(self.text[i])) return error.InvalidJson;
            while (i < self.text.len and std.ascii.isDigit(self.text[i])) i += 1;
        }
        self.pos = i;
    }

    fn skipWhitespace(self: *JsonParser) void {
        while (self.pos < self.text.len) {
            switch (self.text[self.pos]) {
                ' ', '\t', '\n', '\r' => self.pos += 1,
                else => return,
            }
        }
    }
};

fn cleanupComments(arena: Allocator, text: []const u8) ![]const u8 {
    if (mem.findScalar(u8, text, '%') == null or !containsCommentLine(text)) {
        return text[trimStartIndex(text)..];
    }
    const buf = try arena.alloc(u8, text.len);
    var out: usize = 0;
    var pos: usize = 0;
    while (pos < text.len) {
        const line_end = mem.findScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = text[pos..line_end];
        if (!isCommentLine(line)) {
            if (line.len > 0) {
                @memcpy(buf[out .. out + line.len], line);
                out += line.len;
            }
            if (line_end < text.len) {
                buf[out] = '\n';
                out += 1;
            }
        }
        pos = if (line_end < text.len) line_end + 1 else text.len;
    }
    const cleaned = buf[0..out];
    return cleaned[trimStartIndex(cleaned)..];
}

fn trimStartIndex(text: []const u8) usize {
    var i: usize = 0;
    while (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
    return i;
}

fn containsCommentLine(text: []const u8) bool {
    var pos: usize = 0;
    while (pos < text.len) {
        const line_end = mem.findScalarPos(u8, text, pos, '\n') orelse text.len;
        if (isCommentLine(text[pos..line_end])) return true;
        pos = if (line_end < text.len) line_end + 1 else text.len;
    }
    return false;
}

fn isCommentLine(line: []const u8) bool {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i + 2 > line.len) return false;
    if (line[i] != '%' or line[i + 1] != '%') return false;
    if (i + 2 < line.len and line[i + 2] == '{') return false;
    return i + 2 < line.len;
}

test "run clean input returns source slices without allocation" {
    const source = "flowchart LR\n    A --> B\n";
    const result = try run(testing.failing_allocator, source);
    try testing.expectEqual(result.text.ptr, source.ptr);
    try testing.expectEqual(result.with_comments.ptr, source.ptr);
    try testing.expectEqualStrings(source, result.text);
    try testing.expect(result.title == null);
    try testing.expectEqual(@as(usize, 0), result.frontmatter_line_offset);
    try testing.expect(result.wrap == null);
    try testing.expect(result.html_labels == null);
}

test "run strips a leading UTF-8 BOM" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const result = try run(arena_state.allocator(), "\xEF\xBB\xBFflowchart LR\nA-->B");
    try testing.expectEqualStrings("flowchart LR\nA-->B", result.text);
    try testing.expectEqualStrings("flowchart LR\nA-->B", result.with_comments);
}

test "run normalizes CRLF and lone CR" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const result = try run(arena_state.allocator(), "graph TD\r\nA-->B\rC-->D");
    try testing.expectEqualStrings("graph TD\nA-->B\nC-->D", result.text);
}

test "run reads config flags from flow mappings too" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "---\n" ++
        "title: Flow\n" ++
        "config: { htmlLabels: false, sequence: { wrap: true, mirrorActors: false } }\n" ++
        "---\n" ++
        "sequenceDiagram\n";
    const result = try run(arena, source);
    try testing.expectEqualStrings("Flow", result.title.?);
    try testing.expectEqual(false, result.html_labels.?);
    try testing.expectEqual(true, result.wrap.?);
    try testing.expectEqual(false, result.mirror_actors.?);
    const nested_source =
        "---\n" ++
        "config:\n" ++
        "  sequence: { wrap: true, showSequenceNumbers: true }\n" ++
        "---\n" ++
        "sequenceDiagram\n";
    const nested = try run(arena, nested_source);
    try testing.expectEqual(true, nested.wrap.?);
    try testing.expectEqual(true, nested.show_sequence_numbers.?);
}

test "run rewrites double quotes inside HTML tags only" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "flowchart LR\nA[<div style=\"color: red\" class=\"x\">hi</div>]\nB[<br/>]";
    const result = try run(arena, source);
    try testing.expectEqualStrings(
        "flowchart LR\nA[<div style='color: red' class='x'>hi</div>]\nB[<br/>]",
        result.text,
    );
    const plain = "flowchart LR\nA[\"say = \\\"x\\\"\"]";
    const plain_result = try run(arena, plain);
    try testing.expectEqualStrings(plain, plain_result.text);
}

test "run extracts frontmatter title, config flags and offset" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const source =
        "---\n" ++
        "title: My Diagram\n" ++
        "config:\n" ++
        "  htmlLabels: false\n" ++
        "  wrap: true\n" ++
        "  showSequenceNumbers: true\n" ++
        "  mirrorActors: false\n" ++
        "---\n" ++
        "flowchart LR\n" ++
        "A-->B\n";
    const result = try run(arena_state.allocator(), source);
    try testing.expectEqualStrings("flowchart LR\nA-->B\n", result.text);
    try testing.expectEqualStrings("flowchart LR\nA-->B\n", result.with_comments);
    try testing.expect(result.title != null);
    try testing.expectEqualStrings("My Diagram", result.title.?);
    try testing.expectEqual(@as(usize, 8), result.frontmatter_line_offset);
    try testing.expectEqual(false, result.html_labels.?);
    try testing.expectEqual(true, result.wrap.?);
    try testing.expectEqual(true, result.show_sequence_numbers.?);
    try testing.expectEqual(false, result.mirror_actors.?);
}

test "run parses quoted titles and nested config values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const double_quoted =
        "---\n" ++
        "title: \"Quoted: Title\"\n" ++
        "config:\n" ++
        "  sequence:\n" ++
        "    wrap: true\n" ++
        "    showSequenceNumbers: true\n" ++
        "    mirrorActors: false\n" ++
        "  flowchart:\n" ++
        "    htmlLabels: false\n" ++
        "  theme: dark\n" ++
        "  look: classic\n" ++
        "  layout: dagre\n" ++
        "  themeVariables:\n" ++
        "    primaryColor: \"#fff\"\n" ++
        "  flow: { primaryColor: '#fff', nested: { a: 1 } }\n" ++
        "---\n" ++
        "sequenceDiagram\n";
    const result = try run(arena, double_quoted);
    try testing.expectEqualStrings("Quoted: Title", result.title.?);
    try testing.expectEqual(true, result.wrap.?);
    try testing.expectEqual(true, result.show_sequence_numbers.?);
    try testing.expectEqual(false, result.mirror_actors.?);
    try testing.expectEqual(false, result.html_labels.?);
    try testing.expectEqualStrings("sequenceDiagram\n", result.text);
    const single_quoted =
        "---\n" ++
        "title: 'It''s fine'\n" ++
        "config:\n" ++
        "  wrap: true\n" ++
        "---\n" ++
        "flowchart LR\n";
    const single_result = try run(arena, single_quoted);
    try testing.expectEqualStrings("It's fine", single_result.title.?);
    try testing.expectEqual(true, single_result.wrap.?);
    const escaped = "---\ntitle: \"Heart \\u2665 \\\"quoted\\\"\\nline\"\n---\nflowchart LR\n";
    const escaped_result = try run(arena, escaped);
    try testing.expectEqualStrings("Heart \u{2665} \"quoted\"\nline", escaped_result.title.?);
}

test "run handles indented frontmatter fences and bodies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const indented_fence =
        "  ---\n" ++
        "  title: Indented\n" ++
        "  config:\n" ++
        "    wrap: true\n" ++
        "  ---\n" ++
        "flowchart LR\n";
    const first = try run(arena, indented_fence);
    try testing.expectEqualStrings("Indented", first.title.?);
    try testing.expectEqual(true, first.wrap.?);
    try testing.expectEqual(@as(usize, 5), first.frontmatter_line_offset);
    try testing.expectEqualStrings("flowchart LR\n", first.text);
    const tabbed_fence =
        "\t---\n" ++
        "\ttitle: Tabbed\n" ++
        "\t---\n" ++
        "flowchart LR\n";
    const tabbed = try run(arena, tabbed_fence);
    try testing.expectEqualStrings("Tabbed", tabbed.title.?);
    try testing.expectEqualStrings("flowchart LR\n", tabbed.text);
    const indented_body =
        "---\n" ++
        "  config:\n" ++
        "    class:\n" ++
        "      htmlLabels: false\n" ++
        "---\n" ++
        "flowchart LR\n";
    const second = try run(arena, indented_body);
    try testing.expectEqual(false, second.html_labels.?);
    try testing.expect(second.title == null);
}

test "run ignores unknown frontmatter keys and multiline quoted values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const source =
        "---\n" ++
        "    # Frontmatter config, YAML comments\n" ++
        "    title: Ignored if specified in chart\n" ++
        "    displayMode: compact     #gantt specific setting\n" ++
        "    config:\n" ++
        "#        theme: forest\n" ++
        "        themeCSS: \" starts here \\n\n" ++
        "            #item36 { fill: CadetBlue }   \\n\n" ++
        "\n" ++
        "            rect[id^=workaround] { height: 50px; }   \\n\n" ++
        "        \"\n" ++
        "        sequence:\n" ++
        "            wrap: true   # trailing comment\n" ++
        "---\n" ++
        "gantt\n";
    const result = try run(arena_state.allocator(), source);
    try testing.expectEqualStrings("Ignored if specified in chart", result.title.?);
    try testing.expectEqual(true, result.wrap.?);
    try testing.expectEqualStrings("gantt\n", result.text);
}

test "run leaves an unclosed fence for detect to flag" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const source = "---\ntitle: Broken\nflowchart LR\n";
    const result = try run(arena_state.allocator(), source);
    try testing.expectEqualStrings(source, result.text);
    try testing.expectEqualStrings(source, result.with_comments);
    try testing.expectEqual(@as(usize, 0), result.frontmatter_line_offset);
    try testing.expect(result.title == null);
}

test "run combines BOM, CRLF and frontmatter" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const source =
        "\xEF\xBB\xBF---\r\n" ++
        "title: Combo\r\n" ++
        "config:\r\n" ++
        "  wrap: true\r\n" ++
        "---\r\n" ++
        "flowchart LR\r\n" ++
        "A-->B\rC-->D";
    const result = try run(arena_state.allocator(), source);
    try testing.expectEqualStrings("Combo", result.title.?);
    try testing.expectEqual(true, result.wrap.?);
    try testing.expectEqual(@as(usize, 5), result.frontmatter_line_offset);
    try testing.expectEqualStrings("flowchart LR\nA-->B\nC-->D", result.text);
}

test "run lets later directives override frontmatter flags" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const source =
        "---\n" ++
        "config:\n" ++
        "  wrap: true\n" ++
        "  htmlLabels: true\n" ++
        "---\n" ++
        "%%{init: {\"wrap\": false, \"htmlLabels\": false}}%%\n" ++
        "flowchart LR\n";
    const result = try run(arena_state.allocator(), source);
    try testing.expectEqual(false, result.wrap.?);
    try testing.expectEqual(false, result.html_labels.?);
    try testing.expectEqualStrings("flowchart LR\n", result.text);
}

test "run rejects invalid closed frontmatter" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const unclosed_quote = "---\ntitle: \"oops\n---\nflowchart LR\n";
    try testing.expectError(error.InvalidFrontMatter, run(arena, unclosed_quote));
    const broken_mapping = "---\nnot a mapping\n---\nflowchart LR\n";
    try testing.expectError(error.InvalidFrontMatter, run(arena, broken_mapping));
    const nested_scalar = "---\ntitle: bad: mapping\n---\nflowchart LR\n";
    try testing.expectError(error.InvalidFrontMatter, run(arena, nested_scalar));
    const bad_indent = "---\nconfig:\n    wrap: true\n  theme: dark\n---\nflowchart LR\n";
    try testing.expectError(error.InvalidFrontMatter, run(arena, bad_indent));
    const unclosed_flow = "---\ntitle: [a, b\n---\nflowchart LR\n";
    try testing.expectError(error.InvalidFrontMatter, run(arena, unclosed_flow));
    const unclosed_single = "---\ntitle: 'oops\n---\nflowchart LR\n";
    try testing.expectError(error.InvalidFrontMatter, run(arena, unclosed_single));
}

test "run removes directives and applies init and wrap settings in order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source =
        "%%{init: {'htmlLabels': false, 'sequence': " ++
        "{'wrap': true, 'showSequenceNumbers': true, 'mirrorActors': false}}}%%\n" ++
        "%%{initialize: {\"sequence\": {\"wrap\": false}}}%%\n" ++
        "sequenceDiagram\n" ++
        "Alice->>Bob: hi\n";
    const result = try run(arena, source);
    try testing.expectEqualStrings("sequenceDiagram\nAlice->>Bob: hi\n", result.text);
    try testing.expectEqualStrings(
        "\n\nsequenceDiagram\nAlice->>Bob: hi\n",
        result.with_comments,
    );
    try testing.expectEqual(false, result.html_labels.?);
    try testing.expectEqual(false, result.wrap.?);
    try testing.expectEqual(true, result.show_sequence_numbers.?);
    try testing.expectEqual(false, result.mirror_actors.?);
    const wrap_after =
        "%%{init: {\"wrap\": false}}%%\n" ++
        "%%{wrap}%%\n" ++
        "flowchart LR\n";
    const wrap_result = try run(arena, wrap_after);
    try testing.expectEqual(true, wrap_result.wrap.?);
    try testing.expectEqualStrings("flowchart LR\n", wrap_result.text);
}

test "run ignores invalid directive JSON and removes directives globally" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const invalid = "%%{init: {oops}}%%\nflowchart LR\nA-->B\n";
    const invalid_result = try run(arena, invalid);
    try testing.expectEqualStrings("flowchart LR\nA-->B\n", invalid_result.text);
    try testing.expect(invalid_result.wrap == null);
    const mid_line =
        "sequenceDiagram\n" ++
        "Alice->>Bob: hi %%{init: {\"wrap\": true}}%% there\n";
    const mid_result = try run(arena, mid_line);
    try testing.expectEqualStrings(
        "sequenceDiagram\nAlice->>Bob: hi  there\n",
        mid_result.text,
    );
    try testing.expectEqual(true, mid_result.wrap.?);
    const multiline =
        "%%{init: {\n" ++
        "  \"sequence\": {\n" ++
        "    \"wrap\": true\n" ++
        "  }\n" ++
        "}}%%\n" ++
        "sequenceDiagram\n";
    const multi_result = try run(arena, multiline);
    try testing.expectEqualStrings("sequenceDiagram\n", multi_result.text);
    try testing.expectEqual(true, multi_result.wrap.?);
    const unknown = "%%{theme: dark}%%\nflowchart LR\n";
    const unknown_result = try run(arena, unknown);
    try testing.expectEqualStrings("flowchart LR\n", unknown_result.text);
    const unclosed = "%%{ unclosed\nflowchart LR\n";
    const unclosed_result = try run(arena, unclosed);
    try testing.expectEqualStrings(unclosed, unclosed_result.text);
    const only_brace = "%%{\nflowchart LR\n";
    const brace_result = try run(arena, only_brace);
    try testing.expectEqualStrings(only_brace, brace_result.text);
}

test "run removes comment lines and keeps with_comments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = "flowchart LR\n  %% hidden comment\nA-->B\n";
    const result = try run(arena, source);
    try testing.expectEqualStrings("flowchart LR\nA-->B\n", result.text);
    try testing.expectEqualStrings(source, result.with_comments);
    const bare = "flowchart LR\n%%\nA-->B";
    const bare_result = try run(arena, bare);
    try testing.expectEqualStrings(bare, bare_result.text);
    const trailing = "flowchart LR\nA-->B %% trailing\n";
    const trailing_result = try run(arena, trailing);
    try testing.expectEqualStrings(trailing, trailing_result.text);
    const eof_comment = "flowchart LR\n  %% eof";
    const eof_result = try run(arena, eof_comment);
    try testing.expectEqualStrings("flowchart LR\n", eof_result.text);
    const leading = "\n\n  %% c\n  flowchart LR";
    const leading_result = try run(arena, leading);
    try testing.expectEqualStrings("flowchart LR", leading_result.text);
    try testing.expectEqualStrings(leading, leading_result.with_comments);
}

test "run comments, directives and frontmatter combine in order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const source =
        "---\n" ++
        "title: T\n" ++
        "---\n" ++
        "%%{wrap}%%\n" ++
        "%% comment\n" ++
        "flowchart LR\n";
    const result = try run(arena_state.allocator(), source);
    try testing.expectEqualStrings("flowchart LR\n", result.text);
    try testing.expectEqualStrings("\n%% comment\nflowchart LR\n", result.with_comments);
    try testing.expectEqual(true, result.wrap.?);
    try testing.expectEqualStrings("T", result.title.?);
    const html_in_title =
        "---\n" ++
        "title: <span style=\"color:red\">Hi</span>\n" ++
        "---\n" ++
        "flowchart LR\n";
    const html_result = try run(arena_state.allocator(), html_in_title);
    try testing.expectEqualStrings("<span style='color:red'>Hi</span>", html_result.title.?);
}

test "run rejects sources over 50000 bytes" {
    const too_long = try testing.allocator.alloc(u8, 50_001);
    defer testing.allocator.free(too_long);
    @memset(too_long, 'a');
    try testing.expectError(error.SourceTooLong, run(testing.failing_allocator, too_long));
    const at_limit = too_long[0..50_000];
    const result = try run(testing.failing_allocator, at_limit);
    try testing.expectEqual(@as(usize, 50_000), result.text.len);
}
