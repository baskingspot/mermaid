//! Parsers for the two inline configuration syntaxes in sequence diagrams:
//! the YAML-ish participant `@{ ... }` map and the strict JSON object used by
//! `links` and `properties`. Both are byte scanners with no regex engine.
//! Returned slices either borrow the input or live in the caller's arena.

const std = @import("std");
const ascii = std.ascii;
const mem = std.mem;
const Allocator = mem.Allocator;

const model = @import("model.zig");

pub const ConfigError = error{ SyntaxError, OutOfMemory };

pub const ParticipantConfig = struct {
    type_name: ?[]const u8 = null,
    alias: ?[]const u8 = null,
};

/// Parses the content between `@{` and `}`: comma-separated `key: value`
/// entries with double-quoted, single-quoted, or unquoted keys and values.
/// Missing colons, unterminated quotes, and unsupported nested values are
/// syntax errors.
pub fn parseParticipantConfig(arena: Allocator, content: []const u8) ConfigError!ParticipantConfig {
    var info: ParticipantConfig = .{};
    var i: usize = 0;
    if (content.len == 0) return info;
    while (true) {
        skipSpace(content, &i);
        if (i >= content.len) break;
        const key = try readScalar(arena, content, &i);
        skipSpace(content, &i);
        if (i >= content.len or content[i] != ':') return error.SyntaxError;
        i += 1;
        skipSpace(content, &i);
        const value = try readScalar(arena, content, &i);
        if (mem.eql(u8, key, "type")) {
            info.type_name = value;
        } else if (mem.eql(u8, key, "alias")) {
            info.alias = value;
        }
        skipSpace(content, &i);
        if (i >= content.len) break;
        if (content[i] == ',') {
            i += 1;
            continue;
        }
        return error.SyntaxError;
    }
    return info;
}

fn skipSpace(s: []const u8, i: *usize) void {
    while (i.* < s.len and ascii.isWhitespace(s[i.*])) i.* += 1;
}

fn isScalarBreak(c: u8) bool {
    return ascii.isWhitespace(c) or c == ':' or c == ',' or c == '{' or
        c == '}' or c == '[' or c == ']' or c == '"' or c == '\'';
}

fn readScalar(arena: Allocator, s: []const u8, i: *usize) ConfigError![]const u8 {
    if (i.* >= s.len) return error.SyntaxError;
    const c = s[i.*];
    if (c == '"' or c == '\'') return readQuoted(arena, s, i, c);
    const start = i.*;
    while (i.* < s.len and !isScalarBreak(s[i.*])) i.* += 1;
    if (i.* == start) return error.SyntaxError;
    return s[start..i.*];
}

fn readQuoted(arena: Allocator, s: []const u8, i: *usize, quote: u8) ConfigError![]const u8 {
    const start = i.* + 1;
    var j = start;
    var escaped = false;
    while (true) {
        if (j >= s.len) return error.SyntaxError;
        const c = s[j];
        if (c == quote) break;
        if (c == '\n' or c == '\r') return error.SyntaxError;
        if (c == '\\') {
            escaped = true;
            j += 1;
            if (j >= s.len) return error.SyntaxError;
        }
        j += 1;
    }
    const raw = s[start..j];
    i.* = j + 1;
    if (!escaped) return raw;
    return decodeQuotedEscapes(arena, raw);
}

fn decodeQuotedEscapes(arena: Allocator, raw: []const u8) ConfigError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var j: usize = 0;
    while (j < raw.len) {
        const c = raw[j];
        if (c != '\\') {
            try out.append(arena, c);
            j += 1;
            continue;
        }
        j += 1;
        if (j >= raw.len) return error.SyntaxError;
        const esc = raw[j];
        try out.append(arena, switch (esc) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            else => esc,
        });
        j += 1;
    }
    return out.items;
}

pub const MapError = error{ OutOfMemory, InvalidJson };

/// Parses a strict JSON object into ordered key/value entries. Returns null
/// when the text is not a valid JSON object; Mermaid ignores invalid JSON in
/// `links` and `properties`.
pub fn parseJsonMap(arena: Allocator, text: []const u8) error{OutOfMemory}!?[]model.MapEntry {
    var entries: std.ArrayList(model.MapEntry) = .empty;
    var parser: JsonParser = .{ .arena = arena, .text = text, .entries = &entries };
    parser.parseRoot() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidJson => return null,
    };
    return entries.items;
}

