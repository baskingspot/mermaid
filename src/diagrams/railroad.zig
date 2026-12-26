//! Railroad syntax diagrams: parser, model, and layout.
//!
//! Four Mermaid dialects share one rule and expression model:
//! - `railroad-ebnf-beta`: W3C and ISO EBNF (`=`, `::=`, `|`, `(...)`,
//!   `[...]`, `{...}`, postfix `?`/`*`/`+`, comma concatenation, `-` exception,
//!   `? special ?` sequences, and `(* ... *)` plus `/* ... */` comments).
//! - `railroad-abnf-beta`: RFC 5234 style ABNF (`=`, `/`, `(...)`, `[...]`,
//!   repeat prefixes `*`/`n*`/`*m`/`n*m`/`n`, `%x`/`%d`/`%b` numeric
//!   terminals, and `;` line comments).
//! - `railroad-peg-beta`: PEG (`<-`, `/`, `(...)`, `?`/`*`/`+` suffix,
//!   `&`/`!` predicates, `.` any-character, and `#` comments).
//! - `railroad-beta`: the programmatic constructor dialect (`terminal(...)`,
//!   `nonterminal(...)`, `special(...)`, `sequence(...)`, `choice(...)`,
//!   `optional(...)`, `zeroOrMore(...)`, `oneOrMore(...)`).
//!
//! Every dialect accepts `title`, `accTitle:`, and `accDescr:` statements
//! before the first rule. Rule names are `[A-Za-z_][A-Za-z0-9_-]*` (ABNF
//! excludes the leading underscore). Terminals are quoted and unescape
//! `\n`, `\r`, `\t`, and `\x` as `x`, like Mermaid.
//!
//! The model is arena-owned: node, child-index, and rule slices plus decoded
//! strings live in `arena` or borrow the input text; keep both alive while
//! the model or a scene built from it is used. Layout allocates all item and
//! path storage in `arena` and emits finite geometry inside the view box.
//!
//! Deliberate differences from Mermaid: frontmatter config and theme
//! variables are not read (the caller passes `Options`), HTML entity codes
//! such as `#35;` in terminals stay literal, and wide rules grow the view
//! box instead of folding into wrapped rows.

const std = @import("std");
const ascii = std.ascii;
const mem = std.mem;
const Allocator = mem.Allocator;

const options = @import("../options.zig");
const Options = options.Options;
const scene = @import("../scene.zig");
const svg_mod = @import("../svg.zig");
const text_mod = @import("../text.zig");
const TextMeasurer = text_mod.TextMeasurer;

/// Maximum bracket or constructor nesting accepted by the parsers.
pub const max_nesting: u32 = 128;

pub const Error = error{
    InvalidSyntax,
    InvalidModel,
    NestingTooDeep,
    OutOfMemory,
};

pub const Notation = enum { railroad, ebnf, abnf, peg };

pub const NodeKind = enum {
    terminal,
    nonterminal,
    special,
    sequence,
    choice,
    optional,
    repetition,
};

/// One expression node. `text` holds a terminal value, nonterminal name, or
/// special-sequence text. Children are indices into `Model.nodes`, stored in
/// `Model.children[child_start..][0..child_count]`. Nodes are post-ordered:
/// every child index is smaller than its parent's index.
pub const Node = struct {
    kind: NodeKind,
    text: []const u8 = "",
    min: u32 = 0,
    max: ?u32 = null,
    child_start: u32 = 0,
    child_count: u32 = 0,
};

pub const Rule = struct {
    name: []const u8,
    root: u32,
};

/// Arena-owned railroad model. `title` is the visible title (`title "..."`);
/// `acc_title` and `acc_descr` are the accessibility metadata.
pub const Model = struct {
    notation: Notation = .ebnf,
    title: ?[]const u8 = null,
    acc_title: ?[]const u8 = null,
    acc_descr: ?[]const u8 = null,
    nodes: []const Node = &.{},
    children: []const u32 = &.{},
    rules: []const Rule = &.{},
};

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

