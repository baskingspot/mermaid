//! Sequence diagram parser for Mermaid 12.1.0 syntax.
//!
//! Hand-written byte scanner, linear in the input, with no regex engine and
//! no global state. Every string in the returned `model.Model` either borrows
//! `text` or is arena-owned; see `model.zig` for the lifetime and layout
//! contract.
//!
//! Input is preprocessed text: frontmatter and directives already stripped,
//! comment lines removed or left for this parser, line endings normalized.
//! The parser still tolerates leading whitespace/blank lines, semicolons as
//! newlines, `%%` comment lines/trailing comments at statement boundaries,
//! `#` comments, and keeps entity-like `#word;` codes and `<br>` markup
//! verbatim.
//!
//! Keywords are ASCII case-insensitive, as Mermaid's sequence lexer is
//! (`%options case-insensitive`). The `sequenceDiagram` header itself is
//! matched exactly, matching Mermaid's case-sensitive detector.

const std = @import("std");
const ascii = std.ascii;
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;

const colors = @import("colors.zig");
const config = @import("config.zig");
const model = @import("model.zig");

pub const Error = error{ SyntaxError, OutOfMemory };

/// Optional approximate error location for callers that want context.
pub const Diagnostics = struct {
    line: u32,
    column: u32,
    message: []const u8,
    pub const empty: Diagnostics = .{
        .line = 0,
        .column = 0,
        .message = "",
    };
};

/// Parses preprocessed sequence diagram text. All returned slices borrow
/// `text` or are allocated in `arena`.
pub fn parse(arena: Allocator, text: []const u8) Error!model.Model {
    return parseWithDiagnostics(arena, text, null);
}

/// Same as `parse`, recording the approximate line/column/message of a syntax
/// error when `diagnostics` is non-null.
pub fn parseWithDiagnostics(
    arena: Allocator,
    text: []const u8,
    diagnostics: ?*Diagnostics,
) Error!model.Model {
    if (text.len > std.math.maxInt(u32)) return error.SyntaxError;
    var parser: Parser = .init(arena, text, diagnostics);
    return run(&parser);
}

const max_nesting: u32 = 1024;

const BoxBuilder = struct {
    name: ?[]const u8,
    fill: []const u8,
    wrap: ?bool,
    actor_ids: std.ArrayList(model.ActorId) = .empty,
};

const FrameBuilder = struct {
    kind: model.FrameKind,
    label: []const u8,
    wrap: ?bool,
    color: ?[]const u8,
    body: std.ArrayList(model.Stmt) = .empty,
};

const ParsedText = struct {
    text: []const u8,
    wrap: ?bool,
};

const PendingKind = enum { created, destroyed };

const PendingEvent = struct {
    actor: model.ActorId,
    kind: PendingKind,
};

const DeclHead = struct {
    id: []const u8,
    cfg: config.ParticipantConfig,
    alias: ?ParsedText,
};

const AccKind = enum { title, descr };
const MenuKind = enum { link, links, properties, details };

const ArrowToken = struct {
    arrow: model.Arrow,
    len: u32,
};

const Scanner = struct {
    arena: Allocator,
    text: []const u8,
    len: u32,
    pos: u32 = 0,
    diag: ?*Diagnostics,

    actors: std.ArrayList(model.Actor) = .empty,
    actor_lookup: std.StringHashMapUnmanaged(model.ActorId) = .empty,
    actor_links: std.ArrayList(std.ArrayList(model.Link)) = .empty,
    actor_properties: std.ArrayList(std.ArrayList(model.MapEntry)) = .empty,
    actor_active: std.ArrayList(u32) = .empty,
    boxes: std.ArrayList(BoxBuilder) = .empty,
    current_box: ?u32 = null,
    frames: std.ArrayList(FrameBuilder) = .empty,
    root: std.ArrayList(model.Stmt) = .empty,
    flow_index: u32 = 0,
    stmt_ordinal: u32 = 0,
    cur_ord: u32 = 0,
    pending: ?PendingEvent = null,
    created_actors: std.ArrayList(model.ActorPosition) = .empty,
    destroyed_actors: std.ArrayList(model.ActorPosition) = .empty,
    autonumber: model.Autonumber = .empty,
    title: ?[]const u8 = null,
    acc_title: ?[]const u8 = null,
    acc_descr: ?[]const u8 = null,

    fn init(arena: Allocator, text: []const u8, diag: ?*Diagnostics) Scanner {
        return .{
            .arena = arena,
            .text = text,
            .len = @intCast(text.len),
            .diag = diag,
        };
    }
};

const Parser = Scanner;