const JsonParser = struct {
    arena: Allocator,
    text: []const u8,
    pos: usize = 0,
    entries: *std.ArrayList(model.MapEntry),

    fn parseRoot(self: *JsonParser) MapError!void {
        self.skipWs();
        if (!self.consume('{')) return error.InvalidJson;
        self.skipWs();
        if (self.consume('}')) return self.finish();
        while (true) {
            self.skipWs();
            const key = try self.parseString();
            self.skipWs();
            if (!self.consume(':')) return error.InvalidJson;
            self.skipWs();
            const value = try self.parseValue();
            try self.setEntry(key, value);
            self.skipWs();
            if (self.consume('}')) break;
            if (!self.consume(',')) return error.InvalidJson;
        }
        return self.finish();
    }

    fn finish(self: *JsonParser) MapError!void {
        self.skipWs();
        if (self.pos != self.text.len) return error.InvalidJson;
    }

    fn skipWs(self: *JsonParser) void {
        while (self.pos < self.text.len and ascii.isWhitespace(self.text[self.pos])) self.pos += 1;
    }

    fn consume(self: *JsonParser, expected: u8) bool {
        if (self.pos < self.text.len and self.text[self.pos] == expected) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn setEntry(self: *JsonParser, key: []const u8, value: []const u8) MapError!void {
        for (self.entries.items) |*entry| {
            if (mem.eql(u8, entry.key, key)) {
                entry.value = value;
                return;
            }
        }
        try self.entries.append(self.arena, .{ .key = key, .value = value });
    }

    fn parseString(self: *JsonParser) MapError![]const u8 {
        const scanned = try self.scanString();
        const raw = self.text[scanned.start..scanned.end];
        if (!scanned.escaped) return raw;
        return decodeJsonEscapes(self.arena, raw);
    }

    fn parseValue(self: *JsonParser) MapError![]const u8 {
        if (self.pos >= self.text.len) return error.InvalidJson;
        const c = self.text[self.pos];
        if (c == '"') return self.parseString();
        if (c == '{' or c == '[') {
            const start = self.pos;
            try self.skipBalanced();
            return self.text[start..self.pos];
        }
        const start = self.pos;
        while (self.pos < self.text.len) : (self.pos += 1) {
            const ch = self.text[self.pos];
            if (ascii.isWhitespace(ch) or ch == ',' or ch == '}' or ch == ']') break;
        }
        const token = self.text[start..self.pos];
        if (!isJsonPrimitive(token)) return error.InvalidJson;
        return token;
    }

    const ScannedString = struct { start: usize, end: usize, escaped: bool };

    fn scanString(self: *JsonParser) MapError!ScannedString {
        if (!self.consume('"')) return error.InvalidJson;
        const start = self.pos;
        var j = self.pos;
        var escaped = false;
        while (true) {
            if (j >= self.text.len) return error.InvalidJson;
            const c = self.text[j];
            if (c == '"') break;
            if (c < 0x20) return error.InvalidJson;
            if (c == '\\') {
                escaped = true;
                j += 1;
                if (j >= self.text.len) return error.InvalidJson;
                const esc = self.text[j];
                if (esc == 'u') {
                    if (j + 4 >= self.text.len) return error.InvalidJson;
                    if (!isHex4(self.text[j + 1 .. j + 5])) return error.InvalidJson;
                    j += 5;
                    continue;
                }
                if (!isSimpleEscape(esc)) return error.InvalidJson;
            }
            j += 1;
        }
        self.pos = j + 1;
        return .{ .start = start, .end = j, .escaped = escaped };
    }

    fn skipBalanced(self: *JsonParser) MapError!void {
        var closers: [32]u8 = undefined;
        var depth: usize = 0;
        while (self.pos < self.text.len) {
            const c = self.text[self.pos];
            switch (c) {
                '"' => _ = try self.scanString(),
                '{' => {
                    if (depth >= closers.len) return error.InvalidJson;
                    closers[depth] = '}';
                    depth += 1;
                    self.pos += 1;
                },
                '[' => {
                    if (depth >= closers.len) return error.InvalidJson;
                    closers[depth] = ']';
                    depth += 1;
                    self.pos += 1;
                },
                '}', ']' => {
                    if (depth == 0 or closers[depth - 1] != c) return error.InvalidJson;
                    depth -= 1;
                    self.pos += 1;
                    if (depth == 0) return;
                },
                else => self.pos += 1,
            }
        }
        return error.InvalidJson;
    }
};

fn isSimpleEscape(c: u8) bool {
    return c == '"' or c == '\\' or c == '/' or c == 'b' or c == 'f' or
        c == 'n' or c == 'r' or c == 't';
}

fn isHex4(s: []const u8) bool {
    if (s.len != 4) return false;
    for (s) |c| {
        if (!ascii.isHex(c)) return false;
    }
    return true;
}

fn hex4Value(s: []const u8) u16 {
    var value: u16 = 0;
    for (s) |c| {
        const digit: u16 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => 0,
        };
        value = (value << 4) | digit;
    }
    return value;
}