const Parser = struct {
    arena: Allocator,
    src: []const u8,
    pos: usize = 0,
    invalid: bool = false,
    notation: Notation = .ebnf,
    nodes: std.ArrayList(Node) = .empty,
    children: std.ArrayList(u32) = .empty,
    rules: std.ArrayList(Rule) = .empty,
    model: Model = .{},

    fn addNode(self: *Parser, node: Node) Error!u32 {
        const index = self.nodes.items.len;
        try self.nodes.append(self.arena, node);
        return @intCast(index);
    }

    fn addTerminal(self: *Parser, value: []const u8) Error!u32 {
        return self.addNode(.{ .kind = .terminal, .text = value });
    }

    fn addWrapper(self: *Parser, kind: NodeKind, child: u32, min: u32, max: ?u32) Error!u32 {
        const start = self.children.items.len;
        try self.children.append(self.arena, child);
        return self.addNode(.{
            .kind = kind,
            .min = min,
            .max = max,
            .child_start = @intCast(start),
            .child_count = 1,
        });
    }

    fn makeSequence(self: *Parser, items: []const u32) Error!u32 {
        if (items.len == 1) return items[0];
        const start = self.children.items.len;
        try self.children.appendSlice(self.arena, items);
        return self.addNode(.{
            .kind = .sequence,
            .child_start = @intCast(start),
            .child_count = @intCast(items.len),
        });
    }

    fn makeChoice(self: *Parser, items: []const u32) Error!u32 {
        if (items.len == 0) return error.InvalidSyntax;
        if (items.len == 1) return items[0];
        const start = self.children.items.len;
        try self.children.appendSlice(self.arena, items);
        return self.addNode(.{
            .kind = .choice,
            .child_start = @intCast(start),
            .child_count = @intCast(items.len),
        });
    }

    fn startsWithAt(self: *const Parser, at: usize, needle: []const u8) bool {
        if (at > self.src.len or needle.len > self.src.len - at) return false;
        return mem.eql(u8, self.src[at .. at + needle.len], needle);
    }

    fn skipToLineEnd(self: *Parser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '\n' or c == '\r') break;
            self.pos += 1;
        }
    }

    fn skipDirective(self: *Parser) void {
        const start = self.pos + 3;
        if (mem.find(u8, self.src[start..], "}%%")) |offset| {
            self.pos = start + offset + 3;
        } else {
            self.invalid = true;
            self.pos = self.src.len;
        }
    }

    fn skipDelimited(self: *Parser, open: []const u8, close: []const u8) void {
        const start = self.pos + open.len;
        if (mem.find(u8, self.src[start..], close)) |offset| {
            self.pos = start + offset + close.len;
        } else {
            self.invalid = true;
            self.pos = self.src.len;
        }
    }

    fn abnfSemicolonTerminator(self: *const Parser) bool {
        const next = self.pos + 1;
        if (next >= self.src.len) return true;
        return self.src[next] == '\n' or self.src[next] == '\r';
    }

    fn skipTrivia(self: *Parser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (isSpaceByte(c)) {
                self.pos += 1;
                continue;
            }
            if (c == '%') {
                if (self.startsWithAt(self.pos, "%%{")) {
                    self.skipDirective();
                    continue;
                }
                if (self.startsWithAt(self.pos, "%%")) {
                    self.skipToLineEnd();
                    continue;
                }
                return;
            }
            if (c == '/') {
                if ((self.notation == .ebnf or self.notation == .railroad) and
                    self.startsWithAt(self.pos, "/*"))
                {
                    self.skipDelimited("/*", "*/");
                    continue;
                }
                return;
            }
            if (c == '(' and self.notation == .ebnf and self.startsWithAt(self.pos, "(*")) {
                self.skipDelimited("(*", "*)");
                continue;
            }
            if (c == '#' and self.notation == .peg) {
                self.skipToLineEnd();
                continue;
            }
            if (c == ';' and self.notation == .abnf and !self.abnfSemicolonTerminator()) {
                self.skipToLineEnd();
                continue;
            }
            return;
        }
    }

    fn takeLineValue(self: *Parser) []const u8 {
        const start = self.pos;
        var i = start;
        while (i < self.src.len) {
            const c = self.src[i];
            if (c == '\n' or c == '\r') break;
            if (c == '%' and i + 1 < self.src.len and self.src[i + 1] == '%') break;
            i += 1;
        }
        self.pos = i;
        return self.src[start..i];
    }

    fn titleAt(self: *const Parser) bool {
        if (!self.startsWithAt(self.pos, "title")) return false;
        const next = self.pos + 5;
        if (next >= self.src.len) return true;
        const c = self.src[next];
        return !(ascii.isAlphanumeric(c) or c == '_' or c == '-');
    }

    fn parseMeta(self: *Parser) Error!bool {
        if (self.titleAt()) {
            self.pos += 5;
            if (self.pos < self.src.len and
                (self.src[self.pos] == ' ' or self.src[self.pos] == '\t'))
            {
                const raw = self.takeLineValue();
                self.model.title = try titleValue(self.arena, raw);
            }
            return true;
        }
        if (self.startsWithAt(self.pos, "accTitle")) {
            var p = self.pos + "accTitle".len;
            while (p < self.src.len and (self.src[p] == ' ' or self.src[p] == '\t')) p += 1;
            if (p < self.src.len and self.src[p] == ':') {
                self.pos = p + 1;
                const value = try collapseBlanks(self.arena, self.takeLineValue());
                self.model.acc_title = if (value.len == 0) null else value;
                return true;
            }
        }
        if (self.startsWithAt(self.pos, "accDescr")) {
            const after = self.pos + "accDescr".len;
            var p = after;
            while (p < self.src.len and (self.src[p] == ' ' or self.src[p] == '\t')) p += 1;
            if (p < self.src.len and self.src[p] == ':') {
                self.pos = p + 1;
                const value = try collapseBlanks(self.arena, self.takeLineValue());
                self.model.acc_descr = if (value.len == 0) null else value;
                return true;
            }
            var q = after;
            while (q < self.src.len and isSpaceByte(self.src[q])) q += 1;
            if (q < self.src.len and self.src[q] == '{') {
                const close = mem.findScalarPos(u8, self.src, q + 1, '}') orelse
                    return error.InvalidSyntax;
                const block = self.src[q + 1 .. close];
                self.model.acc_descr = try normalizeDescrBlock(self.arena, block);
                self.pos = close + 1;
                return true;
            }
        }
        return false;
    }

    fn matchKeyword(self: *Parser) ?Notation {
        const candidates = [_]struct { word: []const u8, notation: Notation }{
            .{ .word = "railroad-ebnf-beta", .notation = .ebnf },
            .{ .word = "railroad-abnf-beta", .notation = .abnf },
            .{ .word = "railroad-peg-beta", .notation = .peg },
            .{ .word = "railroad-beta", .notation = .railroad },
        };
        for (candidates) |candidate| {
            if (self.pos + candidate.word.len > self.src.len) continue;
            const end = self.pos + candidate.word.len;
            if (!ascii.eqlIgnoreCase(self.src[self.pos..end], candidate.word)) continue;
            if (end < self.src.len and !isSpaceByte(self.src[end]) and
                !self.startsWithAt(end, "%%")) continue;
            self.pos = end;
            return candidate.notation;
        }
        return null;
    }

    fn consumeChar(self: *Parser, c: u8) bool {
        self.skipTrivia();
        if (self.pos < self.src.len and self.src[self.pos] == c) {
            self.pos += 1;
            return true;
        }
        return false;
    }

    fn expectChar(self: *Parser, c: u8) Error!void {
        if (!self.consumeChar(c)) return error.InvalidSyntax;
    }

    fn expectLiteral(self: *Parser, literal: []const u8) Error!void {
        self.skipTrivia();
        if (!self.startsWithAt(self.pos, literal)) return error.InvalidSyntax;
        self.pos += literal.len;
    }

    fn parseIdentifier(self: *Parser) Error![]const u8 {
        if (self.pos >= self.src.len) return error.InvalidSyntax;
        const first = self.src[self.pos];
        if (!(ascii.isAlphabetic(first) or first == '_')) return error.InvalidSyntax;
        const start = self.pos;
        self.pos += 1;
        while (self.pos < self.src.len and isIdentifierContinue(self.src[self.pos])) {
            self.pos += 1;
        }
        return self.src[start..self.pos];
    }

    fn parseAbnfName(self: *Parser) Error![]const u8 {
        if (self.pos >= self.src.len or !ascii.isAlphabetic(self.src[self.pos])) {
            return error.InvalidSyntax;
        }
        const start = self.pos;
        self.pos += 1;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (!(ascii.isAlphanumeric(c) or c == '-')) break;
            self.pos += 1;
        }
        return self.src[start..self.pos];
    }

    fn parseRuleName(self: *Parser) Error![]const u8 {
        self.skipTrivia();
        return switch (self.notation) {
            .abnf => self.parseAbnfName(),
            else => self.parseIdentifier(),
        };
    }

    fn parseQuoted(self: *Parser) Error![]const u8 {
        if (self.pos >= self.src.len) return error.InvalidSyntax;
        const quote = self.src[self.pos];
        if (quote != '"' and quote != '\'') return error.InvalidSyntax;
        const start = self.pos + 1;
        var i = start;
        while (i < self.src.len) {
            const c = self.src[i];
            if (c == '\\') {
                if (i + 1 >= self.src.len) return error.InvalidSyntax;
                const next = self.src[i + 1];
                if (next == '\n' or next == '\r') return error.InvalidSyntax;
                i += 2;
                continue;
            }
            if (c == quote) {
                const inner = self.src[start..i];
                self.pos = i + 1;
                return unescapeQuoted(self.arena, inner);
            }
            if (c == '\n' or c == '\r') return error.InvalidSyntax;
            i += 1;
        }
        return error.InvalidSyntax;
    }

    fn parseAbnfString(self: *Parser) Error![]const u8 {
        if (self.pos >= self.src.len or self.src[self.pos] != '"') {
            return error.InvalidSyntax;
        }
        const start = self.pos + 1;
        const close = mem.findScalarPos(u8, self.src, start, '"') orelse
            return error.InvalidSyntax;
        self.pos = close + 1;
        return self.src[start..close];
    }

    fn parseAbnfNumVal(self: *Parser) Error![]const u8 {
        if (self.pos >= self.src.len or self.src[self.pos] != '%') {
            return error.InvalidSyntax;
        }
        const start = self.pos;
        var i = start + 1;
        if (i >= self.src.len) return error.InvalidSyntax;
        const base = self.src[i];
        if (base != 'x' and base != 'X' and base != 'd' and base != 'D' and
            base != 'b' and base != 'B') return error.InvalidSyntax;
        i += 1;
        const digits_start = i;
        while (i < self.src.len and isHexDigit(self.src[i])) i += 1;
        if (i == digits_start) return error.InvalidSyntax;
        while (i + 1 < self.src.len and (self.src[i] == '-' or self.src[i] == '.')) {
            if (!isHexDigit(self.src[i + 1])) break;
            i += 2;
            while (i < self.src.len and isHexDigit(self.src[i])) i += 1;
        }
        self.pos = i;
        return self.src[start..i];
    }

    fn parseRule(self: *Parser) Error!void {
        const name = try self.parseRuleName();
        switch (self.notation) {
            .ebnf => {
                self.skipTrivia();
                if (self.startsWithAt(self.pos, "::=")) {
                    self.pos += 3;
                } else {
                    try self.expectChar('=');
                }
            },
            .abnf, .railroad => try self.expectChar('='),
            .peg => try self.expectLiteral("<-"),
        }
        self.skipTrivia();
        const root = switch (self.notation) {
            .ebnf => try self.parseEbnfChoice(0, 0),
            .abnf => try self.parseAbnfAlternation(0, 0),
            .peg => try self.parsePegChoice(0, 0),
            .railroad => try self.parseIrExpr(0),
        };
        self.skipTrivia();
        if (self.pos >= self.src.len or self.src[self.pos] != ';') {
            return error.InvalidSyntax;
        }
        self.pos += 1;
        try self.rules.append(self.arena, .{ .name = name, .root = root });
    }

    // --- EBNF ---------------------------------------------------------------

    fn ebnfSpecialAt(self: *const Parser, at: usize) bool {
        if (at >= self.src.len or self.src[at] != '?') return false;
        var solid = false;
        var i = at + 1;
        while (i < self.src.len) : (i += 1) {
            const c = self.src[i];
            if (c == '?') return solid;
            if (c == ';') return false;
            if (!isSpaceByte(c)) solid = true;
        }
        return false;
    }

    fn parseEbnfSpecial(self: *Parser) Error![]const u8 {
        if (!self.ebnfSpecialAt(self.pos)) return error.InvalidSyntax;
        const start = self.pos;
        var i = start + 1;
        while (i < self.src.len) : (i += 1) {
            if (self.src[i] == '?') {
                const raw = self.src[start + 1 .. i];
                self.pos = i + 1;
                return mem.trim(u8, raw, " \t\r\n");
            }
            if (self.src[i] == ';') break;
        }
        return error.InvalidSyntax;
    }

    fn parseEbnfChoice(self: *Parser, close: u8, depth: u32) Error!u32 {
        if (depth > max_nesting) return error.NestingTooDeep;
        var alternatives: std.ArrayList(u32) = .empty;
        defer alternatives.deinit(self.arena);
        try alternatives.append(self.arena, try self.parseEbnfSequence(close, depth));
        while (true) {
            self.skipTrivia();
            if (self.pos < self.src.len and self.src[self.pos] == '|') {
                self.pos += 1;
                try alternatives.append(self.arena, try self.parseEbnfSequence(close, depth));
                continue;
            }
            break;
        }
        return self.makeChoice(alternatives.items);
    }

    fn parseEbnfSequence(self: *Parser, close: u8, depth: u32) Error!u32 {
        var items: std.ArrayList(u32) = .empty;
        defer items.deinit(self.arena);
        while (true) {
            self.skipTrivia();
            if (self.pos >= self.src.len) break;
            const c = self.src[self.pos];
            if (c == '|' or c == ';') break;
            if (close != 0 and c == close) break;
            try items.append(self.arena, try self.parseEbnfTerm(depth));
            self.skipTrivia();
            if (self.pos < self.src.len and self.src[self.pos] == ',') self.pos += 1;
        }
        return self.makeSequence(items.items);
    }

    fn parseEbnfTerm(self: *Parser, depth: u32) Error!u32 {
        var result = try self.parseEbnfPrimary(depth);
        while (true) {
            self.skipTrivia();
            if (self.pos >= self.src.len) break;
            const c = self.src[self.pos];
            if (c == '?') {
                if (self.ebnfSpecialAt(self.pos)) break;
                self.pos += 1;
                result = try self.addWrapper(.optional, result, 0, null);
                continue;
            }
            if (c == '*') {
                self.pos += 1;
                result = try self.addWrapper(.repetition, result, 0, null);
                continue;
            }
            if (c == '+') {
                self.pos += 1;
                result = try self.addWrapper(.repetition, result, 1, null);
                continue;
            }
            if (c == '-') {
                self.pos += 1;
                self.skipTrivia();
                const rhs = try self.parseEbnfPrimary(depth);
                const dash = try self.addTerminal("-");
                const parts = [_]u32{ result, dash, rhs };
                result = try self.makeSequence(&parts);
                continue;
            }
            break;
        }
        return result;
    }

    fn parseEbnfPrimary(self: *Parser, depth: u32) Error!u32 {
        self.skipTrivia();
        if (self.pos >= self.src.len) return error.InvalidSyntax;
        const c = self.src[self.pos];
        switch (c) {
            '"', '\'' => return self.addTerminal(try self.parseQuoted()),
            '?' => {
                const text = try self.parseEbnfSpecial();
                return self.addNode(.{ .kind = .special, .text = text });
            },
            '(' => {
                self.pos += 1;
                const inner = try self.parseEbnfChoice(')', depth + 1);
                try self.expectChar(')');
                return inner;
            },
            '[' => {
                self.pos += 1;
                const inner = try self.parseEbnfChoice(']', depth + 1);
                try self.expectChar(']');
                return self.addWrapper(.optional, inner, 0, null);
            },
            '{' => {
                self.pos += 1;
                const inner = try self.parseEbnfChoice('}', depth + 1);
                try self.expectChar('}');
                return self.addWrapper(.repetition, inner, 0, null);
            },
            else => {
                if (ascii.isAlphabetic(c) or c == '_') {
                    const name = try self.parseIdentifier();
                    return self.addNode(.{ .kind = .nonterminal, .text = name });
                }
                return error.InvalidSyntax;
            },
        }
    }

    // --- ABNF ---------------------------------------------------------------

    const Repeat = struct { min: u32, max: ?u32 };

    fn parseAbnfRepeat(self: *Parser) Error!?Repeat {
        if (self.pos >= self.src.len) return null;
        const first = self.src[self.pos];
        if (!(ascii.isDigit(first) or first == '*')) return null;
        var min_value: u32 = 0;
        var has_min = false;
        while (self.pos < self.src.len and ascii.isDigit(self.src[self.pos])) {
            min_value = try appendDigit(min_value, self.src[self.pos]);
            has_min = true;
            self.pos += 1;
        }
        if (self.pos < self.src.len and self.src[self.pos] == '*') {
            self.pos += 1;
            var max_value: u32 = 0;
            var has_max = false;
            while (self.pos < self.src.len and ascii.isDigit(self.src[self.pos])) {
                max_value = try appendDigit(max_value, self.src[self.pos]);
                has_max = true;
                self.pos += 1;
            }
            const repeater: Repeat = .{
                .min = if (has_min) min_value else 0,
                .max = if (has_max) max_value else null,
            };
            if (repeater.max) |mx| {
                if (mx < repeater.min) return error.InvalidSyntax;
            }
            return repeater;
        }
        if (!has_min) return error.InvalidSyntax;
        return .{ .min = min_value, .max = min_value };
    }

    fn parseAbnfAlternation(self: *Parser, close: u8, depth: u32) Error!u32 {
        if (depth > max_nesting) return error.NestingTooDeep;
        var alternatives: std.ArrayList(u32) = .empty;
        defer alternatives.deinit(self.arena);
        try alternatives.append(self.arena, try self.parseAbnfConcatenation(close, depth));
        while (true) {
            self.skipTrivia();
            if (self.pos < self.src.len and self.src[self.pos] == '/') {
                self.pos += 1;
                try alternatives.append(
                    self.arena,
                    try self.parseAbnfConcatenation(close, depth),
                );
                continue;
            }
            break;
        }
        return self.makeChoice(alternatives.items);
    }

    fn parseAbnfConcatenation(self: *Parser, close: u8, depth: u32) Error!u32 {
        var items: std.ArrayList(u32) = .empty;
        defer items.deinit(self.arena);
        while (true) {
            self.skipTrivia();
            if (self.pos >= self.src.len) break;
            const c = self.src[self.pos];
            if (c == '/' or c == ';') break;
            if (close != 0 and c == close) break;
            try items.append(self.arena, try self.parseAbnfElement(depth));
        }
        return self.makeSequence(items.items);
    }

    fn parseAbnfElement(self: *Parser, depth: u32) Error!u32 {
        self.skipTrivia();
        const repeat = try self.parseAbnfRepeat();
        self.skipTrivia();
        const primary = try self.parseAbnfPrimary(depth);
        const repeater = repeat orelse return primary;
        if (repeater.min == 0 and repeater.max != null and repeater.max.? == 1) {
            return self.addWrapper(.optional, primary, 0, null);
        }
        return self.addWrapper(.repetition, primary, repeater.min, repeater.max);
    }

    fn parseAbnfPrimary(self: *Parser, depth: u32) Error!u32 {
        self.skipTrivia();
        if (self.pos >= self.src.len) return error.InvalidSyntax;
        const c = self.src[self.pos];
        if (c == '"') return self.addTerminal(try self.parseAbnfString());
        if (c == '%') return self.addTerminal(try self.parseAbnfNumVal());
        if (c == '(') {
            self.pos += 1;
            const inner = try self.parseAbnfAlternation(')', depth + 1);
            try self.expectChar(')');
            return inner;
        }
        if (c == '[') {
            self.pos += 1;
            const inner = try self.parseAbnfAlternation(']', depth + 1);
            try self.expectChar(']');
            return self.addWrapper(.optional, inner, 0, null);
        }
        if (ascii.isAlphabetic(c)) {
            const name = try self.parseAbnfName();
            return self.addNode(.{ .kind = .nonterminal, .text = name });
        }
        return error.InvalidSyntax;
    }

    // --- PEG ----------------------------------------------------------------

    fn parsePegChoice(self: *Parser, close: u8, depth: u32) Error!u32 {
        if (depth > max_nesting) return error.NestingTooDeep;
        var alternatives: std.ArrayList(u32) = .empty;
        defer alternatives.deinit(self.arena);
        try alternatives.append(self.arena, try self.parsePegSequence(close, depth));
        while (true) {
            self.skipTrivia();
            if (self.pos < self.src.len and self.src[self.pos] == '/') {
                self.pos += 1;
                try alternatives.append(self.arena, try self.parsePegSequence(close, depth));
                continue;
            }
            break;
        }
        return self.makeChoice(alternatives.items);
    }

    fn parsePegSequence(self: *Parser, close: u8, depth: u32) Error!u32 {
        var items: std.ArrayList(u32) = .empty;
        defer items.deinit(self.arena);
        while (true) {
            self.skipTrivia();
            if (self.pos >= self.src.len) break;
            const c = self.src[self.pos];
            if (c == '/' or c == ';') break;
            if (close != 0 and c == close) break;
            try items.append(self.arena, try self.parsePegPrefix(depth));
        }
        return self.makeSequence(items.items);
    }

    fn parsePegPrefix(self: *Parser, depth: u32) Error!u32 {
        self.skipTrivia();
        if (self.pos >= self.src.len) return error.InvalidSyntax;
        var operator: u8 = 0;
        if (self.src[self.pos] == '&' or self.src[self.pos] == '!') {
            operator = self.src[self.pos];
            self.pos += 1;
        }
        const inner = try self.parsePegSuffix(depth);
        if (operator == 0) return inner;
        const label = try self.pegPrefixLabel(inner);
        const text = try self.arena.print("{c}{s}", .{ operator, label });
        return self.addNode(.{ .kind = .special, .text = text });
    }

    fn pegPrefixLabel(self: *Parser, index: u32) Error![]const u8 {
        if (index >= self.nodes.items.len) return error.InvalidSyntax;
        const node = self.nodes.items[index];
        return switch (node.kind) {
            .terminal => self.arena.print("\"{s}\"", .{node.text}),
            .nonterminal => node.text,
            .special => node.text,
            else => "(...)",
        };
    }

    fn parsePegSuffix(self: *Parser, depth: u32) Error!u32 {
        self.skipTrivia();
        var result = try self.parsePegPrimary(depth);
        self.skipTrivia();
        if (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '?') {
                self.pos += 1;
                result = try self.addWrapper(.optional, result, 0, null);
            } else if (c == '*') {
                self.pos += 1;
                result = try self.addWrapper(.repetition, result, 0, null);
            } else if (c == '+') {
                self.pos += 1;
                result = try self.addWrapper(.repetition, result, 1, null);
            }
        }
        return result;
    }

    fn parsePegPrimary(self: *Parser, depth: u32) Error!u32 {
        self.skipTrivia();
        if (self.pos >= self.src.len) return error.InvalidSyntax;
        const c = self.src[self.pos];
        if (c == '"' or c == '\'') return self.addTerminal(try self.parseQuoted());
        if (c == '.') {
            self.pos += 1;
            return self.addNode(.{ .kind = .special, .text = "." });
        }
        if (c == '(') {
            self.pos += 1;
            const inner = try self.parsePegChoice(')', depth + 1);
            try self.expectChar(')');
            return inner;
        }
        if (ascii.isAlphabetic(c) or c == '_') {
            const name = try self.parseIdentifier();
            return self.addNode(.{ .kind = .nonterminal, .text = name });
        }
        return error.InvalidSyntax;
    }

    // --- railroad-beta IR ---------------------------------------------------

    fn parseIrExpr(self: *Parser, depth: u32) Error!u32 {
        if (depth > max_nesting) return error.NestingTooDeep;
        self.skipTrivia();
        const name = try self.parseIdentifier();
        try self.expectChar('(');
        if (mem.eql(u8, name, "terminal") or mem.eql(u8, name, "nonterminal") or
            mem.eql(u8, name, "special"))
        {
            self.skipTrivia();
            const arg = try self.parseQuoted();
            try self.expectChar(')');
            const kind: NodeKind = if (mem.eql(u8, name, "terminal"))
                .terminal
            else if (mem.eql(u8, name, "nonterminal"))
                .nonterminal
            else
                .special;
            return self.addNode(.{ .kind = kind, .text = arg });
        }
        if (mem.eql(u8, name, "optional")) {
            const inner = try self.parseIrExpr(depth + 1);
            try self.expectChar(')');
            return self.addWrapper(.optional, inner, 0, null);
        }
        if (mem.eql(u8, name, "zeroOrMore")) {
            const inner = try self.parseIrExpr(depth + 1);
            try self.expectChar(')');
            return self.addWrapper(.repetition, inner, 0, null);
        }
        if (mem.eql(u8, name, "oneOrMore")) {
            const inner = try self.parseIrExpr(depth + 1);
            try self.expectChar(')');
            return self.addWrapper(.repetition, inner, 1, null);
        }
        if (mem.eql(u8, name, "sequence") or mem.eql(u8, name, "choice")) {
            var items: std.ArrayList(u32) = .empty;
            defer items.deinit(self.arena);
            try items.append(self.arena, try self.parseIrExpr(depth + 1));
            while (true) {
                self.skipTrivia();
                if (self.pos < self.src.len and self.src[self.pos] == ',') {
                    self.pos += 1;
                    try items.append(self.arena, try self.parseIrExpr(depth + 1));
                    continue;
                }
                break;
            }
            try self.expectChar(')');
            if (mem.eql(u8, name, "sequence")) return self.makeSequence(items.items);
            return self.makeChoice(items.items);
        }
        return error.InvalidSyntax;
    }
};