fn isHspace(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn isAliasSpace(c: u8) bool {
    return isHspace(c) or c == '\n' or c == '\r';
}

fn isWordByte(c: u8) bool {
    return ascii.isAlphanumeric(c) or c == '_';
}

fn trimWhitespace(s: []const u8) []const u8 {
    var start: usize = 0;
    var end: usize = s.len;
    while (start < end and ascii.isWhitespace(s[start])) start += 1;
    while (end > start and ascii.isWhitespace(s[end - 1])) end -= 1;
    return s[start..end];
}

fn startsWithExact(text: []const u8, pos: u32, needle: []const u8) bool {
    if (text.len < needle.len) return false;
    if (@as(usize, pos) + needle.len > text.len) return false;
    return mem.eql(u8, text[pos .. pos + @as(u32, @intCast(needle.len))], needle);
}

fn startsWithCi(text: []const u8, pos: u32, needle: []const u8) bool {
    if (@as(usize, pos) + needle.len > text.len) return false;
    for (needle, 0..) |wc, offset| {
        const c = text[@as(usize, pos) + offset];
        if (ascii.toLower(c) != ascii.toLower(wc)) return false;
    }
    return true;
}

fn matchWord(text: []const u8, pos: u32, word: []const u8) ?u32 {
    if (!startsWithCi(text, pos, word)) return null;
    const end: u32 = pos + @as(u32, @intCast(word.len));
    if (end < text.len and isWordByte(text[end])) return null;
    return end;
}

fn isMenuStart(c: u8) bool {
    if (ascii.isWhitespace(c)) return false;
    return mem.findScalar(u8, "/\\+()<>:\n,;-", c) == null;
}

fn matchMenu(text: []const u8, pos: u32, lit: []const u8) ?u32 {
    if (!startsWithCi(text, pos, lit)) return null;
    const end: u32 = pos + @as(u32, @intCast(lit.len));
    if (end >= text.len) return null;
    const sep = text[end];
    if (sep != ' ' and sep != '\t') return null;
    var q = end;
    while (q < text.len and (text[q] == ' ' or text[q] == '\t')) q += 1;
    if (q >= text.len) return null;
    if (!isMenuStart(text[q])) return null;
    return end;
}

fn byteAt(text: []const u8, pos: u32) u8 {
    return if (pos < text.len) text[pos] else 0;
}

fn arrowAt(text: []const u8, pos: u32) ?ArrowToken {
    if (pos >= text.len) return null;
    const c = text[pos];
    if (c == '<') return bidirArrowAt(text, pos);
    if (c == '-') return dashArrowAt(text, pos);
    if (c == '/' or c == '\\') return reverseArrowAt(text, pos, c);
    return null;
}

fn bidirArrowAt(text: []const u8, pos: u32) ?ArrowToken {
    if (startsWithExact(text, pos, "<<-->>")) {
        return .{ .arrow = .bidir_dotted, .len = 6 };
    }
    if (startsWithExact(text, pos, "<<->>")) {
        return .{ .arrow = .bidir_solid, .len = 5 };
    }
    return null;
}

fn dashArrowAt(text: []const u8, pos: u32) ?ArrowToken {
    const c1 = byteAt(text, pos + 1);
    const c2 = byteAt(text, pos + 2);
    const c3 = byteAt(text, pos + 3);
    if (c1 == '-') {
        if (c2 == '>') {
            return if (c3 == '>')
                .{ .arrow = .dotted, .len = 4 }
            else
                .{ .arrow = .dotted_open, .len = 3 };
        }
        return switch (c2) {
            'x', 'X' => .{ .arrow = .dotted_cross, .len = 3 },
            ')' => .{ .arrow = .dotted_point, .len = 3 },
            '|' => dottedBarArrow(c3),
            '\\' => if (c3 == '\\') .{ .arrow = .stick_top_dotted, .len = 4 } else null,
            '/' => if (c3 == '/') .{ .arrow = .stick_bottom_dotted, .len = 4 } else null,
            else => null,
        };
    }
    if (c1 == '>') {
        return if (c2 == '>')
            .{ .arrow = .solid, .len = 3 }
        else
            .{ .arrow = .solid_open, .len = 2 };
    }
    return switch (c1) {
        'x', 'X' => .{ .arrow = .solid_cross, .len = 2 },
        ')' => .{ .arrow = .solid_point, .len = 2 },
        '|' => solidBarArrow(c2),
        '\\' => if (c2 == '\\') .{ .arrow = .stick_top, .len = 3 } else null,
        '/' => if (c2 == '/') .{ .arrow = .stick_bottom, .len = 3 } else null,
        else => null,
    };
}

fn solidBarArrow(c2: u8) ?ArrowToken {
    if (c2 == '\\') return .{ .arrow = .solid_top, .len = 3 };
    if (c2 == '/') return .{ .arrow = .solid_bottom, .len = 3 };
    return null;
}

fn dottedBarArrow(c3: u8) ?ArrowToken {
    if (c3 == '\\') return .{ .arrow = .solid_top_dotted, .len = 4 };
    if (c3 == '/') return .{ .arrow = .solid_bottom_dotted, .len = 4 };
    return null;
}

fn reverseArrowAt(text: []const u8, pos: u32, c: u8) ?ArrowToken {
    const c1 = byteAt(text, pos + 1);
    const c2 = byteAt(text, pos + 2);
    const c3 = byteAt(text, pos + 3);
    if (c2 != '-') return null;
    const dotted = c3 == '-';
    const len: u32 = if (dotted) 4 else 3;
    const top = c == '/';
    if (c1 == '|') {
        if (top) {
            return if (dotted)
                .{ .arrow = .solid_top_reverse_dotted, .len = len }
            else
                .{ .arrow = .solid_top_reverse, .len = len };
        }
        return if (dotted)
            .{ .arrow = .solid_bottom_reverse_dotted, .len = len }
        else
            .{ .arrow = .solid_bottom_reverse, .len = len };
    }
    if (c1 == c) {
        if (top) {
            return if (dotted)
                .{ .arrow = .stick_top_reverse_dotted, .len = len }
            else
                .{ .arrow = .stick_top_reverse, .len = len };
        }
        return if (dotted)
            .{ .arrow = .stick_bottom_reverse_dotted, .len = len }
        else
            .{ .arrow = .stick_bottom_reverse, .len = len };
    }
    return null;
}

fn entityEnd(text: []const u8, pos: u32) ?u32 {
    if (pos >= text.len or text[pos] != '#') return null;
    var q = pos + 1;
    while (q < text.len and isWordByte(text[q])) q += 1;
    if (q == pos + 1) return null;
    if (q >= text.len or text[q] != ';') return null;
    return q + 1;
}

fn scanRestLineEnd(text: []const u8, start: u32) u32 {
    var q = start;
    while (q < text.len) {
        const c = text[q];
        if (c == '\n' or c == '\r' or c == ';') break;
        if (c == '#') {
            if (entityEnd(text, q)) |end| {
                q = end;
                continue;
            }
            break;
        }
        q += 1;
    }
    return q;
}

const WrapMatch = struct {
    consumed: usize,
    wrap: bool,
};

fn detectWrapPrefix(s: []const u8) ?WrapMatch {
    var i: usize = 0;
    if (s.len > 0 and s[0] == ':') i = 1;
    if (mem.startsWith(u8, s[i..], "nowrap:")) {
        return .{ .consumed = i + 7, .wrap = false };
    }
    if (mem.startsWith(u8, s[i..], "wrap:")) {
        return .{ .consumed = i + 5, .wrap = true };
    }
    return null;
}

fn parseMessageText(span: []const u8) ParsedText {
    var s = trimWhitespace(span);
    if (detectWrapPrefix(s)) |match| {
        s = trimWhitespace(s[match.consumed..]);
        return .{ .text = s, .wrap = match.wrap };
    }
    return .{ .text = s, .wrap = null };
}

fn isSimpleIdByte(c: u8) bool {
    if (ascii.isWhitespace(c)) return false;
    return mem.findScalar(u8, "<>:,;@#", c) == null;
}

fn isWholeIdForbidden(c: u8) bool {
    return mem.findScalar(u8, "<>:,;@#", c) != null;
}

fn isActorStop(c: u8) bool {
    return c == '\n' or c == '\r' or c == ';' or c == '#' or c == ':' or
        c == ',' or c == '<' or c == '>' or c == '+' or c == '(' or c == ')' or
        c == '/' or c == '\\';
}

fn isTsTokenTerminator(c: u8) bool {
    return c == '\n' or c == '\r' or c == ';' or c == '#';
}

fn normalizeAccDescr(arena: Allocator, span: []const u8) Error![]const u8 {
    const trimmed = trimWhitespace(span);
    var needs_rewrite = false;
    var i: usize = 0;
    while (i + 1 < trimmed.len) : (i += 1) {
        if (trimmed[i] == '\n' and ascii.isWhitespace(trimmed[i + 1])) {
            needs_rewrite = true;
            break;
        }
    }
    if (!needs_rewrite) return trimmed;
    var out: std.ArrayList(u8) = .empty;
    i = 0;
    while (i < trimmed.len) {
        const c = trimmed[i];
        try out.append(arena, c);
        i += 1;
        if (c == '\n') {
            while (i < trimmed.len and ascii.isWhitespace(trimmed[i])) i += 1;
        }
    }
    return out.items;
}

fn messageFlowEntries(
    central: model.CentralConnection,
    activate: bool,
    deactivate: bool,
) u32 {
    if (central == .dual) return 3;
    if (central != .none) return 2;
    if (activate or deactivate) return 2;
    return 1;
}

fn emptyMapEntries() []const model.MapEntry {
    return &.{};
}

fn matchKeywordAt(self: *Parser, word: []const u8) ?u32 {
    return matchWord(self.text, self.pos, word);
}

fn matchMenuAt(self: *Parser, lit: []const u8) ?u32 {
    return matchMenu(self.text, self.pos, lit);
}

fn startsWith(self: *Parser, needle: []const u8) bool {
    return startsWithExact(self.text, self.pos, needle);
}

fn skipHspace(self: *Parser) void {
    while (self.pos < self.len and isHspace(self.text[self.pos])) self.pos += 1;
}

fn skipToLineEnd(self: *Parser) void {
    while (self.pos < self.len and self.text[self.pos] != '\n' and
        self.text[self.pos] != '\r')
    {
        self.pos += 1;
    }
}

fn skipTrivia(self: *Parser) void {
    while (true) {
        skipHspace(self);
        if (self.pos >= self.len) return;
        const c = self.text[self.pos];
        if (c == '\n' or c == '\r' or c == ';') {
            self.pos += 1;
            continue;
        }
        if (c == '#') {
            skipToLineEnd(self);
            continue;
        }
        if (c == '%' and self.pos + 1 < self.len and self.text[self.pos + 1] == '%') {
            skipToLineEnd(self);
            continue;
        }
        return;
    }
}

fn finishStatement(self: *Parser) Error!void {
    skipHspace(self);
    if (self.pos >= self.len) return;
    const c = self.text[self.pos];
    if (isTsTokenTerminator(c)) {
        if (c == '#') {
            skipToLineEnd(self);
        } else {
            self.pos += 1;
        }
        return;
    }
    if (c == '%' and self.pos + 1 < self.len and self.text[self.pos + 1] == '%') {
        skipToLineEnd(self);
        return;
    }
    return fail(self, "unexpected trailing text");
}

fn fail(self: *Parser, message: []const u8) Error {
    if (self.diag) |diag| {
        var line: u32 = 1;
        var column: u32 = 1;
        var i: u32 = 0;
        while (i < self.pos and i < self.len) : (i += 1) {
            if (self.text[i] == '\n') {
                line += 1;
                column = 1;
            } else {
                column += 1;
            }
        }
        diag.* = .{ .line = line, .column = column, .message = message };
    }
    return error.SyntaxError;
}

fn beginStmt(self: *Parser) void {
    self.cur_ord = self.stmt_ordinal;
    self.stmt_ordinal += 1;
}

fn appendStmt(self: *Parser, stmt: model.Stmt) Error!void {
    if (self.frames.items.len > 0) {
        const frame = &self.frames.items[self.frames.items.len - 1];
        try frame.body.append(self.arena, stmt);
    } else {
        try self.root.append(self.arena, stmt);
    }
}

fn internActor(self: *Parser, id: []const u8) Error!model.ActorId {
    if (self.actor_lookup.get(id)) |index| return index;
    const index: model.ActorId = @intCast(self.actors.items.len);
    try self.actors.append(self.arena, .{
        .id = id,
        .label = id,
        .kind = .participant,
        .explicit = false,
        .declared_at = self.cur_ord,
        .box = null,
        .wrap = null,
        .links = &.{},
        .properties = &.{},
        .details = null,
        .created = false,
        .destroyed = false,
    });
    try self.actor_links.append(self.arena, .empty);
    try self.actor_properties.append(self.arena, .empty);
    try self.actor_active.append(self.arena, 0);
    try self.actor_lookup.put(self.arena, id, index);
    return index;
}

fn run(self: *Parser) Error!model.Model {
    if (self.len >= 3 and self.text[0] == 0xEF and self.text[1] == 0xBB and
        self.text[2] == 0xBF)
    {
        self.pos = 3;
    }
    skipTrivia(self);
    if (!matchHeader(self)) return fail(self, "expected exact 'sequenceDiagram' header");
    while (true) {
        skipTrivia(self);
        if (self.pos >= self.len) break;
        const before = self.pos;
        if (self.current_box != null) {
            try parseBoxStatement(self);
        } else {
            try parseStatement(self);
        }
        if (self.pos == before) return fail(self, "parser made no progress");
    }
    return finishModel(self);
}

fn matchHeader(self: *Parser) bool {
    const header = "sequenceDiagram";
    if (!startsWithExact(self.text, self.pos, header)) return false;
    self.pos += @intCast(header.len);
    return true;
}

fn finishModel(self: *Parser) Error!model.Model {
    if (self.current_box != null) return fail(self, "unclosed box");
    if (self.frames.items.len > 0) return fail(self, "unclosed frame");
    if (self.pending) |pending| {
        return switch (pending.kind) {
            .created => fail(self, "created participant must be followed by a message"),
            .destroyed => fail(self, "destroyed participant must be followed by a message"),
        };
    }
    for (self.actors.items, 0..) |*actor, i| {
        actor.links = self.actor_links.items[i].items;
        actor.properties = self.actor_properties.items[i].items;
    }
    var boxes_out: std.ArrayList(model.Box) = .empty;
    for (self.boxes.items) |*builder| {
        try boxes_out.append(self.arena, .{
            .name = builder.name,
            .fill = builder.fill,
            .wrap = builder.wrap,
            .actor_ids = builder.actor_ids.items,
        });
    }
    return .{
        .actors = self.actors.items,
        .boxes = boxes_out.items,
        .stmts = self.root.items,
        .title = self.title,
        .acc_title = self.acc_title,
        .acc_descr = self.acc_descr,
        .autonumber = self.autonumber,
        .created_actors = self.created_actors.items,
        .destroyed_actors = self.destroyed_actors.items,
        .actor_lookup = self.actor_lookup,
    };
}

fn parseStatement(self: *Parser) Error!void {
    const first = ascii.toLower(self.text[self.pos]);
    switch (first) {
        'a' => try dispatchA(self),
        'b' => try dispatchB(self),
        'c' => try dispatchC(self),
        'd' => try dispatchD(self),
        'e' => try dispatchE(self),
        'l' => try dispatchL(self),
        'n' => try dispatchN(self),
        'o' => try dispatchO(self),
        'p' => try dispatchP(self),
        'r' => try dispatchR(self),
        't' => try dispatchT(self),
        else => try parseMessage(self),
    }
}

fn dispatchA(self: *Parser) Error!void {
    if (matchKeywordAt(self, "actor")) |end| {
        self.pos = end;
        return parseParticipantDecl(self, false, .actor);
    }
    if (matchKeywordAt(self, "alt")) |end| {
        self.pos = end;
        return parseFrameOpen(self, .alt);
    }
    if (matchKeywordAt(self, "and")) |end| {
        self.pos = end;
        return parseDivider(self, .@"and");
    }
    if (matchKeywordAt(self, "activate")) |end| {
        self.pos = end;
        return parseActivate(self);
    }
    if (matchKeywordAt(self, "autonumber")) |end| {
        self.pos = end;
        return parseAutonumber(self);
    }
    if (matchAccTitle(self)) |end| {
        self.pos = end;
        return parseAccLine(self, .title);
    }
    if (matchAccDescr(self)) |matched| {
        self.pos = matched.end;
        if (matched.brace) return parseAccDescrBrace(self);
        return parseAccLine(self, .descr);
    }
    return parseMessage(self);
}

const AccDescrMatch = struct { end: u32, brace: bool };

fn matchAccTitle(self: *Parser) ?u32 {
    const end = matchKeywordAt(self, "acctitle") orelse return null;
    if (!followedByColon(self, end)) return null;
    return end;
}

fn matchAccDescr(self: *Parser) ?AccDescrMatch {
    const end = matchKeywordAt(self, "accdescr") orelse return null;
    if (followedByColon(self, end)) return .{ .end = end, .brace = false };
    if (followedByBrace(self, end)) return .{ .end = end, .brace = true };
    return null;
}

fn followedByColon(self: *Parser, end: u32) bool {
    var q = end;
    while (q < self.len and isHspace(self.text[q])) q += 1;
    return q < self.len and self.text[q] == ':';
}

fn followedByBrace(self: *Parser, end: u32) bool {
    var q = end;
    while (q < self.len and isHspace(self.text[q])) q += 1;
    return q < self.len and self.text[q] == '{';
}

fn dispatchB(self: *Parser) Error!void {
    if (matchKeywordAt(self, "box")) |end| {
        self.pos = end;
        return parseBoxOpen(self);
    }
    if (matchKeywordAt(self, "break")) |end| {
        self.pos = end;
        return parseFrameOpen(self, .@"break");
    }
    return parseMessage(self);
}

fn dispatchC(self: *Parser) Error!void {
    if (matchKeywordAt(self, "create")) |end| {
        self.pos = end;
        return parseCreate(self);
    }
    if (matchKeywordAt(self, "critical")) |end| {
        self.pos = end;
        return parseFrameOpen(self, .critical);
    }
    return parseMessage(self);
}

fn dispatchD(self: *Parser) Error!void {
    if (matchKeywordAt(self, "destroy")) |end| {
        self.pos = end;
        return parseDestroy(self);
    }
    if (matchKeywordAt(self, "deactivate")) |end| {
        self.pos = end;
        return parseDeactivate(self);
    }
    if (matchMenuAt(self, "details")) |end| {
        self.pos = end;
        return parseMenuStmt(self, .details);
    }
    return parseMessage(self);
}

fn dispatchE(self: *Parser) Error!void {
    if (matchKeywordAt(self, "else")) |end| {
        self.pos = end;
        return parseDivider(self, .@"else");
    }
    if (matchKeywordAt(self, "end")) |end| {
        self.pos = end;
        return parseEnd(self);
    }
    return parseMessage(self);
}

fn dispatchL(self: *Parser) Error!void {
    if (matchKeywordAt(self, "loop")) |end| {
        self.pos = end;
        return parseFrameOpen(self, .loop);
    }
    if (matchMenuAt(self, "links")) |end| {
        self.pos = end;
        return parseMenuStmt(self, .links);
    }
    if (matchMenuAt(self, "link")) |end| {
        self.pos = end;
        return parseMenuStmt(self, .link);
    }
    return parseMessage(self);
}

fn dispatchN(self: *Parser) Error!void {
    if (matchKeywordAt(self, "note")) |end| {
        self.pos = end;
        return parseNote(self);
    }
    return parseMessage(self);
}

fn dispatchO(self: *Parser) Error!void {
    if (matchKeywordAt(self, "opt")) |end| {
        self.pos = end;
        return parseFrameOpen(self, .opt);
    }
    if (matchKeywordAt(self, "option")) |end| {
        self.pos = end;
        return parseDivider(self, .option);
    }
    return parseMessage(self);
}

fn dispatchP(self: *Parser) Error!void {
    if (matchKeywordAt(self, "participant")) |end| {
        self.pos = end;
        return parseParticipantDecl(self, false, .participant);
    }
    if (matchKeywordAt(self, "par_over")) |end| {
        self.pos = end;
        return parseFrameOpen(self, .par_over);
    }
    if (matchKeywordAt(self, "par")) |end| {
        self.pos = end;
        return parseFrameOpen(self, .par);
    }
    if (matchMenuAt(self, "properties")) |end| {
        self.pos = end;
        return parseMenuStmt(self, .properties);
    }
    return parseMessage(self);
}

fn dispatchR(self: *Parser) Error!void {
    if (matchKeywordAt(self, "rect")) |end| {
        self.pos = end;
        return parseFrameOpen(self, .rect);
    }
    return parseMessage(self);
}

fn dispatchT(self: *Parser) Error!void {
    if (matchKeywordAt(self, "title")) |end| {
        if (end < self.len) {
            const c = self.text[end];
            if (c == ':' or isHspace(c) or c == '\n' or c == '\r') {
                self.pos = end;
                return parseTitle(self);
            }
        }
    }
    return parseMessage(self);
}

fn parseBoxStatement(self: *Parser) Error!void {
    if (matchKeywordAt(self, "end")) |end| {
        self.pos = end;
        return parseEnd(self);
    }
    if (matchKeywordAt(self, "participant")) |end| {
        self.pos = end;
        return parseParticipantDecl(self, false, .participant);
    }
    if (matchKeywordAt(self, "actor")) |end| {
        self.pos = end;
        return parseParticipantDecl(self, false, .actor);
    }
    if (matchKeywordAt(self, "destroy")) |end| {
        self.pos = end;
        return parseDestroy(self);
    }
    return fail(self, "box may only contain participant, actor, or destroy");
}

fn parseBoxOpen(self: *Parser) Error!void {
    skipHspace(self);
    const end = scanRestLineEnd(self.text, self.pos);
    const line = trimWhitespace(self.text[self.pos..end]);
    self.pos = end;
    try finishStatement(self);
    const parts = colors.parseBoxParts(line);
    const parsed_title = parseMessageText(parts.title);
    const name: ?[]const u8 = if (parsed_title.text.len > 0) parsed_title.text else null;
    const index: u32 = @intCast(self.boxes.items.len);
    try self.boxes.append(self.arena, .{
        .name = name,
        .fill = parts.fill,
        .wrap = parsed_title.wrap,
        .actor_ids = .empty,
    });
    self.current_box = index;
}

fn parseActorToken(self: *Parser) Error![]const u8 {
    skipHspace(self);
    if (self.pos >= self.len) return fail(self, "expected actor name");
    const start = self.pos;
    if (self.text[start] == '-') return fail(self, "invalid actor name");
    while (self.pos < self.len) {
        const c = self.text[self.pos];
        if (isActorStop(c)) break;
        if (c == '-' and arrowAt(self.text, self.pos) != null) break;
        self.pos += 1;
    }
    const token = trimWhitespace(self.text[start..self.pos]);
    if (token.len == 0) return fail(self, "expected actor name");
    return token;
}

fn parseDecimalNumber(self: *Parser) Error!model.Number {
    if (self.pos >= self.len) return fail(self, "expected number");
    const first = self.text[self.pos];
    if (!ascii.isDigit(first) and first != '.') return fail(self, "expected number");
    var p = self.pos;
    var whole: u64 = 0;
    var whole_digits: u32 = 0;
    while (p < self.len and ascii.isDigit(self.text[p])) : (p += 1) {
        const digit: u64 = self.text[p] - '0';
        if (whole > (std.math.maxInt(u64) - digit) / 10) return fail(self, "number too large");
        whole = whole * 10 + digit;
        whole_digits += 1;
    }
    var frac_digits: u32 = 0;
    var frac: u64 = 0;
    if (p < self.len and self.text[p] == '.') {
        p += 1;
        const frac_start = p;
        while (p < self.len and ascii.isDigit(self.text[p])) : (p += 1) {
            const digit: u64 = self.text[p] - '0';
            if (frac_digits < 2) frac = frac * 10 + digit;
            frac_digits += 1;
        }
        if (p == frac_start or frac_digits > 2) {
            return fail(self, "numbers support at most two decimal places");
        }
    }
    if (whole_digits == 0 and frac_digits == 0) return fail(self, "expected number");
    if (p < self.len) {
        const c = self.text[p];
        if (!(isHspace(c) or isTsTokenTerminator(c))) {
            return fail(self, "number must be followed by whitespace");
        }
    }
    const frac_hundredths: u64 = switch (frac_digits) {
        0 => 0,
        1 => frac * 10,
        else => frac,
    };
    if (whole > (std.math.maxInt(u64) - frac_hundredths) / 100) {
        return fail(self, "number too large");
    }
    self.pos = p;
    return .{ .hundredths = whole * 100 + frac_hundredths };
}

fn normalizeOptional(s: ?[]const u8) ?[]const u8 {
    if (s) |value| {
        if (value.len > 0) return value;
    }
    return null;
}

fn parseDeclHead(self: *Parser) Error!DeclHead {
    skipHspace(self);
    const id_start = self.pos;
    while (self.pos < self.len and isSimpleIdByte(self.text[self.pos])) self.pos += 1;
    if (self.pos == id_start) return fail(self, "expected participant id");
    const simple_end = self.pos;
    const simple_id = self.text[id_start..simple_end];
    const after_id = self.pos;
    skipHspace(self);
    const ws_end = self.pos;
    if (ws_end < self.len and self.text[ws_end] == '@' and
        ws_end + 1 < self.len and self.text[ws_end + 1] == '{')
    {
        return parseDeclConfig(self, simple_id, ws_end);
    }
    if (ws_end > after_id) {
        if (startsWithCi(self.text, ws_end, "as")) {
            return parseDeclAlias(self, simple_id, ws_end);
        }
    }
    if (ws_end < self.len and
        (isTsTokenTerminator(self.text[ws_end]) or self.text[ws_end] == '%'))
    {
        self.pos = ws_end;
        return .{ .id = simple_id, .cfg = .{}, .alias = null };
    }
    // A participant id may contain spaces when the whole line is the id.
    var p = id_start;
    while (p < self.len and !isTsTokenTerminator(self.text[p])) : (p += 1) {
        if (isWholeIdForbidden(self.text[p])) {
            return fail(self, "invalid character in participant id");
        }
    }
    const whole = trimWhitespace(self.text[id_start..p]);
    if (whole.len == 0) return fail(self, "expected participant id");
    self.pos = p;
    return .{ .id = whole, .cfg = .{}, .alias = null };
}

fn parseDeclConfig(
    self: *Parser,
    simple_id: []const u8,
    config_at: u32,
) Error!DeclHead {
    const open_brace = config_at + 1;
    const content_start = open_brace + 1;
    const close_index = mem.findScalarPos(u8, self.text, content_start, '}') orelse
        return fail(self, "unterminated participant config");
    const content = self.text[content_start..@as(u32, @intCast(close_index))];
    const parsed = config.parseParticipantConfig(self.arena, content) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return fail(self, "invalid participant config"),
    };
    self.pos = @intCast(close_index + 1);
    const after_brace = self.pos;
    skipHspace(self);
    const had_hspace = self.pos > after_brace;
    var alias: ?ParsedText = null;
    if (had_hspace) {
        if (matchKeywordAt(self, "as")) |end| {
            if (end < self.len and isAliasSpace(self.text[end])) {
                self.pos = end;
                skipHspace(self);
                const line_end = scanRestLineEnd(self.text, self.pos);
                alias = parseMessageText(self.text[self.pos..line_end]);
                self.pos = line_end;
            } else {
                return fail(self, "expected whitespace after 'as'");
            }
        }
    }
    return .{ .id = simple_id, .cfg = parsed, .alias = alias };
}