fn decodeJsonEscapes(arena: Allocator, raw: []const u8) MapError![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var j: usize = 0;
    while (j < raw.len) {
        const c = raw[j];
        if (c != '\\') {
            try out.append(arena, c);
            j += 1;
            continue;
        }
        j += 1;
        const esc = raw[j];
        switch (esc) {
            '"', '\\', '/' => {
                try out.append(arena, esc);
                j += 1;
            },
            'b' => {
                try out.append(arena, 0x08);
                j += 1;
            },
            'f' => {
                try out.append(arena, 0x0c);
                j += 1;
            },
            'n' => {
                try out.append(arena, '\n');
                j += 1;
            },
            'r' => {
                try out.append(arena, '\r');
                j += 1;
            },
            't' => {
                try out.append(arena, '\t');
                j += 1;
            },
            'u' => {
                j = try appendUnicodeEscape(arena, &out, raw, j);
            },
            else => return error.InvalidJson,
        }
    }
    return out.items;
}

fn appendUnicodeEscape(
    arena: Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
    j: usize,
) MapError!usize {
    const high = hex4Value(raw[j + 1 .. j + 5]);
    var codepoint: u21 = high;
    var next = j + 5;
    if (high >= 0xD800 and high <= 0xDBFF) {
        if (next + 6 > raw.len or raw[next] != '\\' or raw[next + 1] != 'u') {
            return error.InvalidJson;
        }
        const low = hex4Value(raw[next + 2 .. next + 6]);
        if (low < 0xDC00 or low > 0xDFFF) return error.InvalidJson;
        codepoint = 0x10000 + ((@as(u21, high - 0xD800) << 10) | @as(u21, low - 0xDC00));
        next += 6;
    } else if (high >= 0xDC00 and high <= 0xDFFF) {
        return error.InvalidJson;
    }
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(codepoint, &buf) catch return error.InvalidJson;
    try out.appendSlice(arena, buf[0..len]);
    return next;
}

fn isJsonPrimitive(token: []const u8) bool {
    if (mem.eql(u8, token, "true") or mem.eql(u8, token, "false") or
        mem.eql(u8, token, "null"))
    {
        return true;
    }
    return isJsonNumber(token);
}

fn isJsonNumber(token: []const u8) bool {
    if (token.len == 0) return false;
    var i: usize = 0;
    if (token[i] == '-') i += 1;
    if (i >= token.len) return false;
    if (token[i] == '0') {
        i += 1;
    } else if (token[i] >= '1' and token[i] <= '9') {
        while (i < token.len and ascii.isDigit(token[i])) i += 1;
    } else {
        return false;
    }
    if (i < token.len and token[i] == '.') {
        i += 1;
        const start = i;
        while (i < token.len and ascii.isDigit(token[i])) i += 1;
        if (i == start) return false;
    }
    if (i < token.len and (token[i] == 'e' or token[i] == 'E')) {
        i += 1;
        if (i < token.len and (token[i] == '+' or token[i] == '-')) i += 1;
        const start = i;
        while (i < token.len and ascii.isDigit(token[i])) i += 1;
        if (i == start) return false;
    }
    return i == token.len;
}