fn isSpaceByte(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

fn isIdentifierContinue(byte: u8) bool {
    return ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
}

fn isHexDigit(byte: u8) bool {
    return ascii.isDigit(byte) or (byte >= 'a' and byte <= 'f') or
        (byte >= 'A' and byte <= 'F');
}

fn appendDigit(value: u32, byte: u8) Error!u32 {
    const digit: u32 = byte - '0';
    if (value > (0xFFFF_FFFF - digit) / 10) return error.InvalidSyntax;
    return value * 10 + digit;
}

/// Trims horizontal blanks and collapses runs of two or more to one space.
fn collapseBlanks(arena: Allocator, raw: []const u8) Error![]const u8 {
    const trimmed = mem.trim(u8, raw, " \t");
    var needs = false;
    var i: usize = 0;
    while (i < trimmed.len) {
        const c = trimmed[i];
        if (c != ' ' and c != '\t') {
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < trimmed.len and (trimmed[j] == ' ' or trimmed[j] == '\t')) j += 1;
        if (j - i > 1) {
            needs = true;
            break;
        }
        i = j;
    }
    if (!needs) return trimmed;
    const out = try arena.alloc(u8, trimmed.len);
    var n: usize = 0;
    i = 0;
    while (i < trimmed.len) {
        const c = trimmed[i];
        if (c != ' ' and c != '\t') {
            out[n] = c;
            n += 1;
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < trimmed.len and (trimmed[j] == ' ' or trimmed[j] == '\t')) j += 1;
        out[n] = if (j - i > 1) ' ' else c;
        n += 1;
        i = j;
    }
    return out[0..n];
}

fn normalizeDescrBlock(arena: Allocator, block: []const u8) Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(arena);
    var lines = mem.splitScalar(u8, block, '\n');
    while (lines.next()) |raw_line| {
        const trimmed = mem.trim(u8, raw_line, " \t\r");
        const line = try collapseBlanks(arena, trimmed);
        if (line.len == 0) continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, line);
    }
    if (out.items.len == 0) return null;
    const descr = try out.toOwnedSlice(arena);
    return descr;
}

fn titleValue(arena: Allocator, raw: []const u8) Error!?[]const u8 {
    const collapsed = try collapseBlanks(arena, raw);
    if (collapsed.len == 0) return null;
    if (collapsed.len >= 2) {
        const quote = collapsed[0];
        if ((quote == '"' or quote == '\'') and collapsed[collapsed.len - 1] == quote) {
            const inner = try unescapeQuoted(arena, collapsed[1 .. collapsed.len - 1]);
            if (inner.len == 0) return null;
            return inner;
        }
    }
    return collapsed;
}

/// Mermaid's railroad unescape: `\n`, `\r`, and `\t` map to control bytes;
/// any other backslash escapes the following character itself.
fn unescapeQuoted(arena: Allocator, inner: []const u8) Error![]const u8 {
    if (mem.findScalar(u8, inner, '\\') == null) return inner;
    const out = try arena.alloc(u8, inner.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < inner.len) {
        const c = inner[i];
        if (c == '\\' and i + 1 < inner.len) {
            i += 1;
            out[n] = switch (inner[i]) {
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => inner[i],
            };
            n += 1;
            i += 1;
            continue;
        }
        out[n] = c;
        n += 1;
        i += 1;
    }
    return out[0..n];
}

pub fn parse(arena: Allocator, text: []const u8) Error!Model {
    var parser: Parser = .{ .arena = arena, .src = text };
    parser.skipTrivia();
    parser.notation = parser.matchKeyword() orelse return error.InvalidSyntax;
    parser.model.notation = parser.notation;
    while (true) {
        parser.skipTrivia();
        if (parser.pos >= parser.src.len) break;
        if (try parser.parseMeta()) continue;
        break;
    }
    while (true) {
        parser.skipTrivia();
        if (parser.pos >= parser.src.len) break;
        try parser.parseRule();
    }
    if (parser.invalid) return error.InvalidSyntax;
    parser.model.rules = try parser.rules.toOwnedSlice(arena);
    parser.model.nodes = try parser.nodes.toOwnedSlice(arena);
    parser.model.children = try parser.children.toOwnedSlice(arena);
    return parser.model;
}

// ---------------------------------------------------------------------------
// Layout
// ---------------------------------------------------------------------------

const Metrics = struct {
    leaf_size: f32,
    head_size: f32,
    padding: f32,
    height: f32,
    gap: f32,
    sep: f32,
    arc: f32,
    count_size: f32,
    arrow: f32,
    lead: f32,
    head_gap: f32,
    rule_gap: f32,
    marker_radius: f32,
    margin: f32,
    stroke_width: f32,
};

fn even(value: f32) f32 {
    return @ceil(value / 2.0) * 2.0;
}

fn metricsFor(opts: Options) Metrics {
    const th = opts.theme;
    const head_size = @max(th.font_size, 1.0);
    const leaf_size = @max(@round(head_size * 0.875), 1.0);
    const line_height = @max(@round(leaf_size * th.label_line_height), 1.0);
    return .{
        .leaf_size = leaf_size,
        .head_size = head_size,
        .padding = 12.0,
        .height = @max(even(line_height + 9.0), 2.0),
        .gap = 16.0,
        .sep = 10.0,
        .arc = 10.0,
        .count_size = 12.0,
        .arrow = 7.0,
        .lead = 12.0,
        .head_gap = 6.0,
        .rule_gap = 18.0,
        .marker_radius = 4.0,
        .margin = @max(th.diagram_padding * 2.0, 16.0),
        .stroke_width = @max(th.stroke_width, 0.0),
    };
}

/// Laid-out element extents relative to its baseline. `width` is the rail
/// span, `up`/`down` the extents above and below the baseline, `reach` the
/// bypass or loop depth, `text` the leaf label or loop count, and
/// `loop_width` the inner loop width when a zero-or-more loop is wrapped in a
/// bypass.
const Box = struct {
    width: f32,
    up: f32,
    down: f32,
    reach: f32 = 0,
    text: []const u8 = "",
    loop_width: f32 = 0,
};

fn visibleText(arena: Allocator, value: []const u8) Error![]const u8 {
    if (value.len == 0) return value;
    var all_spaces = true;
    var has_control = false;
    for (value) |byte| {
        if (byte != ' ') all_spaces = false;
        if (byte == '\n' or byte == '\r' or byte == '\t') has_control = true;
    }
    if (all_spaces) {
        const out = try arena.alloc(u8, value.len * 3);
        for (0..value.len) |index| {
            out[index * 3] = 0xE2;
            out[index * 3 + 1] = 0x90;
            out[index * 3 + 2] = 0xA3;
        }
        return out;
    }
    if (!has_control) return value;
    const out = try arena.alloc(u8, value.len * 2);
    var n: usize = 0;
    for (value) |byte| {
        switch (byte) {
            '\n' => {
                out[n] = '\\';
                out[n + 1] = 'n';
                n += 2;
            },
            '\r' => {
                out[n] = '\\';
                out[n + 1] = 'r';
                n += 2;
            },
            '\t' => {
                out[n] = '\\';
                out[n + 1] = 't';
                n += 2;
            },
            else => {
                out[n] = byte;
                n += 1;
            },
        }
    }
    return out[0..n];
}

fn leafBox(m: Metrics, measurer: TextMeasurer, display: []const u8) Box {
    const natural = measurer.width(display, m.leaf_size, .{}) + 2.0 * m.padding;
    const half = m.height / 2.0;
    return .{
        .width = @max(even(natural), m.height),
        .up = half,
        .down = half,
        .text = display,
    };
}

fn bypassBox(kid: Box, m: Metrics) Box {
    const reach = @max(kid.up + m.sep, 2.0 * m.arc);
    return .{
        .width = kid.width + 4.0 * m.arc,
        .up = reach,
        .down = kid.down,
        .reach = reach,
    };
}