fn parseDeclAlias(
    self: *Parser,
    simple_id: []const u8,
    as_start: u32,
) Error!DeclHead {
    const after_as = as_start + 2;
    if (!(after_as < self.len and isAliasSpace(self.text[after_as]))) {
        return fail(self, "expected whitespace after 'as'");
    }
    self.pos = after_as;
    skipHspace(self);
    const line_end = scanRestLineEnd(self.text, self.pos);
    const alias = parseMessageText(self.text[self.pos..line_end]);
    self.pos = line_end;
    return .{ .id = simple_id, .cfg = .{}, .alias = alias };
}

fn parseParticipantDecl(
    self: *Parser,
    create: bool,
    draw: model.ActorKind,
) Error!void {
    beginStmt(self);
    const head = try parseDeclHead(self);
    try finishStatement(self);
    const type_name = head.cfg.type_name;
    const inline_alias = normalizeOptional(head.cfg.alias);
    var label: ?[]const u8 = null;
    var wrap_override: ?bool = null;
    if (head.alias) |alias| {
        if (alias.text.len > 0) {
            label = alias.text;
            wrap_override = alias.wrap;
        }
    }
    if (label == null) label = inline_alias;
    const kind: model.ActorKind = if (type_name) |value|
        model.ActorKind.fromConfigName(value)
    else
        draw;
    if (create) {
        if (self.pending != null) {
            return fail(self, "previous create/destroy not followed by a message");
        }
        if (self.actor_lookup.contains(head.id)) {
            return fail(self, "cannot create a participant id that already exists");
        }
    }
    const actor_id = try internActor(self, head.id);
    if (create) {
        try applyCreate(self, actor_id, kind, label, wrap_override);
    } else {
        try applyDeclaration(self, actor_id, kind, label, wrap_override, type_name != null);
    }
    try appendStmt(self, .{ .participant = .{
        .actor = actor_id,
        .kind = kind,
        .label = label,
        .create = create,
    } });
}

fn applyCreate(
    self: *Parser,
    actor_id: model.ActorId,
    kind: model.ActorKind,
    label: ?[]const u8,
    wrap_override: ?bool,
) Error!void {
    const actor = &self.actors.items[actor_id];
    actor.created = true;
    actor.explicit = true;
    actor.kind = kind;
    if (label) |text| {
        actor.label = text;
        actor.wrap = wrap_override;
    }
    try self.created_actors.append(self.arena, .{
        .actor = actor_id,
        .position = self.flow_index,
    });
    self.pending = .{ .actor = actor_id, .kind = .created };
}

fn applyDeclaration(
    self: *Parser,
    actor_id: model.ActorId,
    kind: model.ActorKind,
    label: ?[]const u8,
    wrap_override: ?bool,
    has_type: bool,
) Error!void {
    const actor = &self.actors.items[actor_id];
    const was_explicit = actor.explicit;
    if (self.current_box) |box_index| {
        try assignBox(self, actor, actor_id, box_index);
    }
    if (!was_explicit or has_type) actor.kind = kind;
    if (label) |text| {
        actor.label = text;
        actor.wrap = wrap_override;
    }
    actor.explicit = true;
}

fn assignBox(
    self: *Parser,
    actor: *model.Actor,
    actor_id: model.ActorId,
    box_index: u32,
) Error!void {
    if (actor.box) |existing| {
        if (existing != box_index) return fail(self, "participant declared in more than one box");
        return;
    }
    actor.box = box_index;
    const ids = &self.boxes.items[box_index].actor_ids;
    for (ids.items) |existing_id| {
        if (existing_id == actor_id) return;
    }
    try ids.append(self.arena, actor_id);
}

fn parseCreate(self: *Parser) Error!void {
    skipHspace(self);
    if (matchKeywordAt(self, "participant")) |end| {
        self.pos = end;
        return parseParticipantDecl(self, true, .participant);
    }
    if (matchKeywordAt(self, "actor")) |end| {
        self.pos = end;
        return parseParticipantDecl(self, true, .actor);
    }
    return fail(self, "expected 'participant' or 'actor' after 'create'");
}

fn parseDestroy(self: *Parser) Error!void {
    beginStmt(self);
    skipHspace(self);
    const id = try parseActorToken(self);
    try finishStatement(self);
    if (self.pending != null) {
        return fail(self, "previous create/destroy not followed by a message");
    }
    const actor_id = try internActor(self, id);
    self.actors.items[actor_id].destroyed = true;
    try recordDestroyed(self, actor_id);
    self.pending = .{ .actor = actor_id, .kind = .destroyed };
    try appendStmt(self, .{ .destroy = .{ .actor = actor_id } });
}

fn recordDestroyed(self: *Parser, actor_id: model.ActorId) Error!void {
    for (self.destroyed_actors.items) |*entry| {
        if (entry.actor == actor_id) {
            entry.position = self.flow_index;
            return;
        }
    }
    try self.destroyed_actors.append(self.arena, .{
        .actor = actor_id,
        .position = self.flow_index,
    });
}

fn parseActivate(self: *Parser) Error!void {
    beginStmt(self);
    skipHspace(self);
    const id = try parseActorToken(self);
    try finishStatement(self);
    const actor_id = try internActor(self, id);
    self.actor_active.items[actor_id] += 1;
    self.flow_index += 1;
    try appendStmt(self, .{ .activate = .{ .actor = actor_id } });
}

fn parseDeactivate(self: *Parser) Error!void {
    beginStmt(self);
    skipHspace(self);
    const id = try parseActorToken(self);
    try finishStatement(self);
    const actor_id = self.actor_lookup.get(id) orelse
        return fail(self, "deactivating an inactive participant");
    if (self.actor_active.items[actor_id] == 0) {
        return fail(self, "deactivating an inactive participant");
    }
    self.actor_active.items[actor_id] -= 1;
    self.flow_index += 1;
    try appendStmt(self, .{ .deactivate = .{ .actor = actor_id } });
}

fn parseNote(self: *Parser) Error!void {
    beginStmt(self);
    skipHspace(self);
    const placement = try parseNotePlacement(self);
    skipHspace(self);
    const first = try parseActorToken(self);
    var second_opt: ?[]const u8 = null;
    skipHspace(self);
    if (placement == .over and self.pos < self.len and self.text[self.pos] == ',') {
        self.pos += 1;
        skipHspace(self);
        second_opt = try parseActorToken(self);
        skipHspace(self);
    }
    if (self.pos >= self.len or self.text[self.pos] != ':') {
        return fail(self, "expected ':' in note");
    }
    self.pos += 1;
    const line_end = scanRestLineEnd(self.text, self.pos);
    const parsed = parseMessageText(self.text[self.pos..line_end]);
    self.pos = line_end;
    try finishStatement(self);
    const first_id = try internActor(self, first);
    const second_id = if (second_opt) |second| try internActor(self, second) else first_id;
    self.flow_index += 1;
    try appendStmt(self, .{ .note = .{
        .placement = placement,
        .from = first_id,
        .to = second_id,
        .text = parsed.text,
        .wrap = parsed.wrap,
    } });
}

fn parseNotePlacement(self: *Parser) Error!model.NotePlacement {
    if (matchKeywordAt(self, "over")) |end| {
        self.pos = end;
        return .over;
    }
    if (matchKeywordAt(self, "left")) |end| {
        self.pos = end;
        return parseNoteSide(self, 'l');
    }
    if (matchKeywordAt(self, "right")) |end| {
        self.pos = end;
        return parseNoteSide(self, 'r');
    }
    return fail(self, "expected note placement");
}

fn parseNoteSide(self: *Parser, side: u8) Error!model.NotePlacement {
    skipHspace(self);
    const end = matchKeywordAt(self, "of") orelse return fail(self, "expected 'of'");
    self.pos = end;
    return if (side == 'l') .left_of else .right_of;
}

fn parseAutonumber(self: *Parser) Error!void {
    beginStmt(self);
    skipHspace(self);
    var stmt: model.AutonumberStmt = .{ .start = null, .step = null, .visible = true };
    const at_terminator = self.pos >= self.len or
        isTsTokenTerminator(self.text[self.pos]) or
        (self.text[self.pos] == '%' and self.pos + 1 < self.len and
            self.text[self.pos + 1] == '%');
    if (!at_terminator) {
        if (matchKeywordAt(self, "off")) |end| {
            self.pos = end;
            stmt.visible = false;
        } else {
            const start = try parseDecimalNumber(self);
            stmt.start = start;
            skipHspace(self);
            if (self.pos < self.len and
                (ascii.isDigit(self.text[self.pos]) or self.text[self.pos] == '.'))
            {
                stmt.step = try parseDecimalNumber(self);
            } else {
                stmt.step = .{ .hundredths = 100 };
            }
        }
    }
    try finishStatement(self);
    self.flow_index += 1;
    self.autonumber.seen = true;
    self.autonumber.visible = stmt.visible;
    if (stmt.start) |value| self.autonumber.start = value;
    if (stmt.step) |value| self.autonumber.step = value;
    try appendStmt(self, .{ .autonumber = stmt });
}

fn parseFrameOpen(self: *Parser, kind: model.FrameKind) Error!void {
    beginStmt(self);
    if (self.frames.items.len >= max_nesting) return fail(self, "frame nesting too deep");
    skipHspace(self);
    const line_end = scanRestLineEnd(self.text, self.pos);
    const parsed = parseMessageText(self.text[self.pos..line_end]);
    self.pos = line_end;
    try finishStatement(self);
    self.flow_index += 1;
    try self.frames.append(self.arena, .{
        .kind = kind,
        .label = parsed.text,
        .wrap = parsed.wrap,
        .color = if (kind == .rect) parsed.text else null,
    });
}

fn parseDivider(self: *Parser, kind: model.DividerKind) Error!void {
    beginStmt(self);
    if (self.frames.items.len == 0) return fail(self, "divider outside a frame");
    const frame_kind = self.frames.items[self.frames.items.len - 1].kind;
    const matches = switch (kind) {
        .@"else" => frame_kind == .alt,
        .@"and" => frame_kind == .par or frame_kind == .par_over,
        .option => frame_kind == .critical,
    };
    if (!matches) return fail(self, "divider does not belong to this frame");
    skipHspace(self);
    const line_end = scanRestLineEnd(self.text, self.pos);
    const parsed = parseMessageText(self.text[self.pos..line_end]);
    self.pos = line_end;
    try finishStatement(self);
    self.flow_index += 1;
    const frame = &self.frames.items[self.frames.items.len - 1];
    try frame.body.append(self.arena, .{ .divider = .{
        .kind = kind,
        .label = parsed.text,
        .wrap = parsed.wrap,
    } });
}

fn parseEnd(self: *Parser) Error!void {
    try finishStatement(self);
    if (self.current_box != null) {
        self.current_box = null;
        return;
    }
    if (self.frames.items.len == 0) return fail(self, "unexpected 'end'");
    const builder = self.frames.pop() orelse return fail(self, "unexpected 'end'");
    self.flow_index += 1;
    const frame: model.Frame = .{
        .kind = builder.kind,
        .label = builder.label,
        .wrap = builder.wrap,
        .color = builder.color,
        .body = builder.body.items,
    };
    try appendStmt(self, .{ .frame = frame });
}

fn parseTitle(self: *Parser) Error!void {
    beginStmt(self);
    if (self.pos < self.len and self.text[self.pos] == ':') {
        self.pos += 1;
        if (self.pos < self.len and isHspace(self.text[self.pos])) {
            skipHspace(self);
        } else if (self.pos < self.len and !isTsTokenTerminator(self.text[self.pos])) {
            return fail(self, "expected whitespace after 'title:'");
        }
    } else if (self.pos < self.len and isHspace(self.text[self.pos])) {
        skipHspace(self);
    } else if (self.pos < self.len and !isTsTokenTerminator(self.text[self.pos])) {
        return fail(self, "expected whitespace after 'title'");
    }
    const line_end = scanRestLineEnd(self.text, self.pos);
    const value = trimWhitespace(self.text[self.pos..line_end]);
    self.pos = line_end;
    try finishStatement(self);
    self.title = value;
    try appendStmt(self, .{ .title = value });
}

fn parseAccLine(self: *Parser, kind: AccKind) Error!void {
    beginStmt(self);
    skipHspace(self);
    if (self.pos >= self.len or self.text[self.pos] != ':') return fail(self, "expected ':'");
    self.pos += 1;
    skipHspace(self);
    const start = self.pos;
    skipToLineEnd(self);
    const value = trimWhitespace(self.text[start..self.pos]);
    if (kind == .title) {
        self.acc_title = value;
        try appendStmt(self, .{ .acc_title = value });
    } else {
        self.acc_descr = value;
        try appendStmt(self, .{ .acc_descr = value });
    }
}

fn parseAccDescrBrace(self: *Parser) Error!void {
    beginStmt(self);
    skipHspace(self);
    if (self.pos >= self.len or self.text[self.pos] != '{') return fail(self, "expected '{'");
    self.pos += 1;
    while (self.pos < self.len and ascii.isWhitespace(self.text[self.pos])) self.pos += 1;
    const start = self.pos;
    while (self.pos < self.len and self.text[self.pos] != '}') self.pos += 1;
    const raw = self.text[start..self.pos];
    const closed = self.pos < self.len;
    if (closed) self.pos += 1;
    const value = try normalizeAccDescr(self.arena, raw);
    if (closed) try finishStatement(self);
    self.acc_descr = value;
    try appendStmt(self, .{ .acc_descr = value });
}