fn childIndices(model: Model, node: Node, limit: usize) Error![]const u32 {
    const start: usize = node.child_start;
    const count: usize = node.child_count;
    if (start > model.children.len or count > model.children.len - start) {
        return error.InvalidModel;
    }
    const kids = model.children[start .. start + count];
    for (kids) |kid| {
        if (kid >= limit) return error.InvalidModel;
    }
    return kids;
}

fn measureSequence(boxes: []const Box, kids: []const u32, m: Metrics) Box {
    if (kids.len == 0) return .{ .width = 0, .up = 0, .down = 0 };
    if (kids.len == 1) return boxes[kids[0]];
    var width: f32 = 0;
    var up: f32 = 0;
    var down: f32 = 0;
    for (kids, 0..) |kid, index| {
        const kid_box = boxes[kid];
        width += kid_box.width;
        if (index + 1 < kids.len) width += m.gap;
        up = @max(up, kid_box.up);
        down = @max(down, kid_box.down);
    }
    return .{ .width = width, .up = up, .down = down };
}

fn measureChoice(boxes: []const Box, kids: []const u32, m: Metrics) Error!Box {
    if (kids.len == 0) return error.InvalidModel;
    var inner: f32 = 0;
    for (kids) |kid| inner = @max(inner, boxes[kid].width);
    var offset: f32 = 0;
    var index: usize = 1;
    while (index < kids.len) : (index += 1) {
        const previous = boxes[kids[index - 1]];
        const current = boxes[kids[index]];
        offset = @max(offset + previous.down + m.sep + current.up, 2.0 * m.arc);
    }
    return .{
        .width = inner + 4.0 * m.arc,
        .up = boxes[kids[0]].up,
        .down = offset + boxes[kids[kids.len - 1]].down,
    };
}

fn repetitionCount(arena: Allocator, min: u32, max: ?u32) Error![]const u8 {
    const upper = max orelse {
        if (min <= 1) return "";
        return arena.print("\u{2265}{d}\u{00D7}", .{min});
    };
    if (min == upper) return arena.print("{d}\u{00D7}", .{min});
    if (min == 0) return arena.print("\u{2264}{d}\u{00D7}", .{upper});
    return arena.print("{d}\u{2013}{d}\u{00D7}", .{ min, upper });
}

fn measureRepetition(
    arena: Allocator,
    node: Node,
    boxes: []const Box,
    kids: []const u32,
    m: Metrics,
    measurer: TextMeasurer,
) Error!Box {
    if (kids.len != 1) return error.InvalidModel;
    const kid = boxes[kids[0]];
    if (node.min == 1 and node.max != null and node.max.? == 1) return kid;
    const label = try repetitionCount(arena, node.min, node.max);
    const label_width: f32 = if (label.len == 0)
        0
    else
        even(measurer.width(label, m.count_size, .{}));
    const reach = @max(kid.down + m.sep, 2.0 * m.arc);
    const extra: f32 = if (label.len == 0) m.arrow / 2.0 + 1.0 else m.count_size + 6.0;
    const loop_width = @max(kid.width, label_width) + 2.0 * m.arc;
    const loop: Box = .{
        .width = loop_width,
        .up = kid.up,
        .down = reach + extra,
        .reach = reach,
        .text = label,
        .loop_width = loop_width,
    };
    if (node.min == 0) {
        var outer = bypassBox(loop, m);
        outer.text = label;
        outer.loop_width = loop_width;
        return outer;
    }
    return loop;
}

fn measureAll(
    arena: Allocator,
    model: Model,
    m: Metrics,
    measurer: TextMeasurer,
) Error![]Box {
    const boxes = try arena.alloc(Box, model.nodes.len);
    for (model.nodes, 0..) |node, index| {
        const kids = try childIndices(model, node, index);
        boxes[index] = switch (node.kind) {
            .terminal => leafBox(m, measurer, try visibleText(arena, node.text)),
            .nonterminal => leafBox(m, measurer, try visibleText(arena, node.text)),
            .special => blk: {
                const shown = try visibleText(arena, node.text);
                const display = try arena.print("? {s} ?", .{shown});
                break :blk leafBox(m, measurer, display);
            },
            .sequence => measureSequence(boxes, kids, m),
            .choice => try measureChoice(boxes, kids, m),
            .optional => blk: {
                if (kids.len != 1) return error.InvalidModel;
                break :blk bypassBox(boxes[kids[0]], m);
            },
            .repetition => try measureRepetition(arena, node, boxes, kids, m, measurer),
        };
    }
    return boxes;
}

const RuleLayout = struct {
    name: []const u8,
    root: u32,
    name_center_y: f32,
    baseline: f32,
    start_center_x: f32,
    line_start: f32,
    content_left: f32,
    content_right: f32,
    line_end: f32,
    end_center_x: f32,
};

const Plan = struct {
    total_w: f32,
    total_h: f32,
    title_center_y: f32 = 0,
    rules: []RuleLayout,
};

fn planLayout(
    arena: Allocator,
    model: Model,
    boxes: []const Box,
    m: Metrics,
    measurer: TextMeasurer,
) Error!Plan {
    const title_width: f32 = if (model.title) |title|
        measurer.width(title, m.head_size, .{ .bold = true })
    else
        0;
    const rule_layouts = try arena.alloc(RuleLayout, model.rules.len);
    var y = m.margin;
    var title_center_y: f32 = 0;
    if (model.title != null) {
        title_center_y = y + m.head_size * 0.75;
        y += m.head_size * 1.5 + 12.0;
    }
    const head_height = @round(m.head_size * 1.5);
    var max_content_w = title_width;
    var last_bottom: f32 = 0;
    for (model.rules, 0..) |rule, index| {
        if (rule.root >= model.nodes.len) return error.InvalidModel;
        const box = boxes[rule.root];
        const name_width = measurer.width(rule.name, m.head_size, .{ .bold = true });
        const name_center_y = y + head_height / 2.0;
        const baseline = y + head_height + m.head_gap + box.up;
        const bottom = baseline + box.down;
        const start_center_x = m.margin + m.marker_radius;
        const line_start = m.margin + 2.0 * m.marker_radius;
        const content_left = line_start + m.lead;
        const content_right = content_left + box.width;
        const line_end = content_right + m.lead;
        const end_center_x = line_end + m.marker_radius;
        const rule_right = end_center_x + m.marker_radius;
        rule_layouts[index] = .{
            .name = rule.name,
            .root = rule.root,
            .name_center_y = name_center_y,
            .baseline = baseline,
            .start_center_x = start_center_x,
            .line_start = line_start,
            .content_left = content_left,
            .content_right = content_right,
            .line_end = line_end,
            .end_center_x = end_center_x,
        };
        max_content_w = @max(max_content_w, name_width);
        max_content_w = @max(max_content_w, rule_right - m.margin);
        last_bottom = bottom;
        y = bottom + m.sep + m.rule_gap;
    }
    if (model.rules.len == 0) {
        const total_w = @ceil(@max(title_width, 120.0)) + 2.0 * m.margin;
        const total_h = if (model.title != null)
            m.margin + m.head_size * 1.5 + m.margin
        else
            2.0 * m.margin + 32.0;
        return .{
            .total_w = total_w,
            .total_h = total_h,
            .title_center_y = title_center_y,
            .rules = rule_layouts,
        };
    }
    return .{
        .total_w = @ceil(@max(max_content_w, 120.0)) + 2.0 * m.margin,
        .total_h = last_bottom + m.margin,
        .title_center_y = title_center_y,
        .rules = rule_layouts,
    };
}

// --- Rail path helpers ------------------------------------------------------

fn addMoveOp(
    arena: Allocator,
    ops: *std.ArrayList(scene.PathOp),
    x: f32,
    y: f32,
) Error!void {
    try ops.append(arena, .{ .move_to = .{ .x = x, .y = y } });
}

fn addLineTo(
    arena: Allocator,
    ops: *std.ArrayList(scene.PathOp),
    x: f32,
    y: f32,
) Error!void {
    try ops.append(arena, .{ .line_to = .{ .x = x, .y = y } });
}

fn addArcOp(
    arena: Allocator,
    ops: *std.ArrayList(scene.PathOp),
    radius: f32,
    sweep: bool,
    to_x: f32,
    to_y: f32,
) Error!void {
    try ops.append(arena, .{ .arc_to = .{
        .rx = radius,
        .ry = radius,
        .x_rotation = 0,
        .large_arc = false,
        .sweep = sweep,
        .to = .{ .x = to_x, .y = to_y },
    } });
}

fn addLineOps(
    arena: Allocator,
    ops: *std.ArrayList(scene.PathOp),
    x1: f32,
    y1: f32,
    x2: f32,
    y2: f32,
) Error!void {
    if (x1 == x2 and y1 == y2) return;
    try addMoveOp(arena, ops, x1, y1);
    try addLineTo(arena, ops, x2, y2);
}

fn drawBypassRail(
    arena: Allocator,
    ops: *std.ArrayList(scene.PathOp),
    x: f32,
    y: f32,
    width: f32,
    reach: f32,
    arc: f32,
) Error!void {
    const right = x + width;
    try addLineOps(arena, ops, x, y, x + 2.0 * arc, y);
    try addLineOps(arena, ops, right - 2.0 * arc, y, right, y);
    try addMoveOp(arena, ops, x, y);
    try addArcOp(arena, ops, arc, false, x + arc, y - arc);
    try addLineTo(arena, ops, x + arc, y - reach + arc);
    try addArcOp(arena, ops, arc, true, x + 2.0 * arc, y - reach);
    try addLineTo(arena, ops, right - 2.0 * arc, y - reach);
    try addArcOp(arena, ops, arc, true, right - arc, y - reach + arc);
    try addLineTo(arena, ops, right - arc, y - arc);
    try addArcOp(arena, ops, arc, false, right, y);
}

fn drawLoopRail(
    arena: Allocator,
    rail_ops: *std.ArrayList(scene.PathOp),
    arrow_ops: *std.ArrayList(scene.PathOp),
    x: f32,
    y: f32,
    width: f32,
    reach: f32,
    kid_width: f32,
    m: Metrics,
) Error!void {
    const arc = m.arc;
    const right = x + width;
    const kx = x + (width - kid_width) / 2.0;
    const loop_y = y + reach;
    const middle = x + width / 2.0;
    try addLineOps(arena, rail_ops, x, y, kx, y);
    try addLineOps(arena, rail_ops, kx + kid_width, y, right, y);
    try addMoveOp(arena, rail_ops, x + arc, y);
    try addArcOp(arena, rail_ops, arc, false, x, y + arc);
    try addLineTo(arena, rail_ops, x, loop_y - arc);
    try addArcOp(arena, rail_ops, arc, false, x + arc, loop_y);
    try addLineTo(arena, rail_ops, right - arc, loop_y);
    try addArcOp(arena, rail_ops, arc, false, right, loop_y - arc);
    try addLineTo(arena, rail_ops, right, y + arc);
    try addArcOp(arena, rail_ops, arc, false, right - arc, y);
    const half = m.arrow / 2.0;
    try arrow_ops.append(arena, .{ .move_to = .{ .x = middle - half, .y = loop_y } });
    try arrow_ops.append(arena, .{ .line_to = .{ .x = middle + half, .y = loop_y - half } });
    try arrow_ops.append(arena, .{ .line_to = .{ .x = middle + half, .y = loop_y + half } });
    try arrow_ops.append(arena, .close);
}

// --- Placement --------------------------------------------------------------

const PlaceFrame = struct { node: u32, x: f32, y: f32 };

const LeafStyle = struct { radius: f32, paint: scene.Paint };

const Placer = struct {
    arena: Allocator,
    opts: Options,
    metrics: Metrics,
    model: Model,
    boxes: []const Box,
    rail_ops: std.ArrayList(scene.PathOp) = .empty,
    arrow_ops: std.ArrayList(scene.PathOp) = .empty,
    node_items: std.ArrayList(scene.Item) = .empty,
    stack: std.ArrayList(PlaceFrame) = .empty,

    fn run(self: *Placer, rule_layout: RuleLayout) Error!void {
        try self.stack.ensureTotalCapacity(self.arena, self.model.nodes.len);
        try self.stack.append(self.arena, .{
            .node = rule_layout.root,
            .x = rule_layout.content_left,
            .y = rule_layout.baseline,
        });
        while (self.stack.pop()) |frame| {
            if (frame.node >= self.model.nodes.len) return error.InvalidModel;
            const node = self.model.nodes[frame.node];
            const box = self.boxes[frame.node];
            const kids = try childIndices(self.model, node, self.model.nodes.len);
            switch (node.kind) {
                .terminal, .nonterminal, .special => try self.appendLeaf(node.kind, box, frame),
                .sequence => try self.placeSequence(kids, frame),
                .choice => try self.placeChoice(kids, frame, box),
                .optional => try self.placeBypass(kids, frame, box),
                .repetition => try self.placeRepetition(node, kids, frame, box),
            }
        }
    }

    fn appendLeaf(self: *Placer, kind: NodeKind, box: Box, frame: PlaceFrame) Error!void {
        const th = self.opts.theme;
        const m = self.metrics;
        const style: LeafStyle = switch (kind) {
            .terminal => .{
                .radius = m.height / 2.0,
                .paint = .{
                    .fill = th.primary_color,
                    .stroke = th.primary_border,
                    .stroke_width = m.stroke_width,
                },
            },
            .nonterminal => .{
                .radius = th.radius,
                .paint = .{
                    .fill = th.secondary_color,
                    .stroke = th.secondary_border,
                    .stroke_width = m.stroke_width,
                },
            },
            else => .{
                .radius = th.radius,
                .paint = .{
                    .fill = th.background,
                    .stroke = th.line_color,
                    .stroke_width = m.stroke_width,
                    .dash = &.{ 4, 3 },
                },
            },
        };
        try self.node_items.append(self.arena, .{ .rect = .{
            .rect = .{
                .x = frame.x,
                .y = frame.y - m.height / 2.0,
                .w = box.width,
                .h = m.height,
            },
            .radius = style.radius,
            .paint = style.paint,
        } });
        if (box.text.len == 0) return;
        try self.node_items.append(self.arena, .{ .text = .{
            .pos = .{ .x = frame.x + box.width / 2.0, .y = frame.y },
            .text = box.text,
            .size = m.leaf_size,
            .anchor = .middle,
            .baseline = .middle,
            .color = th.text_color,
        } });
    }

    fn placeSequence(self: *Placer, kids: []const u32, frame: PlaceFrame) Error!void {
        var kx = frame.x;
        for (kids, 0..) |kid, index| {
            const kid_box = self.boxes[kid];
            try self.stack.append(self.arena, .{ .node = kid, .x = kx, .y = frame.y });
            kx += kid_box.width;
            if (index + 1 < kids.len) {
                try addLineOps(
                    self.arena,
                    &self.rail_ops,
                    kx,
                    frame.y,
                    kx + self.metrics.gap,
                    frame.y,
                );
                kx += self.metrics.gap;
            }
        }
    }

    fn placeChoice(self: *Placer, kids: []const u32, frame: PlaceFrame, box: Box) Error!void {
        if (kids.len == 0) return error.InvalidModel;
        const m = self.metrics;
        const arc = m.arc;
        const right = frame.x + box.width;
        const rail_in = frame.x + arc;
        const rail_out = right - arc;
        const inner = box.width - 4.0 * arc;
        var offset: f32 = 0;
        for (kids, 0..) |kid, index| {
            const kid_box = self.boxes[kid];
            if (index > 0) {
                const previous = self.boxes[kids[index - 1]];
                offset = @max(offset + previous.down + m.sep + kid_box.up, 2.0 * arc);
            }
            const ky = frame.y + offset;
            const kx = frame.x + 2.0 * arc + (inner - kid_box.width) / 2.0;
            if (index == 0) {
                try addLineOps(self.arena, &self.rail_ops, frame.x, frame.y, kx, frame.y);
                try addLineOps(
                    self.arena,
                    &self.rail_ops,
                    kx + kid_box.width,
                    frame.y,
                    right,
                    frame.y,
                );
            } else {
                const last = index + 1 == kids.len;
                try self.choiceBranchRail(
                    frame,
                    ky,
                    kx,
                    kid_box.width,
                    right,
                    rail_in,
                    rail_out,
                    last,
                );
            }
            try self.stack.append(self.arena, .{ .node = kid, .x = kx, .y = ky });
        }
    }

    fn choiceBranchRail(
        self: *Placer,
        frame: PlaceFrame,
        ky: f32,
        kx: f32,
        kw: f32,
        right: f32,
        rail_in: f32,
        rail_out: f32,
        last: bool,
    ) Error!void {
        const arc = self.metrics.arc;
        const arena = self.arena;
        const ops = &self.rail_ops;
        if (last) {
            try addMoveOp(arena, ops, frame.x, frame.y);
            try addArcOp(arena, ops, arc, true, frame.x + arc, frame.y + arc);
            try addLineTo(arena, ops, rail_in, ky - arc);
        } else {
            try addMoveOp(arena, ops, rail_in, ky - arc);
        }
        try addArcOp(arena, ops, arc, false, rail_in + arc, ky);
        if (kx > rail_in + arc) try addLineTo(arena, ops, kx, ky);
        try addMoveOp(arena, ops, kx + kw, ky);
        if (kx + kw < rail_out - arc) try addLineTo(arena, ops, rail_out - arc, ky);
        try addArcOp(arena, ops, arc, false, rail_out, ky - arc);
        if (last) {
            try addLineTo(arena, ops, rail_out, frame.y + arc);
            try addArcOp(arena, ops, arc, true, right, frame.y);
        }
    }

    fn placeBypass(self: *Placer, kids: []const u32, frame: PlaceFrame, box: Box) Error!void {
        if (kids.len != 1) return error.InvalidModel;
        const m = self.metrics;
        try drawBypassRail(
            self.arena,
            &self.rail_ops,
            frame.x,
            frame.y,
            box.width,
            box.reach,
            m.arc,
        );
        try self.stack.append(self.arena, .{
            .node = kids[0],
            .x = frame.x + 2.0 * m.arc,
            .y = frame.y,
        });
    }

    fn placeRepetition(
        self: *Placer,
        node: Node,
        kids: []const u32,
        frame: PlaceFrame,
        box: Box,
    ) Error!void {
        if (kids.len != 1) return error.InvalidModel;
        if (node.min == 1 and node.max != null and node.max.? == 1) {
            try self.stack.append(self.arena, .{ .node = kids[0], .x = frame.x, .y = frame.y });
            return;
        }
        const m = self.metrics;
        const kid = self.boxes[kids[0]];
        const wrapped = node.min == 0;
        const loop_x = if (wrapped) frame.x + 2.0 * m.arc else frame.x;
        const loop_width = if (box.loop_width > 0) box.loop_width else box.width;
        const loop_reach = @max(kid.down + m.sep, 2.0 * m.arc);
        if (wrapped) {
            try drawBypassRail(
                self.arena,
                &self.rail_ops,
                frame.x,
                frame.y,
                box.width,
                box.reach,
                m.arc,
            );
        }
        try drawLoopRail(
            self.arena,
            &self.rail_ops,
            &self.arrow_ops,
            loop_x,
            frame.y,
            loop_width,
            loop_reach,
            kid.width,
            m,
        );
        if (box.text.len > 0) {
            try self.node_items.append(self.arena, .{ .text = .{
                .pos = .{
                    .x = loop_x + loop_width / 2.0,
                    .y = frame.y + loop_reach + 6.0 + m.count_size / 2.0,
                },
                .text = box.text,
                .size = m.count_size,
                .anchor = .middle,
                .baseline = .middle,
                .color = self.opts.theme.text_color,
            } });
        }
        const kx = loop_x + (loop_width - kid.width) / 2.0;
        try self.stack.append(self.arena, .{ .node = kids[0], .x = kx, .y = frame.y });
    }
};

fn appendMarkers(
    arena: Allocator,
    opts: Options,
    rule_layout: RuleLayout,
    m: Metrics,
    items: *std.ArrayList(scene.Item),
) Error!void {
    const radius = m.marker_radius;
    const top = rule_layout.baseline - radius;
    try items.append(arena, .{ .ellipse = .{
        .rect = .{
            .x = rule_layout.start_center_x - radius,
            .y = top,
            .w = 2.0 * radius,
            .h = 2.0 * radius,
        },
        .paint = .{ .fill = opts.theme.line_color },
    } });
    try items.append(arena, .{ .ellipse = .{
        .rect = .{
            .x = rule_layout.end_center_x - radius,
            .y = top,
            .w = 2.0 * radius,
            .h = 2.0 * radius,
        },
        .paint = .{ .fill = opts.theme.line_color },
    } });
}

fn emitRule(
    arena: Allocator,
    model: Model,
    boxes: []const Box,
    rule_layout: RuleLayout,
    m: Metrics,
    opts: Options,
    items: *std.ArrayList(scene.Item),
) Error!void {
    const th = opts.theme;
    var placer: Placer = .{
        .arena = arena,
        .opts = opts,
        .metrics = m,
        .model = model,
        .boxes = boxes,
    };
    try placer.rail_ops.ensureTotalCapacity(arena, 64);
    try placer.node_items.ensureTotalCapacity(arena, 16);
    try addLineOps(
        arena,
        &placer.rail_ops,
        rule_layout.line_start,
        rule_layout.baseline,
        rule_layout.content_left,
        rule_layout.baseline,
    );
    try addLineOps(
        arena,
        &placer.rail_ops,
        rule_layout.content_right,
        rule_layout.baseline,
        rule_layout.line_end,
        rule_layout.baseline,
    );
    try placer.run(rule_layout);
    if (placer.rail_ops.items.len > 0) {
        try items.append(arena, .{ .path = .{
            .ops = try placer.rail_ops.toOwnedSlice(arena),
            .paint = .{ .stroke = th.line_color, .stroke_width = m.stroke_width },
        } });
    }
    if (placer.arrow_ops.items.len > 0) {
        try items.append(arena, .{ .path = .{
            .ops = try placer.arrow_ops.toOwnedSlice(arena),
            .paint = .{ .fill = th.line_color },
        } });
    }
    try appendMarkers(arena, opts, rule_layout, m, items);
    try items.append(arena, .{ .text = .{
        .pos = .{ .x = m.margin, .y = rule_layout.name_center_y },
        .text = rule_layout.name,
        .size = m.head_size,
        .anchor = .start,
        .baseline = .middle,
        .weight = .bold,
        .color = th.text_color,
    } });
    try items.appendSlice(arena, placer.node_items.items);
}

pub fn layout(arena: Allocator, model: Model, opts: Options) Error!scene.Scene {
    const th = opts.theme;
    const m = metricsFor(opts);
    const boxes = try measureAll(arena, model, m, opts.measurer);
    const plan = try planLayout(arena, model, boxes, m, opts.measurer);
    var items: std.ArrayList(scene.Item) = .empty;
    const capacity = model.nodes.len * 2 + model.rules.len * 8 + 8;
    try items.ensureTotalCapacity(arena, capacity);
    if (model.title) |title| {
        try items.append(arena, .{ .text = .{
            .pos = .{ .x = plan.total_w / 2.0, .y = plan.title_center_y },
            .text = title,
            .size = m.head_size,
            .anchor = .middle,
            .baseline = .middle,
            .weight = .bold,
            .color = th.text_color,
        } });
    }
    for (plan.rules) |rule_layout| {
        try emitRule(arena, model, boxes, rule_layout, m, opts, &items);
    }
    return .{
        .view_box = .{ .x = 0, .y = 0, .w = plan.total_w, .h = plan.total_h },
        .items = try items.toOwnedSlice(arena),
        .background = th.background,
        .font_family = th.font_family,
        .title = model.acc_title orelse model.title,
        .desc = model.acc_descr,
    };
}