fn parseMenuStmt(self: *Parser, kind: MenuKind) Error!void {
    beginStmt(self);
    skipHspace(self);
    const actor_name = try parseActorToken(self);
    skipHspace(self);
    if (self.pos >= self.len or self.text[self.pos] != ':') {
        return fail(self, "expected ':' in statement");
    }
    self.pos += 1;
    const line_end = scanRestLineEnd(self.text, self.pos);
    const parsed = parseMessageText(self.text[self.pos..line_end]);
    self.pos = line_end;
    try finishStatement(self);
    const actor_id = try internActor(self, actor_name);
    switch (kind) {
        .link => try handleLink(self, actor_id, parsed.text),
        .links => try handleLinks(self, actor_id, parsed.text),
        .properties => try handleProperties(self, actor_id, parsed.text),
        .details => try handleDetails(self, actor_id, parsed.text),
    }
}

fn handleLink(self: *Parser, actor_id: model.ActorId, text: []const u8) Error!void {
    var label = text;
    var url: []const u8 = "";
    if (mem.findScalar(u8, text, '@')) |sep| {
        label = trimWhitespace(text[0..sep]);
        url = trimWhitespace(text[sep + 1 ..]);
    }
    try mergeLink(self, actor_id, label, url);
    try appendStmt(self, .{ .link = .{ .actor = actor_id, .label = label, .url = url } });
}

fn mergeLink(
    self: *Parser,
    actor_id: model.ActorId,
    label: []const u8,
    url: []const u8,
) Error!void {
    const links = &self.actor_links.items[actor_id];
    for (links.items) |*existing| {
        if (mem.eql(u8, existing.label, label)) {
            existing.url = url;
            return;
        }
    }
    try links.append(self.arena, .{ .label = label, .url = url });
}

fn mergeProperty(
    self: *Parser,
    actor_id: model.ActorId,
    entry: model.MapEntry,
) Error!void {
    const props = &self.actor_properties.items[actor_id];
    for (props.items) |*existing| {
        if (mem.eql(u8, existing.key, entry.key)) {
            existing.value = entry.value;
            return;
        }
    }
    try props.append(self.arena, entry);
}

fn handleLinks(self: *Parser, actor_id: model.ActorId, text: []const u8) Error!void {
    const parsed = try config.parseJsonMap(self.arena, text);
    const entries: []const model.MapEntry = parsed orelse emptyMapEntries();
    for (entries) |entry| try mergeLink(self, actor_id, entry.key, entry.value);
    try appendStmt(self, .{ .links = .{
        .actor = actor_id,
        .text = text,
        .entries = entries,
    } });
}

fn handleProperties(self: *Parser, actor_id: model.ActorId, text: []const u8) Error!void {
    const parsed = try config.parseJsonMap(self.arena, text);
    const entries: []const model.MapEntry = parsed orelse emptyMapEntries();
    for (entries) |entry| try mergeProperty(self, actor_id, entry);
    try appendStmt(self, .{ .properties = .{
        .actor = actor_id,
        .text = text,
        .entries = entries,
    } });
}

fn handleDetails(self: *Parser, actor_id: model.ActorId, text: []const u8) Error!void {
    self.actors.items[actor_id].details = text;
    try appendStmt(self, .{ .details = .{ .actor = actor_id, .element_id = text } });
}

fn parseMessage(self: *Parser) Error!void {
    beginStmt(self);
    const from_name = try parseActorToken(self);
    skipHspace(self);
    var central_before = false;
    if (startsWith(self, "()")) {
        central_before = true;
        self.pos += 2;
        skipHspace(self);
    }
    const arrow_token = arrowAt(self.text, self.pos) orelse
        return fail(self, "expected message arrow");
    self.pos += arrow_token.len;
    skipHspace(self);
    const marker = parseMessageMarker(self, central_before);
    const to_name = try parseActorToken(self);
    skipHspace(self);
    if (self.pos >= self.len or self.text[self.pos] != ':') {
        return fail(self, "expected ':' after message endpoints");
    }
    self.pos += 1;
    const line_end = scanRestLineEnd(self.text, self.pos);
    const parsed = parseMessageText(self.text[self.pos..line_end]);
    self.pos = line_end;
    try finishStatement(self);
    const from_id = try internActor(self, from_name);
    const to_id = try internActor(self, to_name);
    try validatePending(self, from_id, to_id);
    if (marker.central == .none) {
        if (marker.activate) {
            self.actor_active.items[to_id] += 1;
        } else if (marker.deactivate) {
            if (self.actor_active.items[from_id] == 0) {
                return fail(self, "deactivating an inactive participant");
            }
            self.actor_active.items[from_id] -= 1;
        }
    }
    self.flow_index += messageFlowEntries(marker.central, marker.activate, marker.deactivate);
    try appendStmt(self, .{ .message = .{
        .from = from_id,
        .to = to_id,
        .arrow = arrow_token.arrow,
        .text = parsed.text,
        .wrap = parsed.wrap,
        .activate = marker.activate,
        .deactivate = marker.deactivate,
        .central = marker.central,
    } });
}

const MessageMarker = struct {
    central: model.CentralConnection,
    activate: bool,
    deactivate: bool,
};

fn parseMessageMarker(self: *Parser, central_before: bool) MessageMarker {
    var marker: MessageMarker = .{ .central = .none, .activate = false, .deactivate = false };
    if (central_before) {
        if (startsWith(self, "()")) {
            self.pos += 2;
            marker.central = .dual;
            marker.activate = true;
            skipHspace(self);
        } else {
            marker.central = .reverse;
        }
        return marker;
    }
    if (startsWith(self, "()")) {
        self.pos += 2;
        marker.central = .connection;
        marker.activate = true;
        skipHspace(self);
    } else if (self.pos < self.len and self.text[self.pos] == '+') {
        self.pos += 1;
        marker.activate = true;
        skipHspace(self);
    } else if (self.pos < self.len and self.text[self.pos] == '-') {
        self.pos += 1;
        marker.deactivate = true;
        skipHspace(self);
    }
    return marker;
}

fn validatePending(self: *Parser, from: model.ActorId, to: model.ActorId) Error!void {
    const pending = self.pending orelse return;
    switch (pending.kind) {
        .created => {
            if (to != pending.actor) {
                return fail(self, "created participant is not the recipient of the next message");
            }
        },
        .destroyed => {
            if (from != pending.actor and to != pending.actor) {
                return fail(self, "destroyed participant is not involved in the next message");
            }
        },
    }
    self.pending = null;
}

const testing = std.testing;

fn parseForTest(arena: Allocator, text: []const u8) !model.Model {
    return parse(arena, text) catch |err| {
        print("parse failed ({s}) for input:\n{s}\n", .{ @errorName(err), text });
        return err;
    };
}

fn expectSyntaxError(arena: Allocator, text: []const u8) !void {
    try testing.expectError(error.SyntaxError, parse(arena, text));
}

fn testArena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

test "header is exact and missing header fails cleanly" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();

    const empty = try parseForTest(arena, "sequenceDiagram");
    try testing.expectEqual(@as(usize, 0), empty.actors.len);
    try testing.expectEqual(@as(usize, 0), empty.stmts.len);

    const leading = try parseForTest(arena, "\n   %% comment\n  sequenceDiagram\n  A->>B: hi");
    try testing.expectEqual(@as(usize, 1), leading.stmts.len);

    try expectSyntaxError(arena, "");
    try expectSyntaxError(arena, "Alice->>Bob: hi");
    try expectSyntaxError(arena, "sequencediagram\nAlice->>Bob: hi");
    try expectSyntaxError(arena, "SEQUENCEDIAGRAM\nAlice->>Bob: hi");
    try expectSyntaxError(arena, "---\nconfig:\n  theme: default\n---\nsequenceDiagram\nA->>B: hi");
}

test "participants, aliases, kinds and implicit order" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(arena,
        \\sequenceDiagram
        \\participant A as Alice
        \\participant B
        \\actor C as Carol
        \\participant D@{ "type": "database" }
        \\actor E@{ "type": "boundary", "alias": "Edge" } as External Edge
        \\A->>B: hi
        \\B-->>C: yo
        \\C->>D: db
        \\D->>E: ext
    );
    try testing.expectEqual(@as(usize, 5), m.actors.len);
    try testing.expectEqualStrings("A", m.actors[0].id);
    try testing.expectEqualStrings("Alice", m.actors[0].label);
    try testing.expectEqual(model.ActorKind.participant, m.actors[0].kind);
    try testing.expect(m.actors[0].explicit);
    try testing.expectEqual(@as(u32, 0), m.actors[0].declared_at);

    try testing.expectEqualStrings("B", m.actors[1].label);
    try testing.expectEqual(model.ActorKind.participant, m.actors[1].kind);
    try testing.expectEqualStrings("Carol", m.actors[2].label);
    try testing.expectEqual(model.ActorKind.actor, m.actors[2].kind);
    try testing.expectEqual(model.ActorKind.database, m.actors[3].kind);
    try testing.expectEqualStrings("D", m.actors[3].label);
    try testing.expectEqual(model.ActorKind.boundary, m.actors[4].kind);
    try testing.expectEqualStrings("External Edge", m.actors[4].label);

    try testing.expectEqual(@as(?model.ActorId, 3), m.actorIndex("D"));
    try testing.expectEqual(@as(?model.ActorId, null), m.actorIndex("Missing"));
    try testing.expectEqualStrings("D", m.actor(3).id);
    try testing.expect(!m.showSequenceNumbers(false));
    try testing.expect(m.showSequenceNumbers(true));
    try testing.expect(model.Model.resolveWrap(null, true));
    try testing.expect(!model.Model.resolveWrap(false, true));
    try testing.expectEqual(@as(usize, 9), m.stmts.len);
    const first = m.stmts[5].message;
    try testing.expectEqual(@as(model.ActorId, 0), first.from);
    try testing.expectEqual(@as(model.ActorId, 1), first.to);
}

test "duplicate declarations collapse and implicit actors keep first-mention order" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(arena,
        \\sequenceDiagram
        \\  Alice->>Bob: one
        \\  participant Bob
        \\  participant Bob as Robert
        \\  note over Carol,Alice: hi
        \\  participant Alice
        \\  participant Alice
        \\  participant Alice
    );
    try testing.expectEqual(@as(usize, 3), m.actors.len);
    try testing.expectEqualStrings("Alice", m.actors[0].id);
    try testing.expectEqualStrings("Alice", m.actors[0].label);
    try testing.expect(m.actors[0].explicit);
    try testing.expectEqualStrings("Bob", m.actors[1].id);
    try testing.expectEqualStrings("Robert", m.actors[1].label);
    try testing.expect(m.actors[1].explicit);
    try testing.expectEqualStrings("Carol", m.actors[2].id);
    try testing.expectEqualStrings("Carol", m.actors[2].label);
    try testing.expect(!m.actors[2].explicit);
    try testing.expectEqual(@as(usize, 7), m.stmts.len);
    const note = m.stmts[3].note;
    try testing.expectEqual(model.NotePlacement.over, note.placement);
    try testing.expectEqual(@as(model.ActorId, 2), note.from);
    try testing.expectEqual(@as(model.ActorId, 0), note.to);
    try testing.expectEqualStrings("hi", note.text);
}

test "keyword actors and keywords in message bodies" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(arena,
        \\sequenceDiagram
        \\participant A
        \\participant Link as Channel
        \\participant Links as L
        \\participant Properties as P
        \\participant Details as D
        \\Link->>A: one
        \\A->>Links : two
        \\Links -->> Properties: three
        \\Properties ->> Details: four
        \\Details->>Link: five
        \\A->>A: see the link page
    );
    try testing.expectEqual(@as(usize, 5), m.actors.len);
    try testing.expectEqualStrings("Link", m.actors[1].id);
    try testing.expectEqualStrings("Channel", m.actors[1].label);
    try testing.expectEqual(@as(usize, 11), m.stmts.len);
    const m0 = m.stmts[5].message;
    try testing.expectEqualStrings("Link", m.actors[m0.from].id);
    try testing.expectEqualStrings("A", m.actors[m0.to].id);
    const m1 = m.stmts[6].message;
    try testing.expectEqualStrings("Links", m.actors[m1.to].id);
    try testing.expectEqualStrings("three", m.stmts[7].message.text);
    try testing.expectEqualStrings("see the link page", m.stmts[10].message.text);

    const lower = try parseForTest(arena, "sequenceDiagram\nlink->>A: low\nA-->>Link: back");
    try testing.expectEqualStrings("link", lower.actors[0].id);
    try testing.expectEqualStrings("Link", lower.actors[2].id);
}

test "as requires whitespace and invalid participant ids error without hanging" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    try expectSyntaxError(arena,
        \\sequenceDiagram
        \\participant X_AutoPublishable asAAAAAAAAAAAAA:AAAAAAAAAAAAA
    );
    try expectSyntaxError(arena,
        \\sequenceDiagram
        \\participant SAS MyServiceWithMoreThan20Chars <br> service decription
    );
    try expectSyntaxError(arena, "sequenceDiagram\nparticipant A as");
    try expectSyntaxError(arena, "sequenceDiagram\nparticipant A:B");
    try expectSyntaxError(arena, "sequenceDiagram\nparticipant A,B");

    const ok = try parseForTest(arena, "sequenceDiagram\nparticipant A as Alice Smith\nA->>B: hi");
    try testing.expectEqualStrings("Alice Smith", ok.actors[0].label);

    const keyword_id = try parseForTest(arena, "sequenceDiagram\nparticipant link\nlink->>A: hi");
    try testing.expectEqualStrings("link", keyword_id.actors[0].id);
}

test "participant config variants and malformed configs" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(arena,
        \\sequenceDiagram
        \\participant Alice@{ "type" : "database" }
        \\participant Bob@{ type: "queue" }
        \\participant Carl@{ "type": 'control' }
        \\participant David@{ type: 'entity' }
        \\participant Eve @{ "type": "collections" }
        \\participant Frank@{ "alias": "Public API" }
        \\participant Grace@{ "type": "boundary", "alias": "Inner" } as Outer
        \\participant Hank@{ "type": "nonsense" }
        \\participant Ivy@{ "type": "actor", "alias": "End User" }
    );
    const expected_kinds = [_]model.ActorKind{
        .database,    .queue,    .control,     .entity, .collections,
        .participant, .boundary, .participant, .actor,
    };
    const expected_labels = [_][]const u8{
        "Alice", "Bob", "Carl", "David", "Eve", "Public API", "Outer", "Hank", "End User",
    };
    try testing.expectEqual(@as(usize, expected_kinds.len), m.actors.len);
    for (expected_kinds, expected_labels, 0..) |kind, label, i| {
        try testing.expectEqual(kind, m.actors[i].kind);
        try testing.expectEqualStrings(label, m.actors[i].label);
    }

    try expectSyntaxError(arena, "sequenceDiagram\nparticipant D@{ \"type: \"entity\" }");
    try expectSyntaxError(arena, "sequenceDiagram\nparticipant E@{ \"type\": \"dat\nabase }");
    try expectSyntaxError(arena, "sequenceDiagram\nparticipant C@{ \"type\" \"control\" }");
    try expectSyntaxError(arena, "sequenceDiagram\nparticipant E@{ \"type\": \"entity\"");
    try expectSyntaxError(arena, "sequenceDiagram\nparticipant A@{ \"type\": }");
    try expectSyntaxError(
        arena,
        "sequenceDiagram\nparticipant A@{ \"type\": \"database\" } garbage",
    );
}