pub fn renderScene(arena: Allocator, text: []const u8, opts: Options) Error!scene.Scene {
    const model = try parse(arena, text);
    return layout(arena, model, opts);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn renderSvg(arena: Allocator, source: []const u8, opts: Options) ![]const u8 {
    const sc = try renderScene(arena, source, opts);
    var out: std.Io.Writer.Allocating = .init(arena);
    try svg_mod.write(&sc, &out.writer);
    return out.written();
}

fn readDocs(arena: Allocator) ![]const std.json.Value {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "corpus/mermaid-12.1.0/docs/railroad-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
    return parsed.array.items;
}

fn kidsOf(model: Model, index: u32) []const u32 {
    const node = model.nodes[index];
    return model.children[node.child_start..][0..node.child_count];
}

fn expectPointInside(point: scene.Point, box: scene.Rect) !void {
    try std.testing.expect(point.isFinite());
    try std.testing.expect(point.x >= box.x - 0.01);
    try std.testing.expect(point.y >= box.y - 0.01);
    try std.testing.expect(point.x <= box.x + box.w + 0.01);
    try std.testing.expect(point.y <= box.y + box.h + 0.01);
}

fn expectRectInside(rect: scene.Rect, box: scene.Rect) !void {
    try std.testing.expect(rect.isFinite());
    try std.testing.expect(rect.x >= box.x - 0.01);
    try std.testing.expect(rect.y >= box.y - 0.01);
    try std.testing.expect(rect.x + rect.w <= box.x + box.w + 0.01);
    try std.testing.expect(rect.y + rect.h <= box.y + box.h + 0.01);
}

fn expectSceneInside(sc: *const scene.Scene) !void {
    const box = sc.view_box;
    try std.testing.expect(box.isFinite());
    try std.testing.expect(box.w > 0);
    try std.testing.expect(box.h > 0);
    for (sc.items) |item| {
        switch (item) {
            .rect => |rect| try expectRectInside(rect.rect, box),
            .ellipse => |ellipse| try expectRectInside(ellipse.rect, box),
            .path => |path| {
                for (path.ops) |op| switch (op) {
                    .move_to => |pt| try expectPointInside(pt, box),
                    .line_to => |pt| try expectPointInside(pt, box),
                    .quad_to => |quad| {
                        try expectPointInside(quad.ctrl, box);
                        try expectPointInside(quad.to, box);
                    },
                    .cubic_to => |cubic| {
                        try expectPointInside(cubic.c1, box);
                        try expectPointInside(cubic.c2, box);
                        try expectPointInside(cubic.to, box);
                    },
                    .arc_to => |arc| {
                        try std.testing.expect(std.math.isFinite(arc.rx));
                        try std.testing.expect(std.math.isFinite(arc.ry));
                        try std.testing.expect(arc.rx > 0);
                        try std.testing.expect(arc.ry > 0);
                        try expectPointInside(arc.to, box);
                    },
                    .close => {},
                };
            },
            .text => |t| {
                try std.testing.expect(t.pos.isFinite());
                try std.testing.expect(t.size > 0);
                try expectPointInside(t.pos, box);
            },
        }
    }
}

fn expectTextExtentsInside(sc: *const scene.Scene, opts: Options) !void {
    const box = sc.view_box;
    for (sc.items) |item| switch (item) {
        .text => |t| {
            const width = opts.measurer.width(t.text, t.size, .{
                .bold = t.weight == .bold,
            });
            const left = switch (t.anchor) {
                .start => t.pos.x,
                .middle => t.pos.x - width / 2.0,
                .end => t.pos.x - width,
            };
            try std.testing.expect(left >= box.x - 0.01);
            try std.testing.expect(left + width <= box.x + box.w + 0.01);
            try std.testing.expect(t.pos.y - t.size / 2.0 >= box.y - 0.01);
            try std.testing.expect(t.pos.y + t.size / 2.0 <= box.y + box.h + 0.01);
        },
        else => {},
    };
}

fn expectSvgValid(bytes: []const u8) !void {
    try std.testing.expectStringStartsWith(bytes, "<svg ");
    try std.testing.expectStringEndsWith(bytes, "</svg>");
    try std.testing.expect(mem.find(u8, bytes, "viewBox=\"") != null);
    try std.testing.expect(mem.find(u8, bytes, "NaN") == null);
    try std.testing.expect(mem.find(u8, bytes, "Infinity") == null);
    try std.testing.expect(mem.find(u8, bytes, "-0\"") == null);
    try std.testing.expect(mem.find(u8, bytes, "-0 ") == null);
}

test "parse docs examples: EBNF structures" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try readDocs(arena);
    try std.testing.expectEqual(@as(usize, 14), docs.len);

    const digit_model = try parse(arena, docs[0].string);
    try std.testing.expectEqual(Notation.ebnf, digit_model.notation);
    try std.testing.expectEqualStrings("Digit Definition", digit_model.title.?);
    try std.testing.expectEqual(@as(usize, 1), digit_model.rules.len);
    const digit_root = digit_model.rules[0].root;
    const digit_node = digit_model.nodes[digit_root];
    try std.testing.expectEqual(NodeKind.choice, digit_node.kind);
    try std.testing.expectEqual(@as(u32, 10), digit_node.child_count);
    const digit_kids = kidsOf(digit_model, digit_root);
    try std.testing.expectEqualStrings("0", digit_model.nodes[digit_kids[0]].text);
    try std.testing.expectEqualStrings("9", digit_model.nodes[digit_kids[9]].text);

    const greeting = try parse(arena, docs[2].string);
    const greeting_node = greeting.nodes[greeting.rules[0].root];
    try std.testing.expectEqual(NodeKind.sequence, greeting_node.kind);
    try std.testing.expectEqual(@as(u32, 3), greeting_node.child_count);
    const greeting_kids = kidsOf(greeting, greeting.rules[0].root);
    try std.testing.expectEqualStrings("Hello", greeting.nodes[greeting_kids[0]].text);
    try std.testing.expectEqualStrings(" ", greeting.nodes[greeting_kids[1]].text);
    try std.testing.expectEqualStrings("World", greeting.nodes[greeting_kids[2]].text);

    const number = try parse(arena, docs[4].string);
    try std.testing.expectEqual(@as(usize, 3), number.rules.len);
    try std.testing.expectEqualStrings("Optional Sign", number.title.?);
    const number_node = number.nodes[number.rules[1].root];
    try std.testing.expectEqual(NodeKind.sequence, number_node.kind);
    const number_kids = kidsOf(number, number.rules[1].root);
    const optional_node = number.nodes[number_kids[0]];
    try std.testing.expectEqual(NodeKind.optional, optional_node.kind);
    const optional_kid = kidsOf(number, number_kids[0])[0];
    try std.testing.expectEqual(NodeKind.nonterminal, number.nodes[optional_kid].kind);
    try std.testing.expectEqualStrings("sign", number.nodes[optional_kid].text);
    const plus_node = number.nodes[number_kids[1]];
    try std.testing.expectEqual(NodeKind.repetition, plus_node.kind);
    try std.testing.expectEqual(@as(u32, 1), plus_node.min);
    try std.testing.expect(plus_node.max == null);

    const identifier = try parse(arena, docs[5].string);
    const id_kids = kidsOf(identifier, identifier.rules[0].root);
    const star_node = identifier.nodes[id_kids[1]];
    try std.testing.expectEqual(NodeKind.repetition, star_node.kind);
    try std.testing.expectEqual(@as(u32, 0), star_node.min);
    try std.testing.expect(star_node.max == null);
    const star_kid = kidsOf(identifier, id_kids[1])[0];
    try std.testing.expectEqual(NodeKind.choice, identifier.nodes[star_kid].kind);
    try std.testing.expectEqual(@as(u32, 3), identifier.nodes[star_kid].child_count);

    const json_model = try parse(arena, docs[8].string);
    try std.testing.expectEqualStrings("JSON Grammar", json_model.title.?);
    try std.testing.expectEqual(@as(usize, 5), json_model.rules.len);
    try std.testing.expectEqualStrings("json", json_model.rules[0].name);
    try std.testing.expectEqualStrings("element", json_model.rules[1].name);
    try std.testing.expectEqualStrings("member", json_model.rules[4].name);
}

test "parse docs examples: ABNF, PEG, and IR structures" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try readDocs(arena);

    const email = try parse(arena, docs[9].string);
    try std.testing.expectEqual(Notation.abnf, email.notation);
    try std.testing.expectEqualStrings("Email Address", email.title.?);
    try std.testing.expectEqual(@as(usize, 4), email.rules.len);
    const address_node = email.nodes[email.rules[0].root];
    try std.testing.expectEqual(NodeKind.sequence, address_node.kind);
    try std.testing.expectEqual(@as(u32, 3), address_node.child_count);
    const address_kids = kidsOf(email, email.rules[0].root);
    try std.testing.expectEqualStrings("local-part", email.nodes[address_kids[0]].text);
    try std.testing.expectEqualStrings("@", email.nodes[address_kids[1]].text);
    const local = email.nodes[email.rules[1].root];
    try std.testing.expectEqual(NodeKind.repetition, local.kind);
    try std.testing.expectEqual(@as(u32, 1), local.min);
    try std.testing.expect(local.max == null);
    const local_kid = kidsOf(email, email.rules[1].root)[0];
    try std.testing.expectEqual(NodeKind.choice, email.nodes[local_kid].kind);
    try std.testing.expectEqual(@as(u32, 4), email.nodes[local_kid].child_count);

    const phone = try parse(arena, docs[10].string);
    try std.testing.expectEqualStrings("Phone Number", phone.title.?);
    const phone_node = phone.nodes[phone.rules[0].root];
    try std.testing.expectEqual(NodeKind.sequence, phone_node.kind);
    try std.testing.expectEqual(@as(u32, 2), phone_node.child_count);
    const phone_kids = kidsOf(phone, phone.rules[0].root);
    try std.testing.expectEqual(NodeKind.optional, phone.nodes[phone_kids[0]].kind);

    const calc = try parse(arena, docs[11].string);
    try std.testing.expectEqual(Notation.peg, calc.notation);
    try std.testing.expectEqualStrings("Calculator Grammar", calc.title.?);
    try std.testing.expectEqual(@as(usize, 5), calc.rules.len);
    try std.testing.expectEqualStrings("Expression", calc.rules[0].name);
    const expr_kids = kidsOf(calc, calc.rules[0].root);
    const repeat_node = calc.nodes[expr_kids[1]];
    try std.testing.expectEqual(NodeKind.repetition, repeat_node.kind);
    try std.testing.expectEqual(@as(u32, 0), repeat_node.min);
    const repeat_kid = kidsOf(calc, expr_kids[1])[0];
    try std.testing.expectEqual(NodeKind.sequence, calc.nodes[repeat_kid].kind);

    const ident = try parse(arena, docs[12].string);
    try std.testing.expectEqualStrings("Identifiers (keywords excluded)", ident.title.?);
    const ident_kids = kidsOf(ident, ident.rules[0].root);
    const special_node = ident.nodes[ident_kids[0]];
    try std.testing.expectEqual(NodeKind.special, special_node.kind);
    try std.testing.expectEqualStrings("!Keyword", special_node.text);

    const ir = try parse(arena, docs[13].string);
    try std.testing.expectEqual(Notation.railroad, ir.notation);
    try std.testing.expectEqualStrings("Expression Grammar", ir.title.?);
    try std.testing.expectEqual(@as(usize, 5), ir.rules.len);
    const ir_expr = ir.nodes[ir.rules[0].root];
    try std.testing.expectEqual(NodeKind.sequence, ir_expr.kind);
    const ir_kids = kidsOf(ir, ir.rules[0].root);
    try std.testing.expectEqualStrings("term", ir.nodes[ir_kids[0]].text);
    try std.testing.expectEqual(NodeKind.repetition, ir.nodes[ir_kids[1]].kind);
    try std.testing.expectEqual(@as(u32, 0), ir.nodes[ir_kids[1]].min);
    const digit_ir = ir.nodes[ir.rules[4].root];
    try std.testing.expectEqual(NodeKind.choice, digit_ir.kind);
    try std.testing.expectEqual(@as(u32, 10), digit_ir.child_count);
}