test "boxes parse colors, titles, wrap and membership" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(arena,
        \\sequenceDiagram
        \\box green Group 1
        \\participant a as Alice
        \\participant b as Bob
        \\end
        \\box Group 2
        \\participant c
        \\end
        \\box aqua
        \\participant d
        \\end
        \\box Another Group
        \\participant e
        \\end
        \\box Purple Alice & John
        \\participant f
        \\end
        \\box rgb(34, 56, 0) Group1
        \\participant g
        \\end
        \\box hsl(120deg 50% 50% / 0.5) H
        \\participant h
        \\end
        \\box rgb(1, 2) Bad
        \\participant i
        \\end
        \\box wrap: Wrapped title
        \\participant j
        \\end
        \\box transparent Aqua
        \\participant k
        \\end
        \\box GrayText Disabled
        \\participant l
        \\end
        \\participant unboxed
    );
    try testing.expectEqual(@as(usize, 11), m.boxes.len);
    try testing.expectEqualStrings("Group 1", m.boxes[0].name.?);
    try testing.expectEqualStrings("green", m.boxes[0].fill);
    try testing.expectEqualSlices(model.ActorId, &.{ 0, 1 }, m.boxes[0].actor_ids);
    try testing.expectEqualStrings("Group 2", m.boxes[1].name.?);
    try testing.expectEqualStrings("transparent", m.boxes[1].fill);
    try testing.expect(m.boxes[2].name == null);
    try testing.expectEqualStrings("aqua", m.boxes[2].fill);
    try testing.expectEqualStrings("Another Group", m.boxes[3].name.?);
    try testing.expectEqualStrings("transparent", m.boxes[3].fill);
    try testing.expectEqualStrings("Alice & John", m.boxes[4].name.?);
    try testing.expectEqualStrings("Purple", m.boxes[4].fill);
    try testing.expectEqualStrings("Group1", m.boxes[5].name.?);
    try testing.expectEqualStrings("rgb(34, 56, 0)", m.boxes[5].fill);
    try testing.expectEqualStrings("H", m.boxes[6].name.?);
    try testing.expectEqualStrings("hsl(120deg 50% 50% / 0.5)", m.boxes[6].fill);
    try testing.expectEqualStrings("rgb(1, 2) Bad", m.boxes[7].name.?);
    try testing.expectEqualStrings("transparent", m.boxes[7].fill);
    try testing.expectEqualStrings("Wrapped title", m.boxes[8].name.?);
    try testing.expectEqualStrings("transparent", m.boxes[8].fill);
    try testing.expectEqual(@as(?bool, true), m.boxes[8].wrap);
    try testing.expectEqualStrings("Aqua", m.boxes[9].name.?);
    try testing.expectEqualStrings("transparent", m.boxes[9].fill);
    try testing.expectEqualStrings("Disabled", m.boxes[10].name.?);
    try testing.expectEqualStrings("GrayText", m.boxes[10].fill);

    try testing.expectEqual(@as(usize, 13), m.actors.len);
    try testing.expectEqual(@as(?u32, 0), m.actors[0].box);
    try testing.expectEqual(@as(?u32, 10), m.actors[11].box);
    try testing.expectEqual(@as(?u32, null), m.actors[12].box);

    // Gradients: box color/title splits from Mermaid/Pele behavior.
    try expectSyntaxError(arena, "sequenceDiagram\nbox One\nA->>B: hi\nend");
    try expectSyntaxError(arena, "sequenceDiagram\nbox One\nbox Two\nparticipant A\nend\nend");
    try expectSyntaxError(arena, "sequenceDiagram\nbox One\ncreate participant C\nend");
    try expectSyntaxError(
        arena,
        "sequenceDiagram\nbox One\nparticipant A\nend\nbox Two\nparticipant A\nend",
    );
    try expectSyntaxError(arena, "sequenceDiagram\nbox One\nparticipant A");

    const dedup = try parseForTest(
        arena,
        "sequenceDiagram\nbox One\nparticipant A\nparticipant A as Alias\nend\nparticipant A",
    );
    try testing.expectEqual(@as(usize, 1), dedup.actors.len);
    try testing.expectEqualSlices(model.ActorId, &.{0}, dedup.boxes[0].actor_ids);
    try testing.expectEqual(@as(?u32, 0), dedup.actors[0].box);
    try testing.expectEqualStrings("Alias", dedup.actors[0].label);
}

test "create and destroy track positions and flags" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(arena,
        \\sequenceDiagram
        \\participant a as Alice
        \\a ->>b: Hello Bob?
        \\create participant c
        \\b-->>c: Hello c!
        \\c ->> b: Hello b?
        \\create actor d as Donald
        \\a ->> d: Hello Donald?
        \\destroy c
        \\b ->> c: Bye c
    );
    try testing.expectEqual(@as(usize, 4), m.actors.len);
    try testing.expectEqualStrings("c", m.actors[2].id);
    try testing.expectEqualStrings("c", m.actors[2].label);
    try testing.expectEqual(model.ActorKind.participant, m.actors[2].kind);
    try testing.expect(m.actors[2].created);
    try testing.expect(m.actors[2].destroyed);
    try testing.expectEqualStrings("d", m.actors[3].id);
    try testing.expectEqualStrings("Donald", m.actors[3].label);
    try testing.expectEqual(model.ActorKind.actor, m.actors[3].kind);
    try testing.expect(m.actors[3].created);
    try testing.expect(!m.actors[3].destroyed);

    try testing.expectEqual(@as(usize, 2), m.created_actors.len);
    try testing.expectEqual(@as(model.ActorId, 2), m.created_actors[0].actor);
    try testing.expectEqual(@as(model.Position, 1), m.created_actors[0].position);
    try testing.expectEqual(@as(model.ActorId, 3), m.created_actors[1].actor);
    try testing.expectEqual(@as(model.Position, 3), m.created_actors[1].position);
    try testing.expectEqual(@as(usize, 1), m.destroyed_actors.len);
    try testing.expectEqual(@as(model.ActorId, 2), m.destroyed_actors[0].actor);
    try testing.expectEqual(@as(model.Position, 4), m.destroyed_actors[0].position);

    const created_d = try parseForTest(
        arena,
        "sequenceDiagram\na->>b: hi\ncreate actor d as Donald\na->>d: yo",
    );
    try testing.expectEqual(@as(usize, 1), created_d.created_actors.len);
    try testing.expectEqual(@as(model.Position, 1), created_d.created_actors[0].position);

    const destroyed = try parseForTest(arena, "sequenceDiagram\nA->>B: hi\ndestroy B\nB->>A: bye");
    try testing.expectEqual(@as(usize, 2), destroyed.actors.len);
    try testing.expect(destroyed.actors[1].destroyed);
    try testing.expectEqual(@as(model.Position, 1), destroyed.destroyed_actors[0].position);
}

test "create and destroy errors" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    try expectSyntaxError(arena, "sequenceDiagram\nA->>B: hi\ncreate participant B\nA->>B: x");
    try expectSyntaxError(
        arena,
        "sequenceDiagram\nA->>B: hi\ndestroy B\nA->>B: bye\ncreate participant B\nA->>B: x",
    );
    try expectSyntaxError(arena, "sequenceDiagram\nA->>B: hi\ncreate participant C\nA->>B: x");
    try expectSyntaxError(
        arena,
        "sequenceDiagram\ncreate participant C\nA->>C: hi\ncreate participant D",
    );
    try expectSyntaxError(arena, "sequenceDiagram\nA->>B: hi\ndestroy B\nA->>C: x");
    try expectSyntaxError(arena, "sequenceDiagram\nA->>B: hi\ndestroy B");
    try expectSyntaxError(arena, "sequenceDiagram\ncreate C\nA->>C: hi");
    try expectSyntaxError(
        arena,
        "sequenceDiagram\nA->>B: hi\ncreate participant C\ncreate participant D\nA->>D: hi",
    );
}

test "autonumber grammar, fixed-point hundredths and summary" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();

    const bare = try parseForTest(arena, "sequenceDiagram\nautonumber\nA->>B: hi");
    try testing.expect(bare.autonumber.seen);
    try testing.expect(bare.autonumber.visible);
    try testing.expectEqual(@as(u64, 100), bare.autonumber.start.hundredths);
    try testing.expectEqual(@as(u64, 100), bare.autonumber.step.hundredths);
    const bare_stmt = bare.stmts[0].autonumber;
    try testing.expect(bare_stmt.start == null);
    try testing.expect(bare_stmt.step == null);
    try testing.expect(bare_stmt.visible);

    const off = try parseForTest(
        arena,
        "sequenceDiagram\nautonumber 10 5\nautonumber OFF\nautonumber",
    );
    try testing.expect(off.autonumber.seen);
    try testing.expect(off.autonumber.visible);
    try testing.expectEqual(@as(u64, 1000), off.autonumber.start.hundredths);
    try testing.expectEqual(@as(u64, 500), off.autonumber.step.hundredths);
    try testing.expect(!off.stmts[1].autonumber.visible);

    const off_only = try parseForTest(arena, "sequenceDiagram\nautonumber off");
    try testing.expect(off_only.autonumber.seen);
    try testing.expect(!off_only.autonumber.visible);

    const one = try parseForTest(arena, "sequenceDiagram\nautonumber 10");
    try testing.expectEqual(@as(u64, 1000), one.autonumber.start.hundredths);
    try testing.expectEqual(@as(u64, 100), one.autonumber.step.hundredths);

    const tenths = try parseForTest(arena, "sequenceDiagram\nautonumber 10.1 .1");
    try testing.expectEqual(@as(u64, 1010), tenths.autonumber.start.hundredths);
    try testing.expectEqual(@as(u64, 10), tenths.autonumber.step.hundredths);
    var aw: Io.Writer.Allocating = try .initCapacity(arena, 32);
    defer aw.deinit();
    try tenths.autonumber.start.format(&aw.writer);
    try testing.expectEqualStrings("10.1", aw.written());
    aw.writer.end = 0;
    try tenths.stmts[0].autonumber.start.?.format(&aw.writer);
    try testing.expectEqualStrings("10.1", aw.written());
    aw.writer.end = 0;
    try (model.Number{ .hundredths = 1001 }).format(&aw.writer);
    try testing.expectEqualStrings("10.01", aw.written());
    aw.writer.end = 0;
    try (model.Number{ .hundredths = 1000 }).format(&aw.writer);
    try testing.expectEqualStrings("10", aw.written());

    const hundredths = try parseForTest(arena, "sequenceDiagram\nautonumber 10.01 .01");
    try testing.expectEqual(@as(u64, 1001), hundredths.autonumber.start.hundredths);
    try testing.expectEqual(@as(u64, 1), hundredths.autonumber.step.hundredths);
    try testing.expectEqual(@as(f64, 10.01), hundredths.autonumber.start.toFloat());
    const next = hundredths.autonumber.start.add(hundredths.autonumber.step);
    try testing.expectEqual(@as(u64, 1002), next.hundredths);

    const commented = try parseForTest(arena, "sequenceDiagram\nautonumber %% comment\nA->>B: hi");
    try testing.expect(commented.autonumber.visible);
    try testing.expectEqual(@as(usize, 2), commented.stmts.len);

    const semicolon = try parseForTest(arena, "sequenceDiagram\nautonumber 10; A->>B: hi");
    try testing.expectEqual(@as(usize, 2), semicolon.stmts.len);
    try testing.expectEqual(@as(u64, 1000), semicolon.autonumber.start.hundredths);

    try expectSyntaxError(arena, "sequenceDiagram\nautonumber 10.001");
    try expectSyntaxError(arena, "sequenceDiagram\nautonumber .001");
    try expectSyntaxError(arena, "sequenceDiagram\nautonumber .");
    try expectSyntaxError(arena, "sequenceDiagram\nautonumber 10.");
    try expectSyntaxError(arena, "sequenceDiagram\nautonumber foo");
    try expectSyntaxError(arena, "sequenceDiagram\nautonumber off extra");
}

test "every arrow token maps to its Mermaid line type" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const cases = [_]struct { token: []const u8, arrow: model.Arrow, line_type: u8 }{
        .{ .token = "->>", .arrow = .solid, .line_type = 0 },
        .{ .token = "-->>", .arrow = .dotted, .line_type = 1 },
        .{ .token = "-x", .arrow = .solid_cross, .line_type = 3 },
        .{ .token = "-X", .arrow = .solid_cross, .line_type = 3 },
        .{ .token = "--x", .arrow = .dotted_cross, .line_type = 4 },
        .{ .token = "->", .arrow = .solid_open, .line_type = 5 },
        .{ .token = "-->", .arrow = .dotted_open, .line_type = 6 },
        .{ .token = "-)", .arrow = .solid_point, .line_type = 24 },
        .{ .token = "--)", .arrow = .dotted_point, .line_type = 25 },
        .{ .token = "<<->>", .arrow = .bidir_solid, .line_type = 33 },
        .{ .token = "<<-->>", .arrow = .bidir_dotted, .line_type = 34 },
        .{ .token = "-|\\", .arrow = .solid_top, .line_type = 41 },
        .{ .token = "-|/", .arrow = .solid_bottom, .line_type = 42 },
        .{ .token = "-\\\\", .arrow = .stick_top, .line_type = 43 },
        .{ .token = "-//", .arrow = .stick_bottom, .line_type = 44 },
        .{ .token = "/|-", .arrow = .solid_top_reverse, .line_type = 45 },
        .{ .token = "\\|-", .arrow = .solid_bottom_reverse, .line_type = 46 },
        .{ .token = "//-", .arrow = .stick_top_reverse, .line_type = 47 },
        .{ .token = "\\\\-", .arrow = .stick_bottom_reverse, .line_type = 48 },
        .{ .token = "--|\\", .arrow = .solid_top_dotted, .line_type = 51 },
        .{ .token = "--|/", .arrow = .solid_bottom_dotted, .line_type = 52 },
        .{ .token = "--\\\\", .arrow = .stick_top_dotted, .line_type = 53 },
        .{ .token = "--//", .arrow = .stick_bottom_dotted, .line_type = 54 },
        .{ .token = "/|--", .arrow = .solid_top_reverse_dotted, .line_type = 55 },
        .{ .token = "\\|--", .arrow = .solid_bottom_reverse_dotted, .line_type = 56 },
        .{ .token = "//--", .arrow = .stick_top_reverse_dotted, .line_type = 57 },
        .{ .token = "\\\\--", .arrow = .stick_bottom_reverse_dotted, .line_type = 58 },
    };
    try testing.expectEqual(@as(usize, 27), cases.len);
    for (cases, 0..) |case, i| {
        const src = try arena.print("sequenceDiagram\nA{d} {s} B{d}: hi", .{ i, case.token, i });
        const m = try parseForTest(arena, src);
        try testing.expectEqual(@as(usize, 1), m.stmts.len);
        const msg = m.stmts[0].message;
        try testing.expectEqual(case.arrow, msg.arrow);
        try testing.expectEqual(case.line_type, msg.lineType());
        try testing.expectEqual(model.Arrow.lineType(case.arrow), case.line_type);
        try testing.expectEqual(model.CentralConnection.none, msg.central);
        try testing.expect(!msg.activate);
        try testing.expect(!msg.deactivate);
    }
    try testing.expect(model.Arrow.dotted.isDotted());
    try testing.expect(!model.Arrow.solid.isDotted());
    try testing.expect(model.Arrow.solid_top_dotted.isHalfHead());
    try testing.expect(model.Arrow.solid_top_dotted.isDotted());
    try testing.expect(model.Arrow.solid_top_reverse.isReverse());
    try testing.expect(!model.Arrow.solid_top.isReverse());
    try testing.expect(model.Arrow.bidir_solid.isBidirectional());
    try testing.expectEqual(@as(u8, 59), model.CentralConnection.connection.lineType());
    try testing.expectEqual(@as(u8, 60), model.CentralConnection.reverse.lineType());
    try testing.expectEqual(@as(u8, 61), model.CentralConnection.dual.lineType());
    try testing.expect(model.CentralConnection.connection.hasReceiverCircle());
    try testing.expect(!model.CentralConnection.connection.hasSenderCircle());
    try testing.expect(model.CentralConnection.reverse.hasSenderCircle());
    try testing.expect(model.CentralConnection.dual.hasReceiverCircle());
    try testing.expect(model.CentralConnection.dual.hasSenderCircle());
}