test "EBNF spec cases and errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const terminal = try parse(arena, "railroad-ebnf-beta\nrule = \"terminal\" ;");
    try std.testing.expectEqual(NodeKind.terminal, terminal.nodes[terminal.rules[0].root].kind);
    try std.testing.expectEqualStrings("terminal", terminal.nodes[terminal.rules[0].root].text);

    const nonterminal = try parse(arena, "railroad-ebnf-beta\nrule = other_rule ;");
    const nonterminal_node = nonterminal.nodes[nonterminal.rules[0].root];
    try std.testing.expectEqual(NodeKind.nonterminal, nonterminal_node.kind);
    try std.testing.expectEqualStrings("other_rule", nonterminal_node.text);

    const sequence = try parse(arena, "railroad-ebnf-beta\nrule = \"a\" \"b\" \"c\" ;");
    try std.testing.expectEqual(@as(u32, 3), sequence.nodes[sequence.rules[0].root].child_count);

    const choice = try parse(arena, "railroad-ebnf-beta\nrule = \"a\" | \"b\" | \"c\" ;");
    try std.testing.expectEqual(@as(u32, 3), choice.nodes[choice.rules[0].root].child_count);

    const w3c_optional = try parse(arena, "railroad-ebnf-beta\nrule = \"a\"? ;");
    const w3c_optional_node = w3c_optional.nodes[w3c_optional.rules[0].root];
    try std.testing.expectEqual(NodeKind.optional, w3c_optional_node.kind);

    const iso_optional = try parse(arena, "railroad-ebnf-beta\nrule = [ \"a\" ] ;");
    const iso_optional_node = iso_optional.nodes[iso_optional.rules[0].root];
    try std.testing.expectEqual(NodeKind.optional, iso_optional_node.kind);

    const star = try parse(arena, "railroad-ebnf-beta\nrule = \"a\"* ;");
    try std.testing.expectEqual(NodeKind.repetition, star.nodes[star.rules[0].root].kind);
    try std.testing.expectEqual(@as(u32, 0), star.nodes[star.rules[0].root].min);

    const plus = try parse(arena, "railroad-ebnf-beta\nrule = \"a\"+ ;");
    try std.testing.expectEqual(NodeKind.repetition, plus.nodes[plus.rules[0].root].kind);
    try std.testing.expectEqual(@as(u32, 1), plus.nodes[plus.rules[0].root].min);

    const iso_repeat = try parse(arena, "railroad-ebnf-beta\nrule = { \"a\" } ;");
    const iso_repeat_node = iso_repeat.nodes[iso_repeat.rules[0].root];
    try std.testing.expectEqual(NodeKind.repetition, iso_repeat_node.kind);
    try std.testing.expectEqual(@as(u32, 0), iso_repeat.nodes[iso_repeat.rules[0].root].min);

    const special = try parse(arena, "railroad-ebnf-beta\nrule = ? special ? ;");
    try std.testing.expectEqual(NodeKind.special, special.nodes[special.rules[0].root].kind);
    try std.testing.expectEqualStrings("special", special.nodes[special.rules[0].root].text);

    const title = try parse(arena, "railroad-ebnf-beta\ntitle \"Test Grammar\"\nrule = \"a\" ;");
    try std.testing.expectEqualStrings("Test Grammar", title.title.?);

    const defines = try parse(arena, "railroad-ebnf-beta\ndefines ::= \"x\" ;");
    try std.testing.expectEqual(@as(usize, 1), defines.rules.len);

    const comments = try parse(
        arena,
        "railroad-ebnf-beta\n(* iso comment *)\n/* block */\nrule = \"a\" , \"b\" ;",
    );
    try std.testing.expectEqual(NodeKind.sequence, comments.nodes[comments.rules[0].root].kind);
    try std.testing.expectEqual(@as(u32, 2), comments.nodes[comments.rules[0].root].child_count);

    const exception = try parse(arena, "railroad-ebnf-beta\nrule = \"a\" - \"b\" ;");
    try std.testing.expectEqual(NodeKind.sequence, exception.nodes[exception.rules[0].root].kind);
    const exception_kids = kidsOf(exception, exception.rules[0].root);
    try std.testing.expectEqual(@as(usize, 3), exception_kids.len);
    try std.testing.expectEqualStrings("-", exception.nodes[exception_kids[1]].text);

    const acc = try parse(
        arena,
        "railroad-ebnf-beta\naccTitle: Accessible\naccDescr {\n  first line\n  second line\n}\n" ++
            "rule = \"a\" ;",
    );
    try std.testing.expectEqualStrings("Accessible", acc.acc_title.?);
    try std.testing.expectEqualStrings("first line\nsecond line", acc.acc_descr.?);

    try std.testing.expectError(error.InvalidSyntax, parse(arena, "rule = \"a\" ;"));
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-ebnf-beta\nrule = \"a\""),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-ebnf-beta\nrule = \"unterminated ;"),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-ebnf-beta\nrule = ( \"a\" ] ;"),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-ebnf-beta\nrule = \"a\" $ ;"),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-ebnf-beta\nrule = \"a\" ;\n/* unterminated"),
    );

    const preprocessed = try parse(
        arena,
        "%% leading comment\nrailroad-ebnf-beta\n%%{init: {}}%%\n" ++
            "rule = \"a\" ; %% trailing comment\n",
    );
    try std.testing.expectEqual(@as(usize, 1), preprocessed.rules.len);
}

test "ABNF spec cases and errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const string = try parse(arena, "railroad-abnf-beta\nrule = \"hello\" ;");
    try std.testing.expectEqualStrings("hello", string.nodes[string.rules[0].root].text);

    const numval = try parse(arena, "railroad-abnf-beta\nrule = %x41 ;");
    try std.testing.expectEqual(NodeKind.terminal, numval.nodes[numval.rules[0].root].kind);
    try std.testing.expectEqualStrings("%x41", numval.nodes[numval.rules[0].root].text);

    const ref = try parse(arena, "railroad-abnf-beta\nrule = other-rule ;");
    try std.testing.expectEqual(NodeKind.nonterminal, ref.nodes[ref.rules[0].root].kind);
    try std.testing.expectEqualStrings("other-rule", ref.nodes[ref.rules[0].root].text);

    const concat = try parse(arena, "railroad-abnf-beta\nrule = \"a\" \"b\" \"c\" ;");
    try std.testing.expectEqual(@as(u32, 3), concat.nodes[concat.rules[0].root].child_count);

    const alt = try parse(arena, "railroad-abnf-beta\nrule = \"a\" / \"b\" / \"c\" ;");
    try std.testing.expectEqual(NodeKind.choice, alt.nodes[alt.rules[0].root].kind);
    try std.testing.expectEqual(@as(u32, 3), alt.nodes[alt.rules[0].root].child_count);

    const optional = try parse(arena, "railroad-abnf-beta\nrule = [ \"a\" ] ;");
    try std.testing.expectEqual(NodeKind.optional, optional.nodes[optional.rules[0].root].kind);

    const zero_or_more = try parse(arena, "railroad-abnf-beta\nrule = *\"a\" ;");
    const zero_or_more_node = zero_or_more.nodes[zero_or_more.rules[0].root];
    try std.testing.expectEqual(NodeKind.repetition, zero_or_more_node.kind);
    try std.testing.expectEqual(@as(u32, 0), zero_or_more.nodes[zero_or_more.rules[0].root].min);
    try std.testing.expect(zero_or_more.nodes[zero_or_more.rules[0].root].max == null);

    const one_or_more = try parse(arena, "railroad-abnf-beta\nrule = 1*\"a\" ;");
    try std.testing.expectEqual(@as(u32, 1), one_or_more.nodes[one_or_more.rules[0].root].min);
    try std.testing.expect(one_or_more.nodes[one_or_more.rules[0].root].max == null);

    const bounded = try parse(arena, "railroad-abnf-beta\nrule = 2*3\"a\" ;");
    try std.testing.expectEqual(@as(u32, 2), bounded.nodes[bounded.rules[0].root].min);
    try std.testing.expectEqual(@as(u32, 3), bounded.nodes[bounded.rules[0].root].max.?);

    const exact = try parse(arena, "railroad-abnf-beta\nrule = 2\"a\" ;");
    try std.testing.expectEqual(@as(u32, 2), exact.nodes[exact.rules[0].root].min);
    try std.testing.expectEqual(@as(u32, 2), exact.nodes[exact.rules[0].root].max.?);

    const at_most_one = try parse(arena, "railroad-abnf-beta\nrule = 0*1\"a\" ;");
    const at_most_one_node = at_most_one.nodes[at_most_one.rules[0].root];
    try std.testing.expectEqual(NodeKind.optional, at_most_one_node.kind);

    const comment = try parse(
        arena,
        "railroad-abnf-beta\n; leading comment\nrule = \"a\" ;\n; trailing comment\n",
    );
    try std.testing.expectEqual(@as(usize, 1), comment.rules.len);

    const title = try parse(arena, "railroad-abnf-beta\ntitle \"Test Grammar\"\nrule = \"a\" ;");
    try std.testing.expectEqualStrings("Test Grammar", title.title.?);

    const uri = try parse(
        arena,
        "railroad-abnf-beta\ntitle \"URI\"\n" ++
            "URI = scheme \":\" hier-part ;\n" ++
            "scheme = ALPHA *( ALPHA / DIGIT / \"+\" / \"-\" / \".\" ) ;\n" ++
            "hier-part = \"//\" authority path-abempty ;",
    );
    try std.testing.expectEqual(@as(usize, 3), uri.rules.len);
    try std.testing.expectEqualStrings("URI", uri.rules[0].name);
    try std.testing.expectEqualStrings("hier-part", uri.rules[2].name);

    try std.testing.expectError(error.InvalidSyntax, parse(arena, "rule = \"a\" ;"));
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-abnf-beta\nrule = \"a\""),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-abnf-beta\nrule = %x ;"),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-abnf-beta\nrule = 3*2\"a\" ;"),
    );
}

test "PEG spec cases and errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const literal = try parse(arena, "railroad-peg-beta\nrule <- \"hello\" ;");
    try std.testing.expectEqualStrings("hello", literal.nodes[literal.rules[0].root].text);

    const ref = try parse(arena, "railroad-peg-beta\nrule <- other_rule ;");
    try std.testing.expectEqual(NodeKind.nonterminal, ref.nodes[ref.rules[0].root].kind);

    const sequence = try parse(arena, "railroad-peg-beta\nrule <- \"a\" \"b\" \"c\" ;");
    try std.testing.expectEqual(@as(u32, 3), sequence.nodes[sequence.rules[0].root].child_count);

    const choice = try parse(arena, "railroad-peg-beta\nrule <- \"a\" / \"b\" / \"c\" ;");
    try std.testing.expectEqual(NodeKind.choice, choice.nodes[choice.rules[0].root].kind);
    try std.testing.expectEqual(@as(u32, 3), choice.nodes[choice.rules[0].root].child_count);

    const optional = try parse(arena, "railroad-peg-beta\nrule <- \"a\"? ;");
    try std.testing.expectEqual(NodeKind.optional, optional.nodes[optional.rules[0].root].kind);

    const star = try parse(arena, "railroad-peg-beta\nrule <- \"a\"* ;");
    try std.testing.expectEqual(@as(u32, 0), star.nodes[star.rules[0].root].min);

    const plus = try parse(arena, "railroad-peg-beta\nrule <- \"a\"+ ;");
    try std.testing.expectEqual(@as(u32, 1), plus.nodes[plus.rules[0].root].min);

    const any = try parse(arena, "railroad-peg-beta\nrule <- . ;");
    try std.testing.expectEqual(NodeKind.special, any.nodes[any.rules[0].root].kind);
    try std.testing.expectEqualStrings(".", any.nodes[any.rules[0].root].text);

    const lookahead = try parse(arena, "railroad-peg-beta\nrule <- &\"a\" ;");
    try std.testing.expectEqual(NodeKind.special, lookahead.nodes[lookahead.rules[0].root].kind);
    try std.testing.expectEqualStrings("&\"a\"", lookahead.nodes[lookahead.rules[0].root].text);

    const not_predicate = try parse(arena, "railroad-peg-beta\nrule <- !\"a\" ;");
    const not_predicate_node = not_predicate.nodes[not_predicate.rules[0].root];
    try std.testing.expectEqual(NodeKind.special, not_predicate_node.kind);
    try std.testing.expectEqualStrings("!\"a\"", not_predicate_node.text);

    const title = try parse(arena, "railroad-peg-beta\ntitle \"Test Grammar\"\nrule <- \"a\" ;");
    try std.testing.expectEqualStrings("Test Grammar", title.title.?);

    const comments = try parse(
        arena,
        "railroad-peg-beta\n# leading comment\nrule <- \"a\" # trailing comment\n;\n",
    );
    try std.testing.expectEqual(@as(usize, 1), comments.rules.len);

    try std.testing.expectError(error.InvalidSyntax, parse(arena, "rule <- \"a\" ;"));
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-peg-beta\nrule <- \"a\""),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-peg-beta\nrule <- \"a\"** ;"),
    );
}