test "central connections and activation shorthand ordering" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(arena,
        \\sequenceDiagram
        \\participant Alice
        \\participant Bob
        \\Alice ->>() Bob: one
        \\Alice ()->> Bob: two
        \\Alice ()->>() Bob: three
        \\Alice -->>() Bob: four
        \\Alice ()-->> Bob: five
        \\Alice ()<<->>() Bob: six
        \\Alice -x() Bob: seven
        \\Alice ()--x() Bob: eight
    );
    try testing.expectEqual(@as(usize, 10), m.stmts.len);
    const expected_central = [_]model.CentralConnection{
        .connection, .reverse, .dual, .connection, .reverse, .dual, .connection, .dual,
    };
    const expected_activate = [_]bool{ true, false, true, true, false, true, true, true };
    const expected_arrows = [_]model.Arrow{
        .solid, .solid, .solid, .dotted, .dotted, .bidir_solid, .solid_cross, .dotted_cross,
    };
    for (expected_central, expected_activate, expected_arrows, 0..) |central, active, arrow, i| {
        const msg = m.stmts[i + 2].message;
        try testing.expectEqual(central, msg.central);
        try testing.expectEqual(active, msg.activate);
        try testing.expectEqual(arrow, msg.arrow);
        try testing.expect(!msg.deactivate);
    }

    // Dotted and bidirectional central combos in compact no-space form.
    const compact = try parseForTest(
        arena,
        "sequenceDiagram\nAlice->>()John: Hello\n" ++
            "Alice()->>John: How\nJohn()->>()Alice: Great",
    );
    try testing.expectEqual(@as(usize, 3), compact.stmts.len);
    try testing.expectEqual(model.CentralConnection.connection, compact.stmts[0].message.central);
    try testing.expectEqual(model.CentralConnection.reverse, compact.stmts[1].message.central);
    try testing.expectEqual(model.CentralConnection.dual, compact.stmts[2].message.central);

    // Created position validates flat message-list accounting (2+2+3+2+2+3+2+3 = 19).
    const counted = try parseForTest(arena,
        \\sequenceDiagram
        \\participant A
        \\participant B
        \\A ->>() B: one
        \\A ()->> B: two
        \\A ()->>() B: three
        \\A -->>() B: four
        \\A ()-->> B: five
        \\A ()<<->>() B: six
        \\A -x() B: seven
        \\A ()--x() B: eight
        \\create participant C
        \\A->>C: hi
    );
    try testing.expectEqual(@as(model.Position, 19), counted.created_actors[0].position);

    const shorthand = try parseForTest(arena, "sequenceDiagram\nA-->>+B: one\nB-->>-A: two");
    try testing.expectEqual(@as(usize, 2), shorthand.stmts.len);
    try testing.expect(shorthand.stmts[0].message.activate);
    try testing.expect(shorthand.stmts[1].message.deactivate);
    try testing.expectEqual(model.CentralConnection.none, shorthand.stmts[0].message.central);
}

test "explicit activations validate LIFO counts" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(arena,
        \\sequenceDiagram
        \\Alice-->>Bob: one
        \\activate Bob
        \\Bob-->>Alice: two
        \\deactivate Bob
        \\create participant C
        \\Alice->>C: hi
    );
    try testing.expectEqual(@as(usize, 6), m.stmts.len);
    try testing.expectEqual(@as(usize, 3), m.actors.len);
    try testing.expectEqual(@as(model.ActorId, 1), m.stmts[1].activate.actor);
    try testing.expectEqual(@as(model.ActorId, 1), m.stmts[3].deactivate.actor);
    // Flat entries: message, activate, message, deactivate = 4.
    try testing.expectEqual(@as(model.Position, 4), m.created_actors[0].position);

    const stacked = try parseForTest(arena,
        \\sequenceDiagram
        \\A-->>+B: one
        \\B-->>+Carol: two
        \\B-->>-Alice: three
        \\Carol->>-B: four
    );
    try testing.expectEqual(@as(usize, 4), stacked.stmts.len);

    const explicit_stack = try parseForTest(arena,
        \\sequenceDiagram
        \\activate A
        \\activate A
        \\deactivate A
        \\deactivate A
    );
    try testing.expectEqual(@as(usize, 4), explicit_stack.stmts.len);

    try expectSyntaxError(arena,
        \\sequenceDiagram
        \\participant user
        \\participant Server
        \\user->>+Server: one
        \\user->>+Server: two
        \\Server->>-user: three
        \\Server->>-user: four
        \\Server->>-user: fail
    );
    try expectSyntaxError(arena, "sequenceDiagram\ndeactivate Ghost");
    try expectSyntaxError(arena, "sequenceDiagram\nA->>-B: hi");
    try expectSyntaxError(arena, "sequenceDiagram\nA ->>() B: hi\ndeactivate B");
    try expectSyntaxError(arena, "sequenceDiagram\ndeactivate A");
    const activated = try parseForTest(arena, "sequenceDiagram\nactivate A");
    try testing.expectEqual(@as(usize, 1), activated.stmts.len);
}

test "wrap prefixes, text trimming, entities, comments and br markup" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(arena,
        \\sequenceDiagram
        \\participant 1
        \\participant 2
        \\participant 3
        \\participant 4
        \\1->>2: single-line text
        \\note right of 2: single-line text
        \\2->>3:nowrap: single-line text
        \\note right of 3:nowrap: single-line text
        \\3->>4:wrap: multiline<br/>text
        \\note right of 4:wrap: multiline<br />text
        \\4->>1::nowrap:  spaced  text
        \\1->>2: I #9829; you! # comment
        \\2->>3: #quot;quoted#quot; #9829;
        \\3->>4: <br /> kept
        \\4->>1: -:<>,;# comment
    );
    try testing.expectEqual(@as(usize, 15), m.stmts.len);
    const msg0 = m.stmts[4].message;
    try testing.expectEqualStrings("single-line text", msg0.text);
    try testing.expectEqual(@as(?bool, null), msg0.wrap);
    const note0 = m.stmts[5].note;
    try testing.expectEqualStrings("single-line text", note0.text);
    try testing.expectEqual(@as(?bool, null), note0.wrap);
    const msg1 = m.stmts[6].message;
    try testing.expectEqualStrings("single-line text", msg1.text);
    try testing.expectEqual(@as(?bool, false), msg1.wrap);
    const note1 = m.stmts[7].note;
    try testing.expectEqualStrings("single-line text", note1.text);
    try testing.expectEqual(@as(?bool, false), note1.wrap);
    const msg2 = m.stmts[8].message;
    try testing.expectEqualStrings("multiline<br/>text", msg2.text);
    try testing.expectEqual(@as(?bool, true), msg2.wrap);
    const note2 = m.stmts[9].note;
    try testing.expectEqualStrings("multiline<br />text", note2.text);
    try testing.expectEqual(@as(?bool, true), note2.wrap);
    const msg3 = m.stmts[10].message;
    try testing.expectEqualStrings("spaced  text", msg3.text);
    try testing.expectEqual(@as(?bool, false), msg3.wrap);
    try testing.expectEqualStrings("I #9829; you!", m.stmts[11].message.text);
    try testing.expectEqual(@as(?bool, null), m.stmts[11].message.wrap);
    try testing.expectEqualStrings("#quot;quoted#quot; #9829;", m.stmts[12].message.text);
    try testing.expectEqualStrings("<br /> kept", m.stmts[13].message.text);
    try testing.expectEqualStrings("-:<>,", m.stmts[14].message.text);
    const tabbed = try parseForTest(arena, "sequenceDiagram\nA->>B: <br \t/> kept");
    try testing.expectEqualStrings("<br \t/> kept", tabbed.stmts[0].message.text);

    // Semicolon terminates text and starts the next statement; entity semicolons do not.
    const split = try parseForTest(
        arena,
        "sequenceDiagram\nA->>B: I #9829; you; B->>A: back; note right of B: n",
    );
    try testing.expectEqual(@as(usize, 3), split.stmts.len);
    try testing.expectEqualStrings("I #9829; you", split.stmts[0].message.text);
    try testing.expectEqualStrings("back", split.stmts[1].message.text);
    try testing.expectEqualStrings("n", split.stmts[2].note.text);

    const wrapped_message = try parseForTest(arena, "sequenceDiagram\nA->>B: :wrap: hi");
    try testing.expectEqualStrings("hi", wrapped_message.stmts[0].message.text);
    try testing.expectEqual(@as(?bool, true), wrapped_message.stmts[0].message.wrap);
}

test "notes placements, actor order and empty text" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(arena,
        \\sequenceDiagram
        \\Alice->Bob: Hello
        \\Note over Bob: Bob thinks
        \\Note over Alice,Bob: confusion
        \\Note over Bob,Alice: resolution
        \\Note left of Alice: left
        \\Note right of Bob: right
        \\Note right of Bob:
    );
    try testing.expectEqual(@as(usize, 7), m.stmts.len);
    try testing.expectEqual(@as(usize, 2), m.actors.len);
    const n0 = m.stmts[1].note;
    try testing.expectEqual(model.NotePlacement.over, n0.placement);
    try testing.expectEqual(n0.from, n0.to);
    try testing.expectEqual(@as(model.ActorId, 1), n0.from);
    try testing.expectEqualStrings("Bob thinks", n0.text);
    const n1 = m.stmts[2].note;
    try testing.expectEqual(@as(model.ActorId, 0), n1.from);
    try testing.expectEqual(@as(model.ActorId, 1), n1.to);
    const n2 = m.stmts[3].note;
    try testing.expectEqual(@as(model.ActorId, 1), n2.from);
    try testing.expectEqual(@as(model.ActorId, 0), n2.to);
    try testing.expectEqual(model.NotePlacement.left_of, m.stmts[4].note.placement);
    try testing.expectEqual(model.NotePlacement.right_of, m.stmts[5].note.placement);
    try testing.expectEqualStrings("left", m.stmts[4].note.text);
    try testing.expectEqualStrings("right", m.stmts[5].note.text);
    try testing.expectEqualStrings("", m.stmts[6].note.text);
    try testing.expectEqual(@as(?bool, null), m.stmts[6].note.wrap);

    try expectSyntaxError(arena, "sequenceDiagram\nNote over A,");
    try expectSyntaxError(arena, "sequenceDiagram\nNote left of A,B: hi");
    try expectSyntaxError(arena, "sequenceDiagram\nNote diagonal of A: hi");
    try expectSyntaxError(arena, "sequenceDiagram\nNote right of A hi");
}

test "frames, dividers, nesting, rects and errors" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(arena,
        \\sequenceDiagram
        \\Alice->Bob: start
        \\loop Every minute
        \\  Bob-->Alice: Great!
        \\end
        \\alt is well
        \\  Bob->>Alice: fresh
        \\else is sick
        \\  Bob->>Alice: not good
        \\else default
        \\  Bob->>Alice: :-)
        \\end
        \\opt Extra
        \\  Bob->>Alice: Thanks
        \\end
        \\par Alice to Bob
        \\  Alice->>Bob: Hello
        \\and Alice to John
        \\  Alice->>John: Hello
        \\  par John to Charlie
        \\    John->>Charlie: Can we?
        \\  and John to Diana
        \\    John->>Diana: Help?
        \\  end
        \\end
        \\par_over Overlap
        \\  Alice->>Bob: x
        \\end
        \\critical DB
        \\  Service-->DB: connect
        \\option Network timeout
        \\  Service-->Service: Log error
        \\option Credentials rejected
        \\  Service-->Service: Log different
        \\end
        \\break failure
        \\  Consumer->>API: show
        \\end
        \\rect rgb(191, 223, 255)
        \\  note right of Alice: side
        \\  Alice->>Bob: inside
        \\  rect rgb(200, 150, 255)
        \\    Bob->>Alice: nested
        \\  end
        \\end
    );
    try testing.expectEqual(@as(usize, 9), m.stmts.len);
    const loop_frame = m.stmts[1].frame;
    try testing.expectEqual(model.FrameKind.loop, loop_frame.kind);
    try testing.expectEqualStrings("Every minute", loop_frame.label);
    try testing.expectEqual(@as(usize, 1), loop_frame.body.len);
    try testing.expectEqual(model.Arrow.dotted_open, loop_frame.body[0].message.arrow);

    const alt_frame = m.stmts[2].frame;
    try testing.expectEqual(model.FrameKind.alt, alt_frame.kind);
    try testing.expectEqualStrings("is well", alt_frame.label);
    try testing.expectEqual(@as(usize, 5), alt_frame.body.len);
    try testing.expectEqual(model.DividerKind.@"else", alt_frame.body[1].divider.kind);
    try testing.expectEqualStrings("is sick", alt_frame.body[1].divider.label);
    try testing.expectEqual(model.DividerKind.@"else", alt_frame.body[3].divider.kind);
    try testing.expectEqualStrings("default", alt_frame.body[3].divider.label);

    const opt_frame = m.stmts[3].frame;
    try testing.expectEqual(model.FrameKind.opt, opt_frame.kind);
    try testing.expectEqualStrings("Extra", opt_frame.label);
    try testing.expectEqual(@as(usize, 1), opt_frame.body.len);

    const par_frame = m.stmts[4].frame;
    try testing.expectEqual(model.FrameKind.par, par_frame.kind);
    try testing.expectEqualStrings("Alice to Bob", par_frame.label);
    try testing.expectEqual(@as(usize, 4), par_frame.body.len);
    try testing.expectEqual(model.DividerKind.@"and", par_frame.body[1].divider.kind);
    try testing.expectEqualStrings("Alice to John", par_frame.body[1].divider.label);
    const inner_par = par_frame.body[3].frame;
    try testing.expectEqual(model.FrameKind.par, inner_par.kind);
    try testing.expectEqual(@as(usize, 3), inner_par.body.len);
    try testing.expectEqual(model.DividerKind.@"and", inner_par.body[1].divider.kind);

    const overlap_frame = m.stmts[5].frame;
    try testing.expectEqual(model.FrameKind.par_over, overlap_frame.kind);
    try testing.expectEqualStrings("Overlap", overlap_frame.label);

    const critical_frame = m.stmts[6].frame;
    try testing.expectEqual(model.FrameKind.critical, critical_frame.kind);
    try testing.expectEqual(@as(usize, 5), critical_frame.body.len);
    try testing.expectEqual(model.DividerKind.option, critical_frame.body[1].divider.kind);
    try testing.expectEqualStrings("Network timeout", critical_frame.body[1].divider.label);
    try testing.expectEqual(model.DividerKind.option, critical_frame.body[3].divider.kind);

    const break_frame = m.stmts[7].frame;
    try testing.expectEqual(model.FrameKind.@"break", break_frame.kind);
    try testing.expectEqualStrings("failure", break_frame.label);
    try testing.expectEqual(@as(usize, 1), break_frame.body.len);

    const rect_frame = m.stmts[8].frame;
    try testing.expectEqual(model.FrameKind.rect, rect_frame.kind);
    try testing.expectEqualStrings("rgb(191, 223, 255)", rect_frame.label);
    try testing.expectEqualStrings("rgb(191, 223, 255)", rect_frame.color.?);
    try testing.expectEqual(@as(usize, 3), rect_frame.body.len);
    try testing.expectEqual(model.NotePlacement.right_of, rect_frame.body[0].note.placement);
    const inner_rect = rect_frame.body[2].frame;
    try testing.expectEqual(model.FrameKind.rect, inner_rect.kind);
    try testing.expectEqualStrings("rgb(200, 150, 255)", inner_rect.color.?);

    const labels = try parseForTest(arena,
        \\sequenceDiagram
        \\loop -:<>,;# comment
        \\A->>B: x
        \\end
        \\alt; A->>B: y
        \\else # comment
        \\A->>B: z
        \\end
        \\par wrap: parallel label
        \\A->>B: p
        \\end
        \\rect rgb(1, 2, 3)
        \\A->>B: r
        \\end
        \\loop
        \\A->>B: empty
        \\end
    );
    try testing.expectEqual(@as(usize, 5), labels.stmts.len);
    try testing.expectEqualStrings("-:<>,", labels.stmts[0].frame.label);
    const else_kind = labels.stmts[1].frame.body[1].divider.kind;
    try testing.expectEqual(@as(model.DividerKind, .@"else"), else_kind);
    try testing.expectEqualStrings("", labels.stmts[1].frame.label);
    try testing.expectEqualStrings("", labels.stmts[1].frame.body[1].divider.label);
    try testing.expectEqualStrings("parallel label", labels.stmts[2].frame.label);
    try testing.expectEqual(@as(?bool, true), labels.stmts[2].frame.wrap);
    try testing.expectEqualStrings("rgb(1, 2, 3)", labels.stmts[3].frame.color.?);
    try testing.expectEqualStrings("", labels.stmts[4].frame.label);

    try expectSyntaxError(arena, "sequenceDiagram\nloop x\nA->>B: hi");
    try expectSyntaxError(arena, "sequenceDiagram\nend");
    try expectSyntaxError(arena, "sequenceDiagram\nelse x");
    try expectSyntaxError(arena, "sequenceDiagram\npar x\nelse y\nend");
    try expectSyntaxError(arena, "sequenceDiagram\nalt x\nand y\nend");
    try expectSyntaxError(arena, "sequenceDiagram\nloop x\noption y\nend");
    try expectSyntaxError(arena, "sequenceDiagram\nalt x\npar y\nelse z\nend\nend");
    try expectSyntaxError(arena, "sequenceDiagram\nloop x\nend end");
    try expectSyntaxError(arena, "sequenceDiagram\nloop x\nA->>B: hi\nend trailing");
}