test "IR spec cases and errors" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const terminal = try parse(arena, "railroad-beta\nrule = terminal(\"hello\") ;");
    try std.testing.expectEqual(NodeKind.terminal, terminal.nodes[terminal.rules[0].root].kind);
    try std.testing.expectEqualStrings("hello", terminal.nodes[terminal.rules[0].root].text);

    const nonterminal = try parse(arena, "railroad-beta\nrule = nonterminal(\"expression\") ;");
    const ir_nonterminal_node = nonterminal.nodes[nonterminal.rules[0].root];
    try std.testing.expectEqual(NodeKind.nonterminal, ir_nonterminal_node.kind);

    const sequence = try parse(
        arena,
        "railroad-beta\nrule = sequence(terminal(\"a\"), terminal(\"b\"), terminal(\"c\")) ;",
    );
    try std.testing.expectEqual(NodeKind.sequence, sequence.nodes[sequence.rules[0].root].kind);
    try std.testing.expectEqual(@as(u32, 3), sequence.nodes[sequence.rules[0].root].child_count);

    const single = try parse(arena, "railroad-beta\nrule = sequence(terminal(\"a\")) ;");
    try std.testing.expectEqual(NodeKind.terminal, single.nodes[single.rules[0].root].kind);

    const choice = try parse(
        arena,
        "railroad-beta\nrule = choice(terminal(\"a\"), terminal(\"b\"), terminal(\"c\")) ;",
    );
    try std.testing.expectEqual(NodeKind.choice, choice.nodes[choice.rules[0].root].kind);

    const single_choice = try parse(arena, "railroad-beta\nrule = choice(terminal(\"a\")) ;");
    const single_choice_node = single_choice.nodes[single_choice.rules[0].root];
    try std.testing.expectEqual(NodeKind.terminal, single_choice_node.kind);

    const optional = try parse(arena, "railroad-beta\nrule = optional(terminal(\"a\")) ;");
    try std.testing.expectEqual(NodeKind.optional, optional.nodes[optional.rules[0].root].kind);

    const zero_or_more = try parse(arena, "railroad-beta\nrule = zeroOrMore(terminal(\"a\")) ;");
    try std.testing.expectEqual(@as(u32, 0), zero_or_more.nodes[zero_or_more.rules[0].root].min);

    const one_or_more = try parse(arena, "railroad-beta\nrule = oneOrMore(terminal(\"a\")) ;");
    try std.testing.expectEqual(@as(u32, 1), one_or_more.nodes[one_or_more.rules[0].root].min);

    const special = try parse(arena, "railroad-beta\nrule = special(\"any character\") ;");
    try std.testing.expectEqual(NodeKind.special, special.nodes[special.rules[0].root].kind);
    try std.testing.expectEqualStrings("any character", special.nodes[special.rules[0].root].text);

    const title = try parse(
        arena,
        "railroad-beta\ntitle \"Test Grammar\"\nrule = terminal(\"a\") ;",
    );
    try std.testing.expectEqualStrings("Test Grammar", title.title.?);

    const multiple = try parse(
        arena,
        "railroad-beta\nrule1 = terminal(\"a\") ;\nrule2 = terminal(\"b\") ;\n" ++
            "rule3 = terminal(\"c\") ;",
    );
    try std.testing.expectEqual(@as(usize, 3), multiple.rules.len);
    try std.testing.expectEqualStrings("rule1", multiple.rules[0].name);
    try std.testing.expectEqualStrings("rule3", multiple.rules[2].name);

    const names = try parse(
        arena,
        "railroad-beta\nmy_rule = terminal(\"a\") ;\nrule123 = terminal(\"b\") ;",
    );
    try std.testing.expectEqualStrings("my_rule", names.rules[0].name);
    try std.testing.expectEqualStrings("rule123", names.rules[1].name);

    const block_comment = try parse(
        arena,
        "railroad-beta\n/* this is a comment */\nrule = terminal(\"a\") ;",
    );
    try std.testing.expectEqualStrings("a", block_comment.nodes[block_comment.rules[0].root].text);

    const escaped = try parse(arena, "railroad-beta\nrule = terminal(\"\\\"\") ;");
    try std.testing.expectEqualStrings("\"", escaped.nodes[escaped.rules[0].root].text);

    const empty = try parse(arena, "railroad-beta\ntitle \"Empty Grammar\"");
    try std.testing.expectEqual(@as(usize, 0), empty.rules.len);
    try std.testing.expectEqualStrings("Empty Grammar", empty.title.?);

    try std.testing.expectError(error.InvalidSyntax, parse(arena, "rule = terminal(\"a\") ;"));
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-beta\nrule = terminal(\"a\")"),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-beta\nrule = terminal(\"unclosed) ;"),
    );
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-beta\nrule = sequence() ;"),
    );
}

fn checkDocsExample(
    arena: Allocator,
    source: []const u8,
    index: usize,
) !void {
    const model = try parse(arena, source);
    const sc = try renderScene(arena, source, .{});
    try expectSceneInside(&sc);
    try expectTextExtentsInside(&sc, .{});
    const svg = try renderSvg(arena, source, .{});
    try expectSvgValid(svg);
    const again = try renderSvg(arena, source, .{});
    try std.testing.expectEqualStrings(svg, again);

    for (model.rules) |rule| {
        const needle = try arena.print(">{s}</text>", .{rule.name});
        if (mem.find(u8, svg, needle) == null) {
            std.debug.print("docs[{d}] missing rule label {s}\n", .{ index, rule.name });
            return error.TestUnexpectedResult;
        }
    }

    switch (index) {
        0 => {
            try std.testing.expect(mem.find(u8, svg, "<title>Digit Definition</title>") != null);
            try std.testing.expect(mem.find(u8, svg, ">Digit Definition</text>") != null);
            try std.testing.expect(mem.find(u8, svg, ">0</text>") != null);
            try std.testing.expect(mem.find(u8, svg, ">9</text>") != null);
        },
        2 => {
            try std.testing.expect(mem.find(u8, svg, ">Hello</text>") != null);
            try std.testing.expect(mem.find(u8, svg, ">World</text>") != null);
            try std.testing.expect(mem.find(u8, svg, "\u{2423}") != null);
        },
        7 => {
            try std.testing.expect(
                mem.find(u8, svg, ">Arithmetic Expression Grammar</text>") != null,
            );
            try std.testing.expect(mem.find(u8, svg, ">expression</text>") != null);
            try std.testing.expect(mem.find(u8, svg, ">factor</text>") != null);
        },
        8 => {
            try std.testing.expect(mem.find(u8, svg, ">JSON Grammar</text>") != null);
            try std.testing.expect(mem.find(u8, svg, ">element</text>") != null);
        },
        9 => {
            try std.testing.expect(mem.find(u8, svg, ">Email Address</text>") != null);
            try std.testing.expect(mem.find(u8, svg, ">local-part</text>") != null);
            try std.testing.expect(mem.find(u8, svg, ">domain</text>") != null);
        },
        10 => {
            try std.testing.expect(mem.find(u8, svg, ">Phone Number</text>") != null);
            try std.testing.expect(mem.find(u8, svg, ">country-code</text>") != null);
        },
        11 => {
            try std.testing.expect(mem.find(u8, svg, ">Calculator Grammar</text>") != null);
            try std.testing.expect(mem.find(u8, svg, ">Expression</text>") != null);
            try std.testing.expect(mem.find(u8, svg, ">Digit</text>") != null);
        },
        12 => {
            try std.testing.expect(
                mem.find(u8, svg, ">Identifiers (keywords excluded)</text>") != null,
            );
            try std.testing.expect(mem.find(u8, svg, "!Keyword") != null);
        },
        13 => {
            try std.testing.expect(mem.find(u8, svg, ">Expression Grammar</text>") != null);
            try std.testing.expect(mem.find(u8, svg, ">expression</text>") != null);
            try std.testing.expect(mem.find(u8, svg, ">number</text>") != null);
        },
        else => {},
    }
}

test "all 14 docs examples render deterministically inside finite bounds" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docs = try readDocs(arena);
    try std.testing.expectEqual(@as(usize, 14), docs.len);
    for (docs, 0..) |doc, index| {
        try checkDocsExample(arena, doc.string, index);
    }
}

test "generated 50-alternative grammar renders deterministically" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("railroad-ebnf-beta\ntitle \"Generated\"\nbig = ");
    for (0..50) |index| {
        if (index > 0) try out.writer.writeAll(" | ");
        try out.writer.print("\"alt{d}\"", .{index});
    }
    try out.writer.writeAll(" ;\nseries = ( \"step\" \";\"? )+ ;\n");
    try out.writer.writeAll("number = sign? digit+ ;\nsign = \"+\" | \"-\" ;\n");
    try out.writer.writeAll("digit = \"0\" | \"1\" | \"2\" | \"3\" | \"4\" ;\n");
    const source = out.written();

    const model = try parse(arena, source);
    try std.testing.expectEqual(@as(usize, 5), model.rules.len);
    const big = model.nodes[model.rules[0].root];
    try std.testing.expectEqual(NodeKind.choice, big.kind);
    try std.testing.expectEqual(@as(u32, 50), big.child_count);
    const big_kids = kidsOf(model, model.rules[0].root);
    try std.testing.expectEqualStrings("alt0", model.nodes[big_kids[0]].text);
    try std.testing.expectEqualStrings("alt49", model.nodes[big_kids[49]].text);

    const sc = try renderScene(arena, source, .{});
    try expectSceneInside(&sc);
    try expectTextExtentsInside(&sc, .{});
    try std.testing.expect(sc.view_box.w > 120);
    try std.testing.expect(sc.view_box.h > 1000);
    const svg = try renderSvg(arena, source, .{});
    try expectSvgValid(svg);
    try std.testing.expect(mem.find(u8, svg, ">alt0</text>") != null);
    try std.testing.expect(mem.find(u8, svg, ">alt25</text>") != null);
    try std.testing.expect(mem.find(u8, svg, ">alt49</text>") != null);
    try std.testing.expect(mem.find(u8, svg, ">series</text>") != null);
    try std.testing.expect(mem.find(u8, svg, ">number</text>") != null);
    const again = try renderSvg(arena, source, .{});
    try std.testing.expectEqualStrings(svg, again);
}

test "empty and title-only grammars render valid scenes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{
        "railroad-ebnf-beta",
        "railroad-ebnf-beta\n",
        "railroad-ebnf-beta\ntitle \"Only Title\"",
        "railroad-beta\ntitle \"Empty Grammar\"",
        "railroad-peg-beta\ntitle \"Empty\"\n",
    }) |source| {
        const sc = try renderScene(arena, source, .{});
        try expectSceneInside(&sc);
        try expectTextExtentsInside(&sc, .{});
        const svg = try renderSvg(arena, source, .{});
        try expectSvgValid(svg);
    }

    const titled = try renderSvg(arena, "railroad-ebnf-beta\ntitle \"Only Title\"", .{});
    try std.testing.expect(mem.find(u8, titled, "<title>Only Title</title>") != null);
    try std.testing.expect(mem.find(u8, titled, ">Only Title</text>") != null);

    const empty_rule = try renderSvg(arena, "railroad-ebnf-beta\nempty = ;", .{});
    try expectSvgValid(empty_rule);
    try std.testing.expect(mem.find(u8, empty_rule, ">empty</text>") != null);

    try std.testing.expectError(error.InvalidSyntax, parse(arena, ""));
    try std.testing.expectError(error.InvalidSyntax, parse(arena, "flowchart TD\nA --> B"));
    try std.testing.expectError(
        error.InvalidSyntax,
        parse(arena, "railroad-betaX\nrule = \"a\" ;"),
    );
}

test "nesting limit and model validation" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var deep: std.Io.Writer.Allocating = .init(arena);
    try deep.writer.writeAll("railroad-ebnf-beta\nrule = ");
    for (0..max_nesting + 2) |_| try deep.writer.writeAll("( ");
    try deep.writer.writeAll("\"a\"");
    for (0..max_nesting + 2) |_| try deep.writer.writeAll(" )");
    try deep.writer.writeAll(" ;");
    try std.testing.expectError(error.NestingTooDeep, parse(arena, deep.written()));

    // Layout rejects a manually built model whose rule root is out of range.
    const bad: Model = .{
        .rules = &.{.{ .name = "bad", .root = 7 }},
    };
    try std.testing.expectError(error.InvalidModel, layout(arena, bad, .{}));

    // A manual model with a child index out of range is rejected too.
    const bad_child: Model = .{
        .nodes = &.{.{
            .kind = .optional,
            .child_start = 0,
            .child_count = 1,
        }},
        .children = &.{5},
        .rules = &.{.{ .name = "bad", .root = 0 }},
    };
    try std.testing.expectError(error.InvalidModel, layout(arena, bad_child, .{}));
}

test "repetition count labels render for bounded and minimum repeats" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source = "railroad-abnf-beta\nrule = 2*3\"a\" / 2\"b\" / 1*2\"c\" / 0*3\"d\" ;";
    const sc = try renderScene(arena, source, .{});
    try expectSceneInside(&sc);
    try expectTextExtentsInside(&sc, .{});
    const svg = try renderSvg(arena, source, .{});
    try expectSvgValid(svg);
    try std.testing.expect(mem.find(u8, svg, "2\u{2013}3\u{00D7}") != null);
    try std.testing.expect(mem.find(u8, svg, "2\u{00D7}") != null);
    try std.testing.expect(mem.find(u8, svg, "1\u{2013}2\u{00D7}") != null);
    try std.testing.expect(mem.find(u8, svg, "\u{2264}3\u{00D7}") != null);

    const many = try parse(arena, "railroad-ebnf-beta\nrule = \"a\"+ /* loop */ ;");
    try std.testing.expectEqual(NodeKind.repetition, many.nodes[many.rules[0].root].kind);
    const many_svg = try renderSvg(arena, "railroad-ebnf-beta\nrule = \"a\"+ ;", .{});
    try expectSvgValid(many_svg);
    try std.testing.expect(mem.find(u8, many_svg, ">a</text>") != null);

    const zero_or_more = try renderSvg(arena, "railroad-ebnf-beta\nrule = \"a\"* ;", .{});
    try expectSvgValid(zero_or_more);
    try std.testing.expect(mem.find(u8, zero_or_more, ">a</text>") != null);
}