test "titles and accessibility metadata" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(arena,
        \\sequenceDiagram
        \\title: First
        \\title Second Title
        \\accTitle: Access Title
        \\accDescr: One line
        \\Alice->>Bob: hi
    );
    try testing.expectEqualStrings("Second Title", m.title.?);
    try testing.expectEqualStrings("Access Title", m.acc_title.?);
    try testing.expectEqualStrings("One line", m.acc_descr.?);
    try testing.expectEqual(@as(usize, 5), m.stmts.len);
    try testing.expectEqualStrings("First", m.stmts[0].title);
    try testing.expectEqualStrings("Second Title", m.stmts[1].title);

    const trunc = try parseForTest(arena, "sequenceDiagram\ntitle A # comment\nA->>B: hi");
    try testing.expectEqualStrings("A", trunc.title.?);
    const entity = try parseForTest(arena, "sequenceDiagram\ntitle I #9829; you");
    try testing.expectEqualStrings("I #9829; you", entity.title.?);
    try expectSyntaxError(arena, "sequenceDiagram\ntitle:foo");

    const multi = try parseForTest(arena,
        \\sequenceDiagram
        \\accTitle: This is the title
        \\accDescr {
        \\  Accessibility
        \\    Description
        \\
        \\  More
        \\}
        \\Alice->>Bob: hi
    );
    try testing.expectEqualStrings("This is the title", multi.acc_title.?);
    try testing.expectEqualStrings("Accessibility\nDescription\nMore", multi.acc_descr.?);
    try testing.expectEqual(@as(usize, 3), multi.stmts.len);

    const single_semicolon = try parseForTest(
        arena,
        "sequenceDiagram\naccDescr: hello; A->>B: hi\nA->>B: yo",
    );
    try testing.expectEqualStrings("hello; A->>B: hi", single_semicolon.acc_descr.?);
    try testing.expectEqual(@as(usize, 2), single_semicolon.stmts.len);
    try testing.expectEqualStrings("yo", single_semicolon.stmts[1].message.text);
}

test "links, properties and details" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(arena,
        \\sequenceDiagram
        \\participant a as Alice
        \\participant b as Bob
        \\links a: { "Repo": "https://repo.test/", "Dashboard": "https://dash.test/" }
        \\links b: { "Dashboard": "https://dash.test/" }
        \\links a: { "On-Call": "https://oncall.contoso.com/?svc=alice" }
        \\link a: Endpoint @ https://alice.contoso.com
        \\link a: Swagger @ https://swagger.contoso.com
        \\link a: Tests @ https://tests.contoso.com/?svc=alice@contoso.com
        \\properties a: {"class": "internal-service-actor", "icon": "@clock"}
        \\properties b: {"class": "external-service-actor", "icon": "@computer"}
        \\details a: details-1
    );
    try testing.expectEqual(@as(usize, 2), m.actors.len);
    const alice = m.actors[0];
    try testing.expectEqual(@as(usize, 6), alice.links.len);
    try testing.expectEqualStrings("Repo", alice.links[0].label);
    try testing.expectEqualStrings("https://repo.test/", alice.links[0].url);
    try testing.expectEqualStrings("Dashboard", alice.links[1].label);
    try testing.expectEqualStrings("On-Call", alice.links[2].label);
    try testing.expectEqualStrings("Endpoint", alice.links[3].label);
    try testing.expectEqualStrings("https://alice.contoso.com", alice.links[3].url);
    try testing.expectEqualStrings("Swagger", alice.links[4].label);
    try testing.expectEqualStrings("https://swagger.contoso.com", alice.links[4].url);
    try testing.expectEqualStrings("Tests", alice.links[5].label);
    const tests_url = "https://tests.contoso.com/?svc=alice@contoso.com";
    try testing.expectEqualStrings(tests_url, alice.links[5].url);
    try testing.expectEqual(@as(usize, 2), alice.properties.len);
    try testing.expectEqualStrings("class", alice.properties[0].key);
    try testing.expectEqualStrings("internal-service-actor", alice.properties[0].value);
    try testing.expectEqualStrings("icon", alice.properties[1].key);
    try testing.expectEqualStrings("@clock", alice.properties[1].value);
    try testing.expectEqualStrings("details-1", alice.details.?);

    const bob = m.actors[1];
    try testing.expectEqual(@as(usize, 1), bob.links.len);
    try testing.expectEqualStrings("Dashboard", bob.links[0].label);
    try testing.expectEqual(@as(usize, 2), bob.properties.len);
    try testing.expect(bob.details == null);

    // Statements keep their source-order payloads too.
    try testing.expectEqual(@as(usize, 11), m.stmts.len);
    const links_stmt = m.stmts[2].links;
    try testing.expectEqual(@as(usize, 2), links_stmt.entries.len);
    try testing.expectEqualStrings("Repo", links_stmt.entries[0].key);
    const props_stmt = m.stmts[8].properties;
    try testing.expectEqual(@as(usize, 2), props_stmt.entries.len);
    try testing.expectEqualStrings("@clock", props_stmt.entries[1].value);
    try testing.expectEqualStrings("details-1", m.stmts[10].details.element_id);

    const invalid = try parseForTest(arena,
        \\sequenceDiagram
        \\participant a
        \\links a: not-json
        \\properties a: { broken
        \\links a: {"ok": "yes"}
    );
    try testing.expectEqual(@as(usize, 1), invalid.actors[0].links.len);
    try testing.expectEqualStrings("ok", invalid.actors[0].links[0].label);
    try testing.expectEqual(@as(usize, 0), invalid.actors[0].properties.len);
    try testing.expectEqual(@as(usize, 0), invalid.stmts[1].links.entries.len);
    try testing.expectEqual(@as(usize, 0), invalid.stmts[2].properties.entries.len);
    try testing.expectEqual(@as(usize, 1), invalid.stmts[3].links.entries.len);

    const no_space = try parseForTest(
        arena,
        "sequenceDiagram\nparticipant a\nlink a: Help@https://example.com/x\n" ++
            "link a : Wiki @ https://example.com/wiki",
    );
    try testing.expectEqual(@as(usize, 2), no_space.actors[0].links.len);
    try testing.expectEqualStrings("Help", no_space.actors[0].links[0].label);
    try testing.expectEqualStrings("https://example.com/x", no_space.actors[0].links[0].url);
    try testing.expectEqualStrings("Wiki", no_space.actors[0].links[1].label);

    const escaped = try parseForTest(
        arena,
        "sequenceDiagram\nparticipant a\n" ++
            "links a: {\"quote\\\"key\": \"line\\nvalue\"}\n" ++
            "properties a: {\"n\": -1.5e2}",
    );
    try testing.expectEqualStrings("quote\"key", escaped.actors[0].links[0].label);
    try testing.expectEqualStrings("line\nvalue", escaped.actors[0].links[0].url);
    try testing.expectEqualStrings("-1.5e2", escaped.actors[0].properties[0].value);

    const unicode = try parseForTest(
        arena,
        "sequenceDiagram\nparticipant a\n" ++
            "links a: {\"u\": \"\\u0041\\u2665\\ud83d\\ude00\"}\n" ++
            "properties a: {\"nested\": {\"x\": [1, 2]}}",
    );
    try testing.expectEqualStrings("A\u{2665}\u{1F600}", unicode.actors[0].links[0].url);
    try testing.expectEqualStrings("{\"x\": [1, 2]}", unicode.actors[0].properties[0].value);
}

test "semicolons, blank lines, comments and case-insensitive keywords" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const m = try parseForTest(
        arena,
        "sequenceDiagram;Alice->Bob: Hello Bob, how are you?;" ++
            "Note right of Bob: Bob thinks;Bob-->Alice: I am good thanks!;",
    );
    try testing.expectEqual(@as(usize, 3), m.stmts.len);
    try testing.expectEqualStrings("Hello Bob, how are you?", m.stmts[0].message.text);
    try testing.expectEqualStrings("Bob thinks", m.stmts[1].note.text);
    try testing.expectEqualStrings("I am good thanks!", m.stmts[2].message.text);

    const upper = try parseForTest(arena,
        \\sequenceDiagram
        \\  PARTICIPANT A AS Alice
        \\  ACTOR B
        \\  NOTE LEFT OF A: hi
        \\  LOOP X
        \\  A->>B: msg
        \\  END
        \\  AUTONUMBER OFF
    );
    try testing.expectEqual(@as(usize, 2), upper.actors.len);
    try testing.expectEqual(model.ActorKind.actor, upper.actors[1].kind);
    try testing.expectEqual(model.NotePlacement.left_of, upper.stmts[2].note.placement);
    try testing.expectEqual(model.FrameKind.loop, upper.stmts[3].frame.kind);
    try testing.expect(!upper.autonumber.visible);

    const comments = try parseForTest(arena,
        \\sequenceDiagram %% header comment
        \\%% whole line comment
        \\Alice->>Bob: hi # trailing hash comment
        \\Bob->>Alice: yo; %% trailing percent comment
        \\Note right of Bob: n %% stays in note text
    );
    try testing.expectEqual(@as(usize, 3), comments.stmts.len);
    try testing.expectEqualStrings("hi", comments.stmts[0].message.text);
    try testing.expectEqualStrings("yo", comments.stmts[1].message.text);
    try testing.expectEqualStrings("n %% stays in note text", comments.stmts[2].note.text);

    const empty_msg = try parseForTest(arena, "sequenceDiagram\nAlice->>Bob:\nBob->>Alice:Got it!");
    try testing.expectEqualStrings("", empty_msg.stmts[0].message.text);
    try testing.expectEqualStrings("Got it!", empty_msg.stmts[1].message.text);
    const dashes = try parseForTest(
        arena,
        "sequenceDiagram\nAlice-in-Wonderland->Bob: hi\nBob-->Alice-in-Wonderland: yo\n" ++
            "Alice=Wonderland->>Bob: eq",
    );
    try testing.expectEqualStrings("Alice-in-Wonderland", dashes.actors[0].id);
    try testing.expectEqualStrings("Alice=Wonderland", dashes.actors[2].id);

    try expectSyntaxError(arena, "sequenceDiagram\nAlice->>Bob");
    try expectSyntaxError(arena, "sequenceDiagram\nAlice Bob: hi");
    try expectSyntaxError(arena, "sequenceDiagram\nAlice->>: hi");
    try expectSyntaxError(arena, "sequenceDiagram\nAlice->>Bob: hi\ngarbage");
}

fn stripFrontmatter(source: []const u8) []const u8 {
    if (!mem.startsWith(u8, source, "---")) return source;
    var pos = mem.findScalar(u8, source, '\n') orelse return source;
    pos += 1;
    while (pos < source.len) {
        const line_end = mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = mem.trim(u8, source[pos..line_end], " \t\r");
        if (mem.eql(u8, line, "---")) {
            return if (line_end < source.len) source[line_end + 1 ..] else source[source.len..];
        }
        if (line_end >= source.len) break;
        pos = line_end + 1;
    }
    return source;
}

test "parses all 38 corpus docs examples and spot-checks features" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    const docs_json = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/sequence-docs.json",
        arena,
        .limited(1 << 20),
    );
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, docs_json, .{});
    const items = parsed.array.items;
    try testing.expectEqual(@as(usize, 38), items.len);

    var models: std.ArrayList(model.Model) = .empty;
    for (items) |item| {
        const source = stripFrontmatter(item.string);
        const m = try parseForTest(arena, source);
        try models.append(arena, m);
    }

    // 0: basic arrows including implicit actors.
    const m0 = models.items[0];
    try testing.expectEqual(@as(usize, 2), m0.actors.len);
    try testing.expectEqual(@as(usize, 3), m0.stmts.len);
    try testing.expectEqual(model.Arrow.solid, m0.stmts[0].message.arrow);
    try testing.expectEqual(model.Arrow.dotted, m0.stmts[1].message.arrow);
    try testing.expectEqual(model.Arrow.solid_point, m0.stmts[2].message.arrow);

    // 1 and 2: autonumber, actor kind, labels, activation, note over pair.
    const m1 = models.items[1];
    try testing.expectEqual(@as(usize, 4), m1.actors.len);
    try testing.expectEqual(model.ActorKind.actor, m1.actors[0].kind);
    try testing.expectEqualStrings("Web app", m1.actors[1].label);
    try testing.expectEqualStrings("API gateway", m1.actors[2].label);
    try testing.expect(m1.autonumber.seen);
    try testing.expect(m1.autonumber.visible);
    const m1_notes = m1.stmts[m1.stmts.len - 1].note;
    try testing.expectEqual(model.NotePlacement.over, m1_notes.placement);
    try testing.expectEqual(@as(model.ActorId, 0), m1_notes.from);
    try testing.expectEqual(@as(model.ActorId, 3), m1_notes.to);

    const m2 = models.items[2];
    try testing.expectEqual(@as(usize, 4), m2.actors.len);
    try testing.expectEqual(@as(usize, 4), m2.actors.len);
    try testing.expect(m2.autonumber.visible);
    try testing.expectEqualStrings("Web app", m2.actors[1].label);

    // 4: actors.
    const m4 = models.items[4];
    try testing.expectEqual(model.ActorKind.actor, m4.actors[0].kind);
    try testing.expectEqual(model.ActorKind.actor, m4.actors[1].kind);

    // 5-10: participant config kinds.
    const config_kinds = [_]model.ActorKind{
        .boundary, .control, .entity, .database, .collections, .queue,
    };
    for (config_kinds, 5..) |kind, index| {
        try testing.expectEqual(kind, models.items[index].actors[0].kind);
    }

    // 11-14: aliases, inline aliases and external precedence.
    try testing.expectEqualStrings("John", models.items[11].actors[1].label);
    const m12 = models.items[12];
    try testing.expectEqualStrings("Public API", m12.actors[0].label);
    try testing.expectEqualStrings("User Database", m12.actors[1].label);
    try testing.expectEqual(model.ActorKind.database, m12.actors[1].kind);
    try testing.expectEqualStrings("Auth Service", m12.actors[2].label);
    try testing.expectEqualStrings("Public API", models.items[13].actors[0].label);
    const m14 = models.items[14];
    try testing.expectEqualStrings("External Name", m14.actors[0].label);
    try testing.expectEqualStrings("External DB", m14.actors[1].label);

    // 15: create/destroy positions and flags.
    const m15 = models.items[15];
    try testing.expectEqual(@as(usize, 4), m15.actors.len);
    try testing.expectEqual(@as(model.Position, 2), m15.created_actors[0].position);
    try testing.expectEqual(@as(model.Position, 3), m15.created_actors[1].position);
    try testing.expectEqual(@as(model.Position, 4), m15.destroyed_actors[0].position);
    try testing.expectEqual(@as(model.Position, 5), m15.destroyed_actors[1].position);
    try testing.expectEqualStrings("Donald", m15.actors[3].label);
    try testing.expectEqual(model.ActorKind.actor, m15.actors[3].kind);
    try testing.expect(!m15.actors[0].destroyed);
    try testing.expect(m15.actors[1].destroyed);
    try testing.expect(m15.actors[2].created);
    try testing.expect(m15.actors[2].destroyed);
    try testing.expect(m15.actors[3].created);
    try testing.expect(!m15.actors[3].destroyed);

    // 16: boxes.
    const m16 = models.items[16];
    try testing.expectEqual(@as(usize, 2), m16.boxes.len);
    try testing.expectEqualStrings("Alice & John", m16.boxes[0].name.?);
    try testing.expectEqualStrings("Purple", m16.boxes[0].fill);
    try testing.expectEqualSlices(model.ActorId, &.{ 0, 1 }, m16.boxes[0].actor_ids);
    try testing.expectEqualStrings("Another Group", m16.boxes[1].name.?);
    try testing.expectEqualStrings("transparent", m16.boxes[1].fill);
    try testing.expectEqualSlices(model.ActorId, &.{ 2, 3 }, m16.boxes[1].actor_ids);
    try testing.expectEqualStrings("A", m16.actors[0].id);
    try testing.expectEqualStrings("J", m16.actors[1].id);
    try testing.expectEqualStrings("B", m16.actors[2].id);
    try testing.expectEqualStrings("C", m16.actors[3].id);
    try testing.expectEqual(@as(usize, 8), m16.stmts.len);

    // 17: central connections with compact syntax.
    const m17 = models.items[17];
    try testing.expectEqual(@as(usize, 5), m17.stmts.len);
    try testing.expectEqual(model.CentralConnection.connection, m17.stmts[2].message.central);
    try testing.expectEqual(model.CentralConnection.reverse, m17.stmts[3].message.central);
    try testing.expectEqual(model.CentralConnection.dual, m17.stmts[4].message.central);

    // 18-20: activations.
    const m18 = models.items[18];
    try testing.expectEqual(@as(usize, 4), m18.stmts.len);
    try testing.expectEqual(@as(model.ActorId, 1), m18.stmts[1].activate.actor);
    try testing.expectEqual(@as(model.ActorId, 1), m18.stmts[3].deactivate.actor);
    try testing.expect(models.items[19].stmts[0].message.activate);
    try testing.expect(models.items[19].stmts[1].message.deactivate);
    try testing.expectEqual(@as(usize, 4), models.items[20].stmts.len);

    // 26: alt/else and opt frames.
    const m26 = models.items[26];
    try testing.expectEqual(@as(usize, 3), m26.stmts.len);
    const alt26 = m26.stmts[1].frame;
    try testing.expectEqual(model.FrameKind.alt, alt26.kind);
    try testing.expectEqualStrings("is sick", alt26.label);
    try testing.expectEqual(@as(usize, 3), alt26.body.len);
    try testing.expectEqual(model.DividerKind.@"else", alt26.body[1].divider.kind);
    try testing.expectEqualStrings("is well", alt26.body[1].divider.label);
    try testing.expectEqual(model.FrameKind.opt, m26.stmts[2].frame.kind);
    try testing.expectEqualStrings("Extra response", m26.stmts[2].frame.label);

    // 27-28: par and nested par.
    const m27 = models.items[27];
    try testing.expectEqual(@as(usize, 3), m27.stmts.len);
    try testing.expectEqual(model.FrameKind.par, m27.stmts[0].frame.kind);
    try testing.expectEqual(@as(usize, 3), m27.stmts[0].frame.body.len);
    const m28 = models.items[28];
    const outer_par = m28.stmts[0].frame;
    try testing.expectEqual(@as(usize, 4), outer_par.body.len);
    try testing.expectEqual(model.FrameKind.par, outer_par.body[3].frame.kind);
    try testing.expectEqual(@as(usize, 3), outer_par.body[3].frame.body.len);

    // 29-31: critical and break.
    try testing.expectEqual(@as(usize, 5), models.items[29].stmts[0].frame.body.len);
    try testing.expectEqual(@as(usize, 1), models.items[30].stmts[0].frame.body.len);
    const m31 = models.items[31];
    try testing.expectEqual(@as(usize, 4), m31.stmts.len);
    try testing.expectEqual(model.FrameKind.@"break", m31.stmts[2].frame.kind);
    try testing.expectEqualStrings("when the booking process fails", m31.stmts[2].frame.label);

    // 32: nested rects.
    const m32 = models.items[32];
    try testing.expectEqual(@as(usize, 5), m32.stmts.len);
    const outer_rect = m32.stmts[2].frame;
    try testing.expectEqual(model.FrameKind.rect, outer_rect.kind);
    try testing.expectEqualStrings("rgb(191, 223, 255)", outer_rect.color.?);
    try testing.expectEqual(@as(usize, 4), outer_rect.body.len);
    try testing.expectEqual(model.FrameKind.rect, outer_rect.body[2].frame.kind);
    try testing.expectEqualStrings("rgb(200, 150, 255)", outer_rect.body[2].frame.color.?);

    // 33: comment line ignored.
    try testing.expectEqual(@as(usize, 2), models.items[33].stmts.len);

    // 34: entity codes preserved raw.
    try testing.expectEqualStrings("I #9829; you!", models.items[34].stmts[0].message.text);
    try testing.expectEqualStrings(
        "I #9829; you #infin; times more!",
        models.items[34].stmts[1].message.text,
    );

    // 35: autonumber, loop, note.
    const m35 = models.items[35];
    try testing.expect(m35.autonumber.visible);
    try testing.expectEqual(model.FrameKind.loop, m35.stmts[2].frame.kind);
    try testing.expectEqual(model.NotePlacement.right_of, m35.stmts[3].note.placement);

    // 36-37: link statements and links JSON.
    const m36 = models.items[36];
    try testing.expectEqual(@as(usize, 2), m36.actors[0].links.len);
    try testing.expectEqualStrings("Dashboard", m36.actors[0].links[0].label);
    const dash_url = "https://dashboard.contoso.com/alice";
    try testing.expectEqualStrings(dash_url, m36.actors[0].links[0].url);
    try testing.expectEqual(@as(usize, 2), m36.actors[1].links.len);
    try testing.expectEqual(model.Arrow.solid_point, m36.stmts[8].message.arrow);
    const m37 = models.items[37];
    try testing.expectEqual(@as(usize, 2), m37.actors[0].links.len);
    try testing.expectEqualStrings("Wiki", m37.actors[0].links[1].label);
    try testing.expectEqualStrings("https://wiki.contoso.com/alice", m37.actors[0].links[1].url);
}

test "large generated diagram with 240 messages parses" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var aw: Io.Writer.Allocating = try .initCapacity(arena, 16 * 1024);
    defer aw.deinit();
    try aw.writer.writeAll("sequenceDiagram\nautonumber\n");
    var i: u32 = 0;
    while (i < 240) : (i += 1) {
        const from = i % 12;
        const to = (i * 7 + 3) % 12;
        try aw.writer.print("A{d} ->> A{d}: message number {d}\n", .{ from, to, i });
    }
    const m = try parseForTest(arena, aw.written());
    try testing.expectEqual(@as(usize, 12), m.actors.len);
    try testing.expectEqual(@as(usize, 241), m.stmts.len);
    try testing.expect(m.autonumber.seen);
    try testing.expect(m.autonumber.visible);
    try testing.expectEqualStrings("A0", m.actors[m.stmts[1].message.from].id);
    try testing.expectEqualStrings("A3", m.actors[m.stmts[1].message.to].id);
    try testing.expectEqualStrings("message number 0", m.stmts[1].message.text);
    try testing.expectEqualStrings("message number 239", m.stmts[240].message.text);
    var a: u32 = 0;
    while (a < 12) : (a += 1) {
        const name = try arena.print("A{d}", .{a});
        try testing.expect(m.actorIndex(name) != null);
    }
}

test "diagnostics report approximate location" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();
    var diag: Diagnostics = .empty;
    try testing.expectError(error.SyntaxError, parseWithDiagnostics(
        arena,
        "sequenceDiagram\nA->>B: hi\nloop x\n",
        &diag,
    ));
    try testing.expect(diag.line >= 1);
    try testing.expect(diag.message.len > 0);

    diag = .empty;
    const ok = try parseWithDiagnostics(arena, "sequenceDiagram\nA->>B: hi", &diag);
    try testing.expectEqual(@as(usize, 1), ok.stmts.len);
    try testing.expectEqual(@as(u32, 0), diag.line);
}

test "misc edge cases: empty frames/boxes, par_over dividers, link keywords, wrap labels" {
    var state = testArena();
    defer state.deinit();
    const arena = state.allocator();

    const empty = try parseForTest(arena,
        \\sequenceDiagram
        \\loop
        \\end
        \\box aqua
        \\end
        \\par_over Overlap
        \\A->>B: one
        \\and Other
        \\A->>B: two
        \\end
    );
    try testing.expectEqual(@as(usize, 2), empty.stmts.len);
    try testing.expectEqual(model.FrameKind.loop, empty.stmts[0].frame.kind);
    try testing.expectEqual(@as(usize, 0), empty.stmts[0].frame.body.len);
    try testing.expectEqual(@as(usize, 1), empty.boxes.len);
    try testing.expectEqualStrings("aqua", empty.boxes[0].fill);
    try testing.expect(empty.boxes[0].name == null);
    const overlap = empty.stmts[1].frame;
    try testing.expectEqual(model.FrameKind.par_over, overlap.kind);
    try testing.expectEqual(@as(usize, 3), overlap.body.len);
    try testing.expectEqual(model.DividerKind.@"and", overlap.body[1].divider.kind);
    try testing.expectEqualStrings("Other", overlap.body[1].divider.label);

    const colors_ok = try parseForTest(arena,
        \\sequenceDiagram
        \\box rgba(1, 2, 3, 0.5) R
        \\participant a
        \\end
        \\box rgb(1 2 3 / 50%) Y
        \\participant b
        \\end
        \\box hsl(120, 50%, 50%) H
        \\participant c
        \\end
        \\box Aqua Group One
        \\participant d
        \\end
        \\box rgb (1, 2, 3) Bad
        \\participant e
        \\end
    );
    try testing.expectEqualStrings("rgba(1, 2, 3, 0.5)", colors_ok.boxes[0].fill);
    try testing.expectEqualStrings("R", colors_ok.boxes[0].name.?);
    try testing.expectEqualStrings("rgb(1 2 3 / 50%)", colors_ok.boxes[1].fill);
    try testing.expectEqualStrings("hsl(120, 50%, 50%)", colors_ok.boxes[2].fill);
    try testing.expectEqualStrings("Aqua", colors_ok.boxes[3].fill);
    try testing.expectEqualStrings("Group One", colors_ok.boxes[3].name.?);
    try testing.expectEqualStrings("rgb (1, 2, 3) Bad", colors_ok.boxes[4].name.?);
    try testing.expectEqualStrings("transparent", colors_ok.boxes[4].fill);

    const keywords = try parseForTest(arena,
        \\sequenceDiagram
        \\participant Link as Channel
        \\link Link: Help @ https://example.com/channel
        \\links Link: { "Repo": "https://example.com/repo" }
        \\properties Link: { "class": "channel" }
        \\details Link: channel-details
        \\participant A as wrap: Long Label
    );
    const link_actor = keywords.actors[0];
    try testing.expectEqual(@as(usize, 2), link_actor.links.len);
    try testing.expectEqualStrings("Help", link_actor.links[0].label);
    try testing.expectEqualStrings("Repo", link_actor.links[1].label);
    try testing.expectEqualStrings("channel", link_actor.properties[0].value);
    try testing.expectEqualStrings("channel-details", link_actor.details.?);
    try testing.expectEqual(@as(?bool, true), keywords.actors[1].wrap);
    try testing.expectEqualStrings("Long Label", keywords.actors[1].label);

    const title_split = try parseForTest(
        arena,
        "sequenceDiagram\naccTitle :  Titled  \ntitle My Title; A->>B: hi",
    );
    try testing.expectEqualStrings("Titled", title_split.acc_title.?);
    try testing.expectEqualStrings("My Title", title_split.title.?);
    try testing.expectEqual(@as(usize, 3), title_split.stmts.len);
}
