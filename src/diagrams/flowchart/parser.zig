//! Hand-written flowchart parser producing an arena-owned `Model`.
//!
//! Input is preprocessed Mermaid text: frontmatter, `%%{...}%%` directives,
//! `%%` comment lines and CRLF have already been handled by the caller. The
//! parser still tolerates leading/trailing whitespace, blank lines, extra
//! semicolons and indented headers. It follows Mermaid 12.1.0's `flow.jison`
//! grammar and the model behavior recorded in `docs/slop/recon-flowchart.md`.
//!
//! Lifetime: model strings borrow the input text or live in the arena passed
//! to `parse`. Both must outlive the returned model.
//!
//! Determinism: dense arrays carry ordered output. Hash maps are lookup-only.
//!
//! Performance: a single-pass byte scanner feeds the parser through one token
//! of lookahead; no token array, regex engine, or per-node heap allocation is
//! used. Labels and ids stay slices of the input unless a rewrite is required
//! (`@{ shape: ... }` quoted newlines, joined tokens, generated ids).

const std = @import("std");
const ArrayList = std.ArrayList;
const print = std.debug.print;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const StringMap = std.StringHashMapUnmanaged;
const testing = std.testing;

const model = @import("model.zig");
const ArrowKind = model.ArrowKind;
const ClassDef = model.ClassDef;
const Click = model.Click;
const Direction = model.Direction;
const Edge = model.Edge;
const LabelType = model.LabelType;
const MetaEntry = model.MetaEntry;
const MetaValue = model.MetaValue;
const Model = model.Model;
const Prop = model.Prop;
const Shape = model.Shape;
const shapeFromName = model.shapeFromName;
const shapeFromSyntax = model.shapeFromSyntax;
const Stroke = model.Stroke;
const Subgraph = model.Subgraph;
const Tooltip = model.Tooltip;
const Vertex = model.Vertex;

/// Default Mermaid/Pele edge cap. Exceeding it returns `error.EdgeLimitExceeded`.
pub const max_edges_default: u32 = 5000;

// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const Options = struct {
    max_edges: u32 = max_edges_default,
};

pub const Error = error{
    SyntaxError,
    InvalidShape,
    LinkStyleOutOfBounds,
    EdgeLimitExceeded,
    OutOfMemory,
};

/// Optional diagnostics for failures. `message` (when allocated) lives in the
/// parser arena. `offset` is a byte offset; `line` and `column` are 1-based.
pub const Diagnostics = struct {
    offset: u32,
    line: u32,
    column: u32,
    message: []const u8,
    pub const empty: Diagnostics = .{
        .offset = 0,
        .line = 1,
        .column = 1,
        .message = "",
    };
};

/// Parse preprocessed flowchart text into an arena-owned model.
pub fn parse(arena: Allocator, text: []const u8) Error!Model {
    return parseImpl(arena, text, .{}, null);
}

/// Like `parse`, filling `diag` with byte/line/column context on failure.
pub fn parseWithDiagnostics(arena: Allocator, text: []const u8, diag: *Diagnostics) Error!Model {
    return parseImpl(arena, text, .{}, diag);
}

/// Like `parse`, with parser options (currently the edge limit).
pub fn parseWithOptions(arena: Allocator, text: []const u8, options: Options) Error!Model {
    return parseImpl(arena, text, options, null);
}

fn parseImpl(
    arena: Allocator,
    text: []const u8,
    options: Options,
    diag: ?*Diagnostics,
) Error!Model {
    var parser: Parser = .{
        .arena = arena,
        .src = text,
        .diag = diag,
        .options = options,
        .lex = .init(arena, text, diag),
    };
    try parser.parseHeader();
    try parser.parseDocument();
    const tok = try parser.peek();
    if (tok.kind != .eof) return parser.failExpect(tok, "EOF");
    return parser.finish();
}

fn fillDiagnostic(diag: ?*Diagnostics, src: []const u8, offset: usize, message: []const u8) void {
    const d = diag orelse return;
    const clamped = @min(offset, src.len);
    var line: u32 = 1;
    var line_start: usize = 0;
    var i: usize = 0;
    while (i < clamped) : (i += 1) {
        if (src[i] == '\n') {
            line += 1;
            line_start = i + 1;
        }
    }
    d.offset = @intCast(@min(clamped, std.math.maxInt(u32)));
    d.line = line;
    d.column = @intCast(@min(clamped - line_start + 1, std.math.maxInt(u32)));
    d.message = message;
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn isHorizSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == 0x0b or c == 0x0c;
}

fn isWord(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or c == '_';
}

fn isNodePlain(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9' => true,
        '!', '"', '#', '$', '%', '&', '\'', '*', '+', '.', '`', '?', '\\', '_', '/' => true,
        else => false,
    };
}

fn containsWhitespace(s: []const u8) bool {
    for (s) |c| {
        if (isSpace(c)) return true;
    }
    return false;
}

fn unquoteTrim(raw: []const u8) []const u8 {
    const trimmed = mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') {
        return trimmed[1 .. trimmed.len - 1];
    }
    return trimmed;
}

const Kind = enum {
    eof,
    graph,
    nodir,
    dir,
    direction_tb,
    direction_bt,
    direction_rl,
    direction_lr,
    direction_td,
    node_string,
    num,
    unicode_text,
    space,
    newline,
    semi,
    comma,
    colon,
    style_separator,
    amp,
    brkt,
    mult,
    minus,
    down,
    up,
    tagstart,
    tagend,
    pipe,
    link,
    start_link,
    link_id,
    link_target,
    sqs,
    sqe,
    ps,
    pe,
    diamond_start,
    diamond_stop,
    stadium_start,
    stadium_end,
    subroutine_start,
    subroutine_end,
    cylinder_start,
    cylinder_end,
    doublecircle_start,
    doublecircle_end,
    ellipse_start,
    ellipse_end,
    trap_start,
    trap_end,
    inv_trap_start,
    inv_trap_end,
    vertex_with_props_start,
    text,
    edge_text,
    str,
    md_str,
    shape_data,
    style,
    default,
    linkstyle,
    interpolate,
    classdef,
    class,
    href,
    subgraph,
    end,
    click_id,
    callback_name,
    callback_args,
    acc_title,
    acc_title_value,
    acc_descr,
    acc_descr_value,
    acc_descr_multiline_value,
};

fn kindName(kind: Kind) []const u8 {
    return switch (kind) {
        .eof => "EOF",
        .graph => "GRAPH",
        .nodir => "NODIR",
        .dir => "DIR",
        .direction_tb, .direction_bt, .direction_rl, .direction_lr, .direction_td => "direction",
        .node_string => "NODE_STRING",
        .num => "NUM",
        .unicode_text => "UNICODE_TEXT",
        .space => "SPACE",
        .newline => "NEWLINE",
        .semi => "SEMI",
        .comma => "COMMA",
        .colon => "COLON",
        .style_separator => "STYLE_SEPARATOR",
        .amp => "AMP",
        .brkt => "BRKT",
        .mult => "MULT",
        .minus => "MINUS",
        .down => "DOWN",
        .up => "UP",
        .tagstart => "TAGSTART",
        .tagend => "TAGEND",
        .pipe => "PIPE",
        .link => "LINK",
        .start_link => "START_LINK",
        .link_id => "LINK_ID",
        .link_target => "LINK_TARGET",
        .sqs => "SQS",
        .sqe => "SQE",
        .ps => "PS",
        .pe => "PE",
        .diamond_start => "DIAMOND_START",
        .diamond_stop => "DIAMOND_STOP",
        .stadium_start => "STADIUMSTART",
        .stadium_end => "STADIUMEND",
        .subroutine_start => "SUBROUTINESTART",
        .subroutine_end => "SUBROUTINEEND",
        .cylinder_start => "CYLINDERSTART",
        .cylinder_end => "CYLINDEREND",
        .doublecircle_start => "DOUBLECIRCLESTART",
        .doublecircle_end => "DOUBLECIRCLEEND",
        .ellipse_start => "ELLIPSE_START",
        .ellipse_end => "ELLIPSE_END",
        .trap_start => "TRAPSTART",
        .trap_end => "TRAPEND",
        .inv_trap_start => "INVTRAPSTART",
        .inv_trap_end => "INVTRAPEND",
        .vertex_with_props_start => "VERTEX_WITH_PROPS_START",
        .text => "TEXT",
        .edge_text => "EDGE_TEXT",
        .str => "STR",
        .md_str => "MD_STR",
        .shape_data => "SHAPE_DATA",
        .style => "STYLE",
        .default => "DEFAULT",
        .linkstyle => "LINKSTYLE",
        .interpolate => "INTERPOLATE",
        .classdef => "CLASSDEF",
        .class => "CLASS",
        .href => "HREF",
        .subgraph => "subgraph",
        .end => "end",
        .click_id => "CLICK",
        .callback_name => "CALLBACKNAME",
        .callback_args => "CALLBACKARGS",
        .acc_title => "acc_title",
        .acc_title_value => "acc_title_value",
        .acc_descr => "acc_descr",
        .acc_descr_value => "acc_descr_value",
        .acc_descr_multiline_value => "acc_descr_multiline_value",
    };
}

const Token = struct {
    kind: Kind,
    text: []const u8,
    start: usize,
};

const LexResult = union(enum) { token: Token, again, none };

const State = enum {
    initial,
    string,
    md_string,
    acc_title,
    acc_descr,
    acc_descr_multiline,
    dir,
    text,
    ellipse_text,
    trap_text,
    edge_text,
    thick_edge_text,
    dotted_edge_text,
    click,
    callback_name,
    callback_args,
    shape_data,
    shape_data_str,
};

const LinkMode = enum { normal, thick, dotted };

const Lexer = struct {
    arena: Allocator,
    diag: ?*Diagnostics,
    src: []const u8,
    pos: usize = 0,
    state: State = .initial,
    stack: [64]State = undefined,
    depth: u8 = 0,
    first_graph: bool = true,
    has_direction: bool,
    has_at: bool,
    multiline_emitted: bool = false,
    run_end: usize = 0,
    run_at: ?usize = null,
    dir_next: usize = std.math.maxInt(usize),
    skip_dir_until: usize = 0,

    fn init(arena: Allocator, src: []const u8, diag: ?*Diagnostics) Lexer {
        const has_direction = mem.find(u8, src, "direction") != null;
        return .{
            .arena = arena,
            .diag = diag,
            .src = src,
            .has_direction = has_direction,
            .has_at = mem.findScalar(u8, src, '@') != null,
            .dir_next = if (has_direction)
                mem.find(u8, src, "direction") orelse std.math.maxInt(usize)
            else
                std.math.maxInt(usize),
        };
    }

    fn syntaxFail(self: *Lexer, offset: usize, message: []const u8) Error {
        fillDiagnostic(self.diag, self.src, offset, message);
        return error.SyntaxError;
    }

    fn push(self: *Lexer, state: State) Error!void {
        if (self.depth >= self.stack.len) {
            return self.syntaxFail(self.pos, "Nesting too deep");
        }
        self.stack[self.depth] = self.state;
        self.depth += 1;
        self.state = state;
    }

    fn pop(self: *Lexer) void {
        if (self.depth == 0) {
            self.state = .initial;
            return;
        }
        self.depth -= 1;
        self.state = self.stack[self.depth];
    }

    fn token(self: *Lexer, kind: Kind, start: usize, end: usize) Token {
        self.pos = end;
        return .{ .kind = kind, .text = self.src[start..end], .start = start };
    }

    fn next(self: *Lexer) Error!Token {
        while (true) {
            const result: ?Token = switch (self.state) {
                .initial => try self.lexInitial(),
                .string => try self.lexString(),
                .md_string => try self.lexMdString(),
                .acc_title => try self.lexLineValue(.acc_title_value),
                .acc_descr => try self.lexLineValue(.acc_descr_value),
                .acc_descr_multiline => try self.lexAccDescrMultiline(),
                .dir => try self.lexDir(),
                .text => try self.lexText(),
                .ellipse_text => try self.lexEllipseText(),
                .trap_text => try self.lexTrapText(),
                .edge_text => try self.lexEdgeText(.normal),
                .thick_edge_text => try self.lexEdgeText(.thick),
                .dotted_edge_text => try self.lexEdgeText(.dotted),
                .click => try self.lexClick(),
                .callback_name => try self.lexCallbackName(),
                .callback_args => try self.lexCallbackArgs(),
                .shape_data => try self.lexShapeData(),
                .shape_data_str => try self.lexShapeDataStr(),
            };
            if (result) |tok| return tok;
        }
    }

    fn quote(self: *Lexer) Error!void {
        if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '`') {
            try self.push(.md_string);
            self.pos += 2;
        } else {
            try self.push(.string);
            self.pos += 1;
        }
    }

    fn kw(self: *const Lexer, word: []const u8) bool {
        const p = self.pos;
        if (p + word.len > self.src.len) return false;
        if (!mem.eql(u8, self.src[p .. p + word.len], word)) return false;
        const after = p + word.len;
        return after == self.src.len or !isWord(self.src[after]);
    }

    fn keywordToken(self: *Lexer, word: []const u8, kind: Kind) Token {
        const start = self.pos;
        return self.token(kind, start, start + word.len);
    }

    fn lexInitial(self: *Lexer) Error!?Token {
        if (self.pos >= self.src.len) return self.token(.eof, self.src.len, self.src.len);
        const start = self.pos;
        const c = self.src[start];
        switch (try self.lexPrefixes()) {
            .token => |tok| return tok,
            .again => return null,
            .none => {},
        }
        switch (try self.lexInitialKeywords()) {
            .token => |tok| return tok,
            .again => return null,
            .none => {},
        }
        if (try self.tryDirection()) |tok| return tok;
        if (try self.tryLinkId()) |tok| return tok;
        switch (c) {
            '0'...'9' => return self.lexNumber(),
            '#' => return self.token(.brkt, start, start + 1),
            ':' => return self.lexColon(),
            '&' => return self.token(.amp, start, start + 1),
            ';' => return self.token(.semi, start, start + 1),
            ',' => return self.token(.comma, start, start + 1),
            '*' => return self.token(.mult, start, start + 1),
            else => {},
        }
        if (try self.tryLink()) |tok| return tok;
        switch (try self.lexOpenerOrPunct(c)) {
            .token => |tok| return tok,
            .again => return null,
            .none => {},
        }
        if (try self.lexNodeString()) |tok| return tok;
        if (c == '-') return self.token(.minus, start, start + 1);
        if (c >= 128) return self.lexUnicode();
        return self.syntaxFail(start, "Unexpected character");
    }

    fn lexPrefixes(self: *Lexer) Error!LexResult {
        const start = self.pos;
        if (self.src[start] == 'a') {
            if (self.matchAccStart("accTitle")) |end| {
                self.pos = end;
                self.state = .acc_title;
                const tok: Token = .{
                    .kind = .acc_title,
                    .text = self.src[start..end],
                    .start = start,
                };
                return .{ .token = tok };
            }
            if (self.matchAccStart("accDescr")) |end| {
                self.pos = end;
                self.state = .acc_descr;
                const tok: Token = .{
                    .kind = .acc_descr,
                    .text = self.src[start..end],
                    .start = start,
                };
                return .{ .token = tok };
            }
            if (self.matchAccDescrMultiline()) |end| {
                self.pos = end;
                self.state = .acc_descr_multiline;
                self.multiline_emitted = false;
                return .again;
            }
        }
        if (self.src[start] == '@' and start + 1 < self.src.len and self.src[start + 1] == '{') {
            self.pos = start + 2;
            self.state = .shape_data;
            return .again;
        }
        if (self.src[start] == '"') {
            try self.quote();
            return .again;
        }
        if (self.src[start] == 'c' and self.kw("call") and
            start + 4 < self.src.len and isSpace(self.src[start + 4]))
        {
            var end = start + 4;
            while (end < self.src.len and isSpace(self.src[end])) end += 1;
            self.pos = end;
            self.state = .callback_name;
            return .again;
        }
        return .none;
    }

    fn matchAccStart(self: *Lexer, word: []const u8) ?usize {
        const start = self.pos;
        if (start + word.len > self.src.len) return null;
        if (!mem.eql(u8, self.src[start .. start + word.len], word)) return null;
        var p = start + word.len;
        while (p < self.src.len and isSpace(self.src[p])) p += 1;
        if (p >= self.src.len or self.src[p] != ':') return null;
        p += 1;
        while (p < self.src.len and isSpace(self.src[p])) p += 1;
        return p;
    }

    fn matchAccDescrMultiline(self: *Lexer) ?usize {
        const start = self.pos;
        const word = "accDescr";
        if (start + word.len > self.src.len) return null;
        if (!mem.eql(u8, self.src[start .. start + word.len], word)) return null;
        var p = start + word.len;
        while (p < self.src.len and isSpace(self.src[p])) p += 1;
        if (p >= self.src.len or self.src[p] != '{') return null;
        p += 1;
        while (p < self.src.len and isSpace(self.src[p])) p += 1;
        return p;
    }

    fn lexInitialKeywords(self: *Lexer) Error!LexResult {
        const start = self.pos;
        switch (self.src[start]) {
            'c' => {
                if (self.kw("classDef")) {
                    return .{ .token = self.keywordToken("classDef", .classdef) };
                }
                if (self.kw("class")) return .{ .token = self.keywordToken("class", .class) };
                if (self.kw("click") and start + 5 < self.src.len and
                    isSpace(self.src[start + 5]))
                {
                    var end = start + 5;
                    while (end < self.src.len and isSpace(self.src[end])) end += 1;
                    self.pos = end;
                    self.state = .click;
                    return .again;
                }
            },
            'd' => {
                if (self.kw("default")) {
                    return .{ .token = self.keywordToken("default", .default) };
                }
            },
            'e' => {
                if (self.kw("end")) {
                    var end = start + 3;
                    while (end < self.src.len and isSpace(self.src[end])) end += 1;
                    return .{ .token = self.token(.end, start, end) };
                }
            },
            'f' => {
                if (self.kw("flowchart-elk")) {
                    return .{ .token = self.graphToken("flowchart-elk") };
                }
                if (self.kw("flowchart")) {
                    return .{ .token = self.graphToken("flowchart") };
                }
            },
            'g' => {
                if (self.kw("graph")) return .{ .token = self.graphToken("graph") };
            },
            'h' => {
                if (self.kw("href") and start + 4 < self.src.len and
                    isSpace(self.src[start + 4]))
                {
                    self.pos = start + 5;
                    const tok: Token = .{
                        .kind = .href,
                        .text = self.src[start .. start + 5],
                        .start = start,
                    };
                    return .{ .token = tok };
                }
            },
            'i' => {
                if (self.kw("interpolate")) {
                    return .{ .token = self.keywordToken("interpolate", .interpolate) };
                }
            },
            'l' => {
                if (self.kw("linkStyle")) {
                    return .{ .token = self.keywordToken("linkStyle", .linkstyle) };
                }
            },
            's' => {
                if (self.kw("style")) return .{ .token = self.keywordToken("style", .style) };
                if (self.kw("swimlane-beta")) {
                    return .{ .token = self.graphToken("swimlane-beta") };
                }
                if (self.kw("subgraph")) {
                    return .{ .token = self.keywordToken("subgraph", .subgraph) };
                }
            },
            '_' => {
                if (self.kw("_self")) {
                    return .{ .token = self.keywordToken("_self", .link_target) };
                }
                if (self.kw("_blank")) {
                    return .{ .token = self.keywordToken("_blank", .link_target) };
                }
                if (self.kw("_parent")) {
                    return .{ .token = self.keywordToken("_parent", .link_target) };
                }
                if (self.kw("_top")) {
                    return .{ .token = self.keywordToken("_top", .link_target) };
                }
            },
            else => {},
        }
        return .none;
    }

    fn graphToken(self: *Lexer, word: []const u8) Token {
        if (self.first_graph) {
            self.first_graph = false;
            self.state = .dir;
        }
        return self.keywordToken(word, .graph);
    }

    fn lexNumber(self: *Lexer) Token {
        const start = self.pos;
        var end = start + 1;
        while (end < self.src.len and self.src[end] >= '0' and self.src[end] <= '9') end += 1;
        return self.token(.num, start, end);
    }

    fn lexColon(self: *Lexer) Token {
        const start = self.pos;
        const has_three_colons = start + 2 < self.src.len and
            self.src[start + 1] == ':' and self.src[start + 2] == ':';
        if (has_three_colons) {
            return self.token(.style_separator, start, start + 3);
        }
        return self.token(.colon, start, start + 1);
    }

    fn lexNodeString(self: *Lexer) Error!?Token {
        const start = self.pos;
        var q = start;
        while (q < self.src.len) {
            const ch = self.src[q];
            if (isNodePlain(ch)) {
                q += 1;
            } else if (ch == '-') {
                if (q + 1 >= self.src.len) break;
                const d = self.src[q + 1];
                if (d == '>' or d == '-' or d == '.') break;
                q += 1;
            } else if (ch == '=') {
                if (q + 1 < self.src.len and self.src[q + 1] == '=') break;
                q += 1;
            } else {
                break;
            }
        }
        if (q == start) return null;
        return self.token(.node_string, start, q);
    }

    fn lexUnicode(self: *Lexer) Token {
        const start = self.pos;
        const len = utf8Len(self.src[start]);
        var end = start + len;
        if (end > self.src.len) end = self.src.len;
        return self.token(.unicode_text, start, end);
    }

    fn lexOpenerOrPunct(self: *Lexer, c: u8) Error!LexResult {
        const start = self.pos;
        switch (c) {
            '[' => return .{ .token = try self.lexBracketOpener() },
            '(' => return .{ .token = try self.lexParenOpener() },
            '{' => {
                try self.push(.text);
                return .{ .token = self.token(.diamond_start, start, start + 1) };
            },
            '|' => {
                try self.push(.text);
                return .{ .token = self.token(.pipe, start, start + 1) };
            },
            '>' => {
                try self.push(.text);
                return .{ .token = self.token(.tagend, start, start + 1) };
            },
            '<' => return .{ .token = self.token(.tagstart, start, start + 1) },
            '^' => return .{ .token = self.token(.up, start, start + 1) },
            'v' => {
                if (start + 1 < self.src.len and isWord(self.src[start + 1])) return .none;
                return .{ .token = self.token(.down, start, start + 1) };
            },
            else => return .none,
        }
    }

    fn lexBracketOpener(self: *Lexer) Error!Token {
        const start = self.pos;
        const nxt = if (start + 1 < self.src.len) self.src[start + 1] else 0;
        switch (nxt) {
            '|' => return self.token(.vertex_with_props_start, start, start + 2),
            '[' => {
                try self.push(.text);
                return self.token(.subroutine_start, start, start + 2);
            },
            '(' => {
                try self.push(.text);
                return self.token(.cylinder_start, start, start + 2);
            },
            '/' => {
                try self.push(.trap_text);
                return self.token(.trap_start, start, start + 2);
            },
            '\\' => {
                try self.push(.trap_text);
                return self.token(.inv_trap_start, start, start + 2);
            },
            else => {
                try self.push(.text);
                return self.token(.sqs, start, start + 1);
            },
        }
    }

    fn lexParenOpener(self: *Lexer) Error!Token {
        const start = self.pos;
        const nxt = if (start + 1 < self.src.len) self.src[start + 1] else 0;
        if (nxt == '-') {
            try self.push(.ellipse_text);
            return self.token(.ellipse_start, start, start + 2);
        }
        if (nxt == '[') {
            try self.push(.text);
            return self.token(.stadium_start, start, start + 2);
        }
        if (nxt == '(' and start + 2 < self.src.len and self.src[start + 2] == '(') {
            try self.push(.text);
            return self.token(.doublecircle_start, start, start + 3);
        }
        try self.push(.text);
        return self.token(.ps, start, start + 1);
    }

    fn lexString(self: *Lexer) Error!?Token {
        if (self.pos >= self.src.len) return self.token(.eof, self.src.len, self.src.len);
        const start = self.pos;
        if (self.src[start] == '"') {
            self.pop();
            self.pos += 1;
            return null;
        }
        var end = start + 1;
        while (end < self.src.len and self.src[end] != '"') end += 1;
        return self.token(.str, start, end);
    }

    fn lexMdString(self: *Lexer) Error!?Token {
        if (self.pos >= self.src.len) return self.token(.eof, self.src.len, self.src.len);
        const start = self.pos;
        if (self.src[start] == '`') {
            if (start + 1 < self.src.len and self.src[start + 1] == '"') {
                self.pop();
                self.pos = start + 2;
                return null;
            }
            return self.syntaxFail(start, "Unterminated markdown string");
        }
        if (self.src[start] == '"') {
            try self.quote();
            return null;
        }
        var end = start + 1;
        while (end < self.src.len and self.src[end] != '`' and self.src[end] != '"') end += 1;
        return self.token(.md_str, start, end);
    }

    fn lexLineValue(self: *Lexer, kind: Kind) Error!?Token {
        const start = self.pos;
        if (start >= self.src.len) return self.token(.eof, start, start);
        var end = start;
        while (end < self.src.len and self.src[end] != '\n' and self.src[end] != '\r') end += 1;
        self.pop();
        return self.token(kind, start, end);
    }

    fn lexAccDescrMultiline(self: *Lexer) Error!?Token {
        const start = self.pos;
        if (start >= self.src.len) return self.token(.eof, start, start);
        if (self.src[start] == '}') {
            self.pop();
            self.pos = start + 1;
            if (self.multiline_emitted) return null;
            return .{
                .kind = .acc_descr_multiline_value,
                .text = self.src[start..start],
                .start = start,
            };
        }
        var end = start;
        while (end < self.src.len and self.src[end] != '}') end += 1;
        self.multiline_emitted = true;
        return self.token(.acc_descr_multiline_value, start, end);
    }

    fn tryDirection(self: *Lexer) Error!?Token {
        if (!self.has_direction) return null;
        const start = self.pos;
        if (start < self.skip_dir_until) return null;
        if (self.dir_next < start) {
            self.dir_next = mem.findPos(u8, self.src, start, "direction") orelse {
                self.dir_next = std.math.maxInt(usize);
                return null;
            };
        }
        const line_end = mem.findScalarPos(u8, self.src, start, '\n') orelse self.src.len;
        if (line_end <= start or self.dir_next >= line_end) return null;
        const line = self.src[start..line_end];
        const codes = [_]struct { code: []const u8, kind: Kind }{
            .{ .code = "TB", .kind = .direction_tb },
            .{ .code = "BT", .kind = .direction_bt },
            .{ .code = "RL", .kind = .direction_rl },
            .{ .code = "LR", .kind = .direction_lr },
            .{ .code = "TD", .kind = .direction_td },
        };
        for (codes) |entry| {
            if (lineHasDirection(line, entry.code)) {
                return self.token(entry.kind, start, line_end);
            }
        }
        self.skip_dir_until = line_end;
        return null;
    }

    fn tryLinkId(self: *Lexer) Error!?Token {
        if (!self.has_at) return null;
        const start = self.pos;
        const c = self.src[start];
        if (c == '"' or isSpace(c)) return null;
        if (start >= self.run_end) {
            var q = start;
            while (q < self.src.len and self.src[q] != '"' and !isSpace(self.src[q])) q += 1;
            self.run_end = q;
            self.run_at = null;
            var k = q;
            while (k > start) {
                k -= 1;
                if (self.src[k] != '@') continue;
                if (k == start) continue;
                if (k + 1 < self.src.len) {
                    const after = self.src[k + 1];
                    if (after == '{' or after == '"') continue;
                }
                self.run_at = k;
                break;
            }
        }
        const at_pos = self.run_at orelse return null;
        if (at_pos <= start) return null;
        self.pos = at_pos + 1;
        return .{ .kind = .link_id, .text = self.src[start..at_pos], .start = start };
    }

    fn tryLink(self: *Lexer) Error!?Token {
        const start = self.pos;
        const c = self.src[start];
        const candidate = c == 'x' or c == 'o' or c == '<' or c == '-' or c == '=' or
            c == '.' or c == '~' or isSpace(c);
        if (!candidate) return null;
        if (scanEndLink(self.src, start, .normal)) |end| return self.token(.link, start, end);
        if (scanStartLink(self.src, start, .normal)) |end| {
            try self.push(.edge_text);
            return self.token(.start_link, start, end);
        }
        if (scanEndLink(self.src, start, .thick)) |end| return self.token(.link, start, end);
        if (scanStartLink(self.src, start, .thick)) |end| {
            try self.push(.thick_edge_text);
            return self.token(.start_link, start, end);
        }
        if (scanEndLink(self.src, start, .dotted)) |end| return self.token(.link, start, end);
        if (scanStartLink(self.src, start, .dotted)) |end| {
            try self.push(.dotted_edge_text);
            return self.token(.start_link, start, end);
        }
        if (scanInvisible(self.src, start)) |end| return self.token(.link, start, end);
        if (isSpace(c)) {
            if (self.src[start] == '\n' or self.src[start] == '\r') {
                var end = start + 1;
                while (end < self.src.len and
                    (self.src[end] == '\n' or self.src[end] == '\r'))
                {
                    end += 1;
                }
                return self.token(.newline, start, end);
            }
            var end = start + 1;
            while (end < self.src.len and isHorizSpace(self.src[end])) end += 1;
            return self.token(.space, start, end);
        }
        return null;
    }

    fn lexDir(self: *Lexer) Error!?Token {
        if (self.pos >= self.src.len) return self.token(.eof, self.src.len, self.src.len);
        const start = self.pos;
        var q = start;
        while (q < self.src.len and isSpace(self.src[q])) q += 1;
        // NODIR: whitespace ending in a newline.
        var last_nl: ?usize = null;
        var r = start;
        while (r < q) : (r += 1) {
            if (self.src[r] == '\n') last_nl = r;
        }
        if (last_nl) |nl| {
            self.pop();
            return self.token(.nodir, start, nl + 1);
        }
        if (q < self.src.len) {
            if (self.dirWordAt(q)) |end| {
                self.pop();
                return self.token(.dir, start, end);
            }
        }
        self.pop();
        return null;
    }

    fn dirWordAt(self: *Lexer, q: usize) ?usize {
        const words = [_][]const u8{ "LR", "RL", "TB", "BT", "TD", "BR" };
        for (words) |word| {
            if (q + word.len > self.src.len) continue;
            if (!mem.eql(u8, self.src[q .. q + word.len], word)) continue;
            const after = q + word.len;
            if (after < self.src.len and isWord(self.src[after])) continue;
            return after;
        }
        if (self.src[q] == '<' or self.src[q] == '>' or self.src[q] == '^') return q + 1;
        if (self.src[q] == 'v') {
            if (q + 1 == self.src.len or !isWord(self.src[q + 1])) return q + 1;
        }
        return null;
    }

    fn lexText(self: *Lexer) Error!?Token {
        if (self.pos >= self.src.len) return self.token(.eof, self.src.len, self.src.len);
        const start = self.pos;
        const c = self.src[start];
        if (c == '"') {
            try self.quote();
            return null;
        }
        if ((c == '~' or isSpace(c)) and scanInvisible(self.src, start) != null) {
            return self.token(.link, start, scanInvisible(self.src, start).?);
        }
        switch (c) {
            ']' => return self.lexTextCloseBracket(start),
            ')' => return self.lexTextCloseParen(start),
            '|' => {
                self.pop();
                return self.token(.pipe, start, start + 1);
            },
            '}' => {
                self.pop();
                return self.token(.diamond_stop, start, start + 1);
            },
            '[', '(', '{' => switch (try self.lexOpenerOrPunct(c)) {
                .token => |tok| return tok,
                else => {},
            },
            else => {},
        }
        var end = start + 1;
        while (end < self.src.len and !isTextStop(self.src[end])) end += 1;
        const kind: Kind = if (c >= 128) .unicode_text else .text;
        return self.token(kind, start, end);
    }

    fn lexTextCloseBracket(self: *Lexer, start: usize) Token {
        self.pop();
        const nxt = if (start + 1 < self.src.len) self.src[start + 1] else 0;
        if (nxt == ')') return self.token(.stadium_end, start, start + 2);
        if (nxt == ']') return self.token(.subroutine_end, start, start + 2);
        return self.token(.sqe, start, start + 1);
    }

    fn lexTextCloseParen(self: *Lexer, start: usize) Token {
        self.pop();
        const nxt = if (start + 1 < self.src.len) self.src[start + 1] else 0;
        const next2 = if (start + 2 < self.src.len) self.src[start + 2] else 0;
        if (nxt == ']') return self.token(.cylinder_end, start, start + 2);
        if (nxt == ')' and next2 == ')') return self.token(.doublecircle_end, start, start + 3);
        return self.token(.pe, start, start + 1);
    }

    fn lexEllipseText(self: *Lexer) Error!?Token {
        if (self.pos >= self.src.len) return self.token(.eof, self.src.len, self.src.len);
        const start = self.pos;
        const c = self.src[start];
        if (c == '"') {
            try self.quote();
            return null;
        }
        if ((c == '~' or isSpace(c)) and scanInvisible(self.src, start) != null) {
            return self.token(.link, start, scanInvisible(self.src, start).?);
        }
        const nxt = if (start + 1 < self.src.len) self.src[start + 1] else 0;
        if ((c == '-' or c == '/' or c == ')') and nxt == ')') {
            self.pop();
            return self.token(.ellipse_end, start, start + 2);
        }
        if (c == '(' or c == '[' or c == '{') {
            switch (try self.lexOpenerOrPunct(c)) {
                .token => |tok| return tok,
                else => {},
            }
        }
        if (c == ')' or c == ']' or c == '}') {
            return self.syntaxFail(start, "Unexpected closing bracket in ellipse");
        }
        var end = start + 1;
        while (end < self.src.len) {
            const ch = self.src[end];
            if (isTextStop(ch)) break;
            if ((ch == '-' or ch == '/') and end + 1 < self.src.len and
                self.src[end + 1] == ')') break;
            end += 1;
        }
        return self.token(.text, start, end);
    }

    fn lexTrapText(self: *Lexer) Error!?Token {
        if (self.pos >= self.src.len) return self.token(.eof, self.src.len, self.src.len);
        const start = self.pos;
        const c = self.src[start];
        if (c == '"') {
            try self.quote();
            return null;
        }
        if ((c == '~' or isSpace(c)) and scanInvisible(self.src, start) != null) {
            return self.token(.link, start, scanInvisible(self.src, start).?);
        }
        const nxt = if (start + 1 < self.src.len) self.src[start + 1] else 0;
        if (c == '\\' and nxt == ']') {
            self.pop();
            return self.token(.trap_end, start, start + 2);
        }
        if (c == '/' and nxt == ']') {
            self.pop();
            return self.token(.inv_trap_end, start, start + 2);
        }
        if (c == '(' or c == '[' or c == '{') {
            switch (try self.lexOpenerOrPunct(c)) {
                .token => |tok| return tok,
                else => {},
            }
        }
        if (c == ')' or c == ']' or c == '}') {
            return self.syntaxFail(start, "Unexpected closing bracket in trap");
        }
        var end = start + 1;
        while (end < self.src.len) {
            const ch = self.src[end];
            if (ch == '"' or ch == '(' or ch == ')' or ch == '[' or ch == ']' or
                ch == '{' or ch == '}') break;
            if ((ch == '\\' or ch == '/') and end + 1 < self.src.len and
                self.src[end + 1] == ']') break;
            end += 1;
        }
        return self.token(.text, start, end);
    }

    fn lexEdgeText(self: *Lexer, mode: LinkMode) Error!?Token {
        if (self.pos >= self.src.len) return self.token(.eof, self.src.len, self.src.len);
        const start = self.pos;
        const c = self.src[start];
        if (c == '"') {
            try self.quote();
            return null;
        }
        if (scanEndLink(self.src, start, mode)) |end| {
            self.pop();
            return self.token(.link, start, end);
        }
        var end = start + 1;
        while (end < self.src.len) {
            const ch = self.src[end];
            if (ch == '"') break;
            if (couldStartLink(ch, mode) and scanEndLink(self.src, end, mode) != null) break;
            end += 1;
        }
        return self.token(.edge_text, start, end);
    }

    fn lexClick(self: *Lexer) Error!?Token {
        if (self.pos >= self.src.len) return self.token(.eof, self.src.len, self.src.len);
        const start = self.pos;
        const c = self.src[start];
        if (c == '"') {
            try self.quote();
            return null;
        }
        if (isSpace(c)) {
            self.pop();
            self.pos = start + 1;
            return null;
        }
        var end = start + 1;
        while (end < self.src.len and !isSpace(self.src[end])) end += 1;
        return self.token(.click_id, start, end);
    }

    fn lexCallbackName(self: *Lexer) Error!?Token {
        if (self.pos >= self.src.len) return self.token(.eof, self.src.len, self.src.len);
        const start = self.pos;
        if (self.src[start] != '(') {
            var end = start + 1;
            while (end < self.src.len and self.src[end] != '(') end += 1;
            return self.token(.callback_name, start, end);
        }
        var p = start + 1;
        while (p < self.src.len and isSpace(self.src[p])) p += 1;
        if (p < self.src.len and self.src[p] == ')') {
            self.pop();
            self.pos = p + 1;
            return null;
        }
        self.pop();
        self.state = .callback_args;
        self.pos = start + 1;
        return null;
    }

    fn lexCallbackArgs(self: *Lexer) Error!?Token {
        if (self.pos >= self.src.len) return self.token(.eof, self.src.len, self.src.len);
        const start = self.pos;
        if (self.src[start] == ')') {
            self.pop();
            self.pos = start + 1;
            return null;
        }
        var end = start + 1;
        while (end < self.src.len and self.src[end] != ')') end += 1;
        return self.token(.callback_args, start, end);
    }

    fn lexShapeData(self: *Lexer) Error!?Token {
        if (self.pos >= self.src.len) return self.syntaxFail(self.pos, "Unterminated shape data");
        const start = self.pos;
        const c = self.src[start];
        if (c == '"') {
            try self.push(.shape_data_str);
            return self.token(.shape_data, start, start + 1);
        }
        if (c == '}') {
            self.pop();
            self.pos = start + 1;
            return null;
        }
        var end = start + 1;
        while (end < self.src.len and self.src[end] != '}' and self.src[end] != '"') end += 1;
        return self.token(.shape_data, start, end);
    }

    fn lexShapeDataStr(self: *Lexer) Error!?Token {
        if (self.pos >= self.src.len) {
            return self.syntaxFail(self.pos, "Unterminated shape data string");
        }
        const start = self.pos;
        if (self.src[start] == '"') {
            self.pop();
            return self.token(.shape_data, start, start + 1);
        }
        var end = start + 1;
        while (end < self.src.len and self.src[end] != '"') end += 1;
        const raw = self.src[start..end];
        if (mem.findScalar(u8, raw, '\n') == null) return self.token(.shape_data, start, end);
        const rewritten = try self.rewriteShapeNewlines(raw);
        self.pos = end;
        return .{ .kind = .shape_data, .text = rewritten, .start = start };
    }

    fn rewriteShapeNewlines(self: *Lexer, raw: []const u8) Error![]const u8 {
        var out: ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == '\n') {
                try out.appendSlice(self.arena, "<br/>");
                i += 1;
                while (i < raw.len and isSpace(raw[i])) i += 1;
            } else {
                try out.append(self.arena, raw[i]);
                i += 1;
            }
        }
        const value = try out.toOwnedSlice(self.arena);
        return value;
    }
};

fn utf8Len(lead: u8) usize {
    if (lead < 0x80) return 1;
    if (lead < 0xC0) return 1;
    if (lead < 0xE0) return 2;
    if (lead < 0xF0) return 3;
    return 4;
}

fn isTextStop(c: u8) bool {
    return c == '[' or c == ']' or c == '(' or c == ')' or c == '{' or c == '}' or
        c == '|' or c == '"';
}

fn lineHasDirection(line: []const u8, code: []const u8) bool {
    var off: usize = 0;
    while (mem.findPos(u8, line, off, "direction")) |idx| {
        var j = idx + "direction".len;
        var saw_space = false;
        while (j < line.len and isSpace(line[j])) {
            j += 1;
            saw_space = true;
        }
        if (saw_space and j + code.len <= line.len and mem.eql(u8, line[j .. j + code.len], code)) {
            return true;
        }
        off = idx + 1;
    }
    return false;
}

fn couldStartLink(c: u8, mode: LinkMode) bool {
    if (isSpace(c)) return true;
    return switch (mode) {
        .normal => c == '-' or c == 'x' or c == 'o' or c == '<',
        .thick => c == '=' or c == 'x' or c == 'o' or c == '<',
        .dotted => c == '.' or c == '-' or c == 'x' or c == 'o' or c == '<',
    };
}

fn skipWs(src: []const u8, start: usize) usize {
    var p = start;
    while (p < src.len and isSpace(src[p])) p += 1;
    return p;
}

fn scanEndLink(src: []const u8, start: usize, mode: LinkMode) ?usize {
    var p = skipWs(src, start);
    if (p < src.len and (src[p] == 'x' or src[p] == 'o' or src[p] == '<')) p += 1;
    switch (mode) {
        .normal => {
            var dashes: usize = 0;
            while (p < src.len and src[p] == '-') {
                p += 1;
                dashes += 1;
            }
            if (dashes < 2) return null;
            if (p < src.len and (src[p] == 'x' or src[p] == 'o' or src[p] == '>')) {
                p += 1;
            } else if (dashes < 3) {
                return null;
            }
        },
        .thick => {
            var eqs: usize = 0;
            while (p < src.len and src[p] == '=') {
                p += 1;
                eqs += 1;
            }
            if (eqs < 2) return null;
            if (p < src.len and (src[p] == 'x' or src[p] == 'o' or src[p] == '>')) {
                p += 1;
            } else if (eqs < 3) {
                return null;
            }
        },
        .dotted => {
            if (p < src.len and src[p] == '-') p += 1;
            var dots: usize = 0;
            while (p < src.len and src[p] == '.') {
                p += 1;
                dots += 1;
            }
            if (dots == 0) return null;
            if (p >= src.len or src[p] != '-') return null;
            p += 1;
            if (p < src.len and (src[p] == 'x' or src[p] == 'o' or src[p] == '>')) p += 1;
        },
    }
    return skipWs(src, p);
}

fn scanStartLink(src: []const u8, start: usize, mode: LinkMode) ?usize {
    var p = skipWs(src, start);
    if (p < src.len and (src[p] == 'x' or src[p] == 'o' or src[p] == '<')) p += 1;
    switch (mode) {
        .normal => {
            if (p + 1 >= src.len or src[p] != '-' or src[p + 1] != '-') return null;
            p += 2;
        },
        .thick => {
            if (p + 1 >= src.len or src[p] != '=' or src[p + 1] != '=') return null;
            p += 2;
        },
        .dotted => {
            if (p + 1 >= src.len or src[p] != '-' or src[p + 1] != '.') return null;
            p += 2;
        },
    }
    return skipWs(src, p);
}

fn scanInvisible(src: []const u8, start: usize) ?usize {
    var p = skipWs(src, start);
    var tildes: usize = 0;
    while (p < src.len and src[p] == '~') {
        p += 1;
        tildes += 1;
    }
    if (tildes < 3) return null;
    return skipWs(src, p);
}

const Range = struct { start: u32, end: u32 };

const Text = struct { text: []const u8, label_type: LabelType };

const MetaBlob = struct { raw: []const u8, offset: usize };

const LinkInfo = struct {
    kind: ArrowKind,
    stroke: Stroke,
    length: u8,
    id: ?[]const u8 = null,
    text: ?Text = null,
};

pub const PairKey = struct { start: []const u8, end: []const u8 };

const PairContext = struct {
    pub fn hash(_: PairContext, key: PairKey) u64 {
        var h: std.hash.Wyhash = .init(0);
        h.update(key.start);
        h.update("\x00");
        h.update(key.end);
        return h.final();
    }

    pub fn eql(_: PairContext, a: PairKey, b: PairKey) bool {
        return mem.eql(u8, a.start, b.start) and mem.eql(u8, a.end, b.end);
    }
};

const Frame = struct {
    id: ?[]const u8,
    title: []const u8,
    title_label_type: LabelType,
    ids: ArrayList([]const u8) = .empty,
    dir_raw: ?[]const u8 = null,
};

const Join = struct {
    arena: Allocator,
    buf: ArrayList(u8) = .empty,
    span_ptr: [*]const u8 = undefined,
    span_len: usize = 0,
    started: bool = false,
    contiguous: bool = true,

    fn add(self: *Join, piece: []const u8) Error!void {
        if (piece.len == 0) return;
        if (!self.started) {
            self.span_ptr = piece.ptr;
            self.span_len = piece.len;
            self.started = true;
            return;
        }
        if (self.contiguous and piece.ptr == self.span_ptr + self.span_len) {
            self.span_len += piece.len;
            return;
        }
        if (self.contiguous) {
            self.contiguous = false;
            try self.buf.appendSlice(self.arena, self.span_ptr[0..self.span_len]);
        }
        try self.buf.appendSlice(self.arena, piece);
    }

    fn finish(self: *Join) Error![]const u8 {
        if (!self.started) return "";
        if (self.contiguous) return self.span_ptr[0..self.span_len];
        return self.buf.toOwnedSlice(self.arena);
    }
};

const MetaReader = struct {
    arena: Allocator,
    raw: []const u8,
    pos: usize = 0,

    fn isSeparator(c: u8) bool {
        return isHorizSpace(c) or c == '\n' or c == '\r' or c == ',';
    }

    fn skip(self: *MetaReader) void {
        while (self.pos < self.raw.len and isSeparator(self.raw[self.pos])) self.pos += 1;
    }

    fn readAll(self: *MetaReader) Error![]const MetaEntry {
        var list: ArrayList(MetaEntry) = .empty;
        while (true) {
            self.skip();
            if (self.pos >= self.raw.len) break;
            const key = try self.readKey();
            const value = try self.readValue();
            try list.append(self.arena, .{ .key = key, .value = value });
        }
        const value = try list.toOwnedSlice(self.arena);
        return value;
    }

    fn readKey(self: *MetaReader) Error![]const u8 {
        const start = self.pos;
        while (self.pos < self.raw.len and
            self.raw[self.pos] != ':' and self.raw[self.pos] != '\n')
        {
            self.pos += 1;
        }
        if (self.pos >= self.raw.len or self.raw[self.pos] != ':') return error.SyntaxError;
        const key = mem.trim(u8, self.raw[start..self.pos], " \t\r");
        if (key.len == 0) return error.SyntaxError;
        self.pos += 1;
        while (self.pos < self.raw.len and isHorizSpace(self.raw[self.pos])) self.pos += 1;
        return key;
    }

    fn readValue(self: *MetaReader) Error!MetaValue {
        if (self.pos >= self.raw.len) return .{ .string = "" };
        const c = self.raw[self.pos];
        if (c == '|') return self.readBlockScalar();
        if (c == '"' or c == '\'') return self.readQuoted(c);
        return self.readPlain();
    }

    fn readQuoted(self: *MetaReader, quote_char: u8) Error!MetaValue {
        self.pos += 1;
        const start = self.pos;
        while (self.pos < self.raw.len and self.raw[self.pos] != quote_char) self.pos += 1;
        if (self.pos >= self.raw.len) return error.SyntaxError;
        const content = self.raw[start..self.pos];
        self.pos += 1;
        return .{ .string = content };
    }

    fn readPlain(self: *MetaReader) MetaValue {
        const start = self.pos;
        while (self.pos < self.raw.len and
            self.raw[self.pos] != ',' and self.raw[self.pos] != '\n')
        {
            self.pos += 1;
        }
        const text = mem.trim(u8, self.raw[start..self.pos], " \t\r");
        if (mem.eql(u8, text, "true")) return .{ .boolean = true };
        if (mem.eql(u8, text, "false")) return .{ .boolean = false };
        if (parseMetaNumber(text)) |n| return .{ .number = n };
        return .{ .string = text };
    }

    fn readBlockScalar(self: *MetaReader) Error!MetaValue {
        self.pos += 1;
        while (self.pos < self.raw.len and isHorizSpace(self.raw[self.pos])) self.pos += 1;
        if (self.pos < self.raw.len and self.raw[self.pos] == '\r') self.pos += 1;
        if (self.pos < self.raw.len and self.raw[self.pos] != '\n') return error.SyntaxError;
        if (self.pos < self.raw.len) self.pos += 1;
        const indent = self.blockIndent() orelse return .{ .string = "" };
        var out: ArrayList(u8) = .empty;
        while (self.pos < self.raw.len) {
            const line_end = mem.findScalarPos(u8, self.raw, self.pos, '\n') orelse self.raw.len;
            const line = self.raw[self.pos..line_end];
            const stripped = mem.trimStart(u8, line, " \t");
            if (stripped.len > 0 and line.len - stripped.len < indent) break;
            if (stripped.len == 0 and line.len < indent) break;
            const content = if (line.len > indent) line[indent..] else "";
            try out.appendSlice(self.arena, content);
            if (line_end < self.raw.len) try out.append(self.arena, '\n');
            self.pos = if (line_end < self.raw.len) line_end + 1 else self.raw.len;
        }
        while (out.items.len > 1 and out.items[out.items.len - 1] == '\n' and
            out.items[out.items.len - 2] == '\n')
        {
            _ = out.pop();
        }
        return .{ .string = try out.toOwnedSlice(self.arena) };
    }

    fn blockIndent(self: *MetaReader) ?usize {
        var scan = self.pos;
        while (scan < self.raw.len) {
            const line_end = mem.findScalarPos(u8, self.raw, scan, '\n') orelse self.raw.len;
            const line = self.raw[scan..line_end];
            const stripped = mem.trimStart(u8, line, " \t");
            if (stripped.len > 0) return line.len - stripped.len;
            scan = if (line_end < self.raw.len) line_end + 1 else self.raw.len;
        }
        return null;
    }
};

fn parseMetaNumber(text: []const u8) ?f64 {
    if (text.len == 0) return null;
    const first = text[0];
    if (!((first >= '0' and first <= '9') or first == '-' or first == '+')) return null;
    const value = std.fmt.parseFloat(f64, text) catch return null;
    if (!std.math.isFinite(value)) return null;
    return value;
}

const Parser = struct {
    arena: Allocator,
    src: []const u8,
    diag: ?*Diagnostics,
    options: Options,
    lex: Lexer,
    peeked: ?Token = null,
    direction: Direction = .TB,
    vertices: ArrayList(Vertex) = .empty,
    vertex_index: StringMap(u32) = .empty,
    edges: ArrayList(Edge) = .empty,
    edge_index: StringMap(u32) = .empty,
    pairs: std.HashMapUnmanaged(PairKey, u32, PairContext, 80) = .empty,
    subgraphs: ArrayList(Subgraph) = .empty,
    subgraph_index: StringMap(u32) = .empty,
    classes: ArrayList(ClassDef) = .empty,
    class_index: StringMap(u32) = .empty,
    tooltips: ArrayList(Tooltip) = .empty,
    tooltip_index: StringMap(u32) = .empty,
    clicks: ArrayList(Click) = .empty,
    click_index: StringMap(u32) = .empty,
    member_set: StringMap(void) = .empty,
    frames: ArrayList(Frame) = .empty,
    sub_decl_counter: u32 = 0,
    acc_title: ?[]const u8 = null,
    acc_description: ?[]const u8 = null,
    default_interpolate: ?[]const u8 = null,
    default_link_style: []const []const u8 = &.{},
    ids_buf: ArrayList([]const u8) = .empty,
    groups_buf: ArrayList(Range) = .empty,

    fn next(self: *Parser) Error!Token {
        if (self.peeked) |tok| {
            self.peeked = null;
            return tok;
        }
        return self.lex.next();
    }

    fn peek(self: *Parser) Error!Token {
        if (self.peeked) |tok| return tok;
        const tok = try self.lex.next();
        self.peeked = tok;
        return tok;
    }

    fn failAt(self: *Parser, offset: usize, message: []const u8) Error {
        fillDiagnostic(self.diag, self.src, offset, message);
        return error.SyntaxError;
    }

    fn failExpect(self: *Parser, tok: Token, expected: []const u8) Error {
        if (self.diag) |d| {
            const msg = self.arena.print(
                "Expecting '{s}', got '{s}'",
                .{ expected, kindName(tok.kind) },
            ) catch "Syntax error";
            fillDiagnostic(d, self.src, tok.start, msg);
        }
        return error.SyntaxError;
    }

    fn failCustom(
        self: *Parser,
        err: Error,
        offset: usize,
        comptime fmt: []const u8,
        args: anytype,
    ) Error {
        if (self.diag) |d| {
            const msg = self.arena.print(fmt, args) catch "Error";
            fillDiagnostic(d, self.src, offset, msg);
        }
        return err;
    }

    fn expectKind(self: *Parser, kind: Kind) Error!Token {
        const tok = try self.next();
        if (tok.kind != kind) return self.failExpect(tok, kindName(kind));
        return tok;
    }

    fn skipSpaces(self: *Parser) Error!void {
        while ((try self.peek()).kind == .space) _ = try self.next();
    }

    fn expectSeparator(self: *Parser) Error!void {
        const tok = try self.peek();
        switch (tok.kind) {
            .newline, .semi => {
                _ = try self.next();
            },
            .eof => {},
            else => return self.failExpect(tok, "SEMI', 'NEWLINE', 'EOF"),
        }
    }

    fn parseHeader(self: *Parser) Error!void {
        while (true) {
            const tok = try self.peek();
            switch (tok.kind) {
                .space, .newline => _ = try self.next(),
                .graph => {
                    _ = try self.next();
                    break;
                },
                else => return self.failExpect(tok, "GRAPH"),
            }
        }
        const tok = try self.next();
        switch (tok.kind) {
            .nodir => self.direction = .TB,
            .dir => {
                self.direction = Direction.fromRaw(tok.text) orelse
                    return self.failAt(tok.start, "Invalid direction");
                try self.parseFirstStmtSeparator();
            },
            else => return self.failExpect(tok, "DIR"),
        }
    }

    fn parseFirstStmtSeparator(self: *Parser) Error!void {
        const sep = try self.peek();
        switch (sep.kind) {
            .semi, .newline => _ = try self.next(),
            .eof => {},
            .space => {
                _ = try self.next();
                const nl = try self.peek();
                if (nl.kind == .newline) {
                    _ = try self.next();
                } else if (nl.kind != .eof) {
                    return self.failExpect(nl, "NEWLINE");
                }
            },
            else => return self.failExpect(sep, "NEWLINE"),
        }
    }

    fn parseDocument(self: *Parser) Error!void {
        while (true) {
            const tok = try self.peek();
            switch (tok.kind) {
                .eof => break,
                .newline, .semi, .space => _ = try self.next(),
                .end => {
                    if (self.frames.items.len == 0) break;
                    _ = try self.next();
                    try self.closeSubgraph();
                },
                .subgraph => try self.parseSubgraphHeader(),
                else => try self.parseStatement(),
            }
        }
        if (self.frames.items.len != 0) {
            return self.failAt(self.src.len, "Expecting 'end', got 'EOF'");
        }
    }

    fn parseStatement(self: *Parser) Error!void {
        const tok = try self.peek();
        switch (tok.kind) {
            .style => try self.parseStyleStatement(),
            .linkstyle => try self.parseLinkStyleStatement(),
            .classdef => try self.parseClassDefStatement(),
            .class => try self.parseClassStatement(),
            .click_id => try self.parseClickStatement(),
            .acc_title => try self.parseAccTitle(),
            .acc_descr => try self.parseAccDescr(),
            .acc_descr_multiline_value => {
                _ = try self.next();
                self.acc_description = try self.normalizeAccDescription(tok.text);
            },
            .direction_tb, .direction_bt, .direction_rl, .direction_lr, .direction_td => {
                try self.parseDirectionStatement(tok);
            },
            else => {
                if (!isIdStart(tok.kind)) return self.failExpect(tok, "statement");
                try self.parseVertexStatement();
                try self.expectSeparator();
            },
        }
    }

    fn parseDirectionStatement(self: *Parser, tok: Token) Error!void {
        _ = try self.next();
        if (self.frames.items.len == 0) return;
        const frame = &self.frames.items[self.frames.items.len - 1];
        frame.dir_raw = switch (tok.kind) {
            .direction_tb => "TB",
            .direction_bt => "BT",
            .direction_rl => "RL",
            .direction_lr => "LR",
            .direction_td => "TD",
            else => unreachable,
        };
    }

    fn parseAccTitle(self: *Parser) Error!void {
        _ = try self.next();
        const val = try self.next();
        if (val.kind != .acc_title_value) return self.failExpect(val, "acc_title_value");
        self.acc_title = mem.trim(u8, val.text, " \t\r\n");
    }

    fn parseAccDescr(self: *Parser) Error!void {
        _ = try self.next();
        const val = try self.next();
        if (val.kind != .acc_descr_value) return self.failExpect(val, "acc_descr_value");
        self.acc_description = mem.trim(u8, val.text, " \t\r\n");
    }

    fn normalizeAccDescription(self: *Parser, raw: []const u8) Error![]const u8 {
        const trimmed = mem.trim(u8, raw, " \t\r\n");
        if (mem.findScalar(u8, trimmed, '\n') == null) return trimmed;
        var out: ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < trimmed.len) {
            const c = trimmed[i];
            if (c == '\n') {
                try out.append(self.arena, '\n');
                i += 1;
                while (i < trimmed.len and isSpace(trimmed[i])) i += 1;
            } else {
                try out.append(self.arena, c);
                i += 1;
            }
        }
        const value = try out.toOwnedSlice(self.arena);
        return value;
    }

    fn parseSubgraphHeader(self: *Parser) Error!void {
        _ = try self.next();
        const sp = try self.peek();
        if (sp.kind != .space) return self.failExpect(sp, "SPACE");
        _ = try self.next();
        const raw = try self.parseTextNoTags();
        var title_text = raw.text;
        var title_type = raw.label_type;
        var bracket = false;
        if ((try self.peek()).kind == .sqs) {
            bracket = true;
            _ = try self.next();
            const bt = try self.parseText();
            title_text = bt.text;
            title_type = bt.label_type;
            _ = try self.expectKind(.sqe);
        }
        try self.skipSpaces();
        const sep = try self.peek();
        if (sep.kind == .newline or sep.kind == .semi) {
            _ = try self.next();
        } else if (sep.kind != .eof) {
            return self.failExpect(sep, "NEWLINE");
        }
        var id: ?[]const u8 = mem.trim(u8, raw.text, " \t\r\n");
        if (!bracket and containsWhitespace(raw.text)) {
            id = null;
        } else if (id) |v| {
            if (v.len == 0) return self.failAt(sp.start, "Missing subgraph id");
        }
        const frame: Frame = .{
            .id = id,
            .title = mem.trim(u8, title_text, " \t\r\n"),
            .title_label_type = title_type,
        };
        try self.frames.append(self.arena, frame);
    }

    fn closeSubgraph(self: *Parser) Error!void {
        const frame = self.frames.pop() orelse return;
        const ordinal = self.sub_decl_counter;
        self.sub_decl_counter += 1;
        const id = frame.id orelse try self.arena.print("subGraph{d}", .{ordinal});
        var kept: ArrayList([]const u8) = .empty;
        for (frame.ids.items) |node_id| {
            if (node_id.len == 0) continue;
            if (mem.eql(u8, node_id, id)) continue;
            if (self.member_set.contains(node_id)) continue;
            try self.member_set.put(self.arena, node_id, {});
            try kept.append(self.arena, node_id);
        }
        if (self.subgraph_index.get(id)) |idx| {
            const sg = &self.subgraphs.items[idx];
            sg.nodes = try concatStrings(self.arena, sg.nodes, kept.items);
        } else {
            var sg: Subgraph = .empty;
            sg.id = id;
            sg.title = frame.title;
            sg.label_type = frame.title_label_type;
            sg.nodes = try kept.toOwnedSlice(self.arena);
            sg.dir = frame.dir_raw;
            const idx: u32 = @intCast(self.subgraphs.items.len);
            try self.subgraphs.append(self.arena, sg);
            try self.subgraph_index.put(self.arena, id, idx);
        }
        if (self.frames.items.len > 0) {
            const parent = &self.frames.items[self.frames.items.len - 1];
            try parent.ids.append(self.arena, id);
        }
    }

    fn parseVertexStatement(self: *Parser) Error!void {
        self.ids_buf.clearRetainingCapacity();
        self.groups_buf.clearRetainingCapacity();
        var stmt = try self.parseNodeGroup();
        try self.groups_buf.append(self.arena, stmt);
        while (true) {
            const t = try self.peek();
            if (t.kind != .link and t.kind != .start_link and t.kind != .link_id) break;
            const info = try self.parseLink();
            const next_range = try self.parseNodeGroup();
            try self.addLink(stmt, next_range, info);
            stmt = next_range;
            try self.groups_buf.append(self.arena, next_range);
        }
        if (self.frames.items.len == 0) return;
        const frame = &self.frames.items[self.frames.items.len - 1];
        var gi: usize = self.groups_buf.items.len;
        while (gi > 0) {
            gi -= 1;
            const r = self.groups_buf.items[gi];
            const from: usize = r.start;
            const to: usize = r.end;
            try frame.ids.appendSlice(self.arena, self.ids_buf.items[from..to]);
        }
    }

    fn parseNodeGroup(self: *Parser) Error!Range {
        const start: u32 = @intCast(self.ids_buf.items.len);
        while (true) {
            const id = try self.parseStyledVertex();
            try self.ids_buf.append(self.arena, id);
            if ((try self.peek()).kind == .shape_data) {
                const blob = try self.parseShapeDataBlob();
                try self.addVertex(id, null, null, null, null, blob);
            }
            if ((try self.peek()).kind != .space) break;
            try self.skipSpaces();
            if ((try self.peek()).kind != .amp) break;
            _ = try self.next();
            const sp = try self.peek();
            if (sp.kind != .space) return self.failExpect(sp, "SPACE");
            try self.skipSpaces();
        }
        return .{ .start = start, .end = @intCast(self.ids_buf.items.len) };
    }

    fn parseStyledVertex(self: *Parser) Error![]const u8 {
        const id = try self.parseVertex();
        if ((try self.peek()).kind == .style_separator) {
            _ = try self.next();
            const class_names = try self.parseIdString();
            try self.applyClass(id, class_names);
        }
        return id;
    }

    fn parseVertex(self: *Parser) Error![]const u8 {
        const id = try self.parseIdString();
        const tok = try self.peek();
        switch (tok.kind) {
            .sqs,
            .doublecircle_start,
            .ellipse_start,
            .stadium_start,
            .subroutine_start,
            .cylinder_start,
            .tagend,
            => {
                try self.parseSimpleShape(id, tok.kind);
            },
            .ps => try self.parseParenShape(id),
            .vertex_with_props_start => try self.parsePropsShape(id),
            .diamond_start => try self.parseBraceShape(id),
            .trap_start, .inv_trap_start => try self.parseTrapShape(id, tok.kind),
            else => try self.addVertex(id, null, null, null, null, null),
        }
        return id;
    }

    fn parseSimpleShape(self: *Parser, id: []const u8, open_kind: Kind) Error!void {
        _ = try self.next();
        const label = try self.parseText();
        const close_kind: Kind = switch (open_kind) {
            .sqs => .sqe,
            .tagend => .sqe,
            .doublecircle_start => .doublecircle_end,
            .ellipse_start => .ellipse_end,
            .stadium_start => .stadium_end,
            .subroutine_start => .subroutine_end,
            .cylinder_start => .cylinder_end,
            else => unreachable,
        };
        const type_name: []const u8 = switch (open_kind) {
            .sqs => "square",
            .tagend => "odd",
            .doublecircle_start => "doublecircle",
            .ellipse_start => "ellipse",
            .stadium_start => "stadium",
            .subroutine_start => "subroutine",
            .cylinder_start => "cylinder",
            else => unreachable,
        };
        _ = try self.expectKind(close_kind);
        try self.addVertex(id, label, type_name, null, null, null);
    }

    fn parseParenShape(self: *Parser, id: []const u8) Error!void {
        _ = try self.next();
        var is_circle = false;
        if ((try self.peek()).kind == .ps) {
            _ = try self.next();
            is_circle = true;
        }
        const label = try self.parseText();
        _ = try self.expectKind(.pe);
        if (is_circle) _ = try self.expectKind(.pe);
        const type_name: []const u8 = if (is_circle) "circle" else "round";
        try self.addVertex(id, label, type_name, null, null, null);
    }

    fn parseBraceShape(self: *Parser, id: []const u8) Error!void {
        _ = try self.next();
        var hexagon = false;
        if ((try self.peek()).kind == .diamond_start) {
            _ = try self.next();
            hexagon = true;
        }
        const label = try self.parseText();
        _ = try self.expectKind(.diamond_stop);
        if (hexagon) _ = try self.expectKind(.diamond_stop);
        const type_name: []const u8 = if (hexagon) "hexagon" else "diamond";
        try self.addVertex(id, label, type_name, null, null, null);
    }

    fn parseTrapShape(self: *Parser, id: []const u8, open_kind: Kind) Error!void {
        _ = try self.next();
        const label = try self.parseText();
        const nxt = try self.peek();
        var type_name: []const u8 = undefined;
        if (open_kind == .trap_start) {
            if (nxt.kind == .inv_trap_end) {
                _ = try self.next();
                type_name = "lean_right";
            } else {
                _ = try self.expectKind(.trap_end);
                type_name = "trapezoid";
            }
        } else {
            if (nxt.kind == .trap_end) {
                _ = try self.next();
                type_name = "lean_left";
            } else {
                _ = try self.expectKind(.inv_trap_end);
                type_name = "inv_trapezoid";
            }
        }
        try self.addVertex(id, label, type_name, null, null, null);
    }

    fn parsePropsShape(self: *Parser, id: []const u8) Error!void {
        _ = try self.next();
        const field = try self.expectKind(.node_string);
        _ = try self.expectKind(.colon);
        const value = try self.expectKind(.node_string);
        _ = try self.expectKind(.pipe);
        const label = try self.parseText();
        _ = try self.expectKind(.sqe);
        const prop: Prop = .{ .field = field.text, .value = value.text };
        try self.addVertex(id, label, "rect", null, prop, null);
    }

    fn parseShapeDataBlob(self: *Parser) Error!MetaBlob {
        var join: Join = .{ .arena = self.arena };
        var offset: usize = 0;
        var saw = false;
        while (true) {
            const tok = try self.peek();
            if (tok.kind != .shape_data) break;
            _ = try self.next();
            if (!saw) offset = tok.start;
            saw = true;
            try join.add(tok.text);
        }
        if (!saw) {
            const tok = try self.peek();
            return self.failExpect(tok, "SHAPE_DATA");
        }
        return .{ .raw = try join.finish(), .offset = offset };
    }

    fn parseIdString(self: *Parser) Error![]const u8 {
        const first = try self.peek();
        if (!isIdToken(first.kind)) return self.failExpect(first, "NODE_STRING");
        var join: Join = .{ .arena = self.arena };
        while (true) {
            const tok = try self.peek();
            if (!isIdToken(tok.kind)) break;
            _ = try self.next();
            try join.add(tok.text);
        }
        const value = try join.finish();
        return value;
    }

    fn parseAlphaNum(self: *Parser) Error![]const u8 {
        const first = try self.peek();
        if (!isAlphaNumToken(first.kind)) return self.failExpect(first, "NODE_STRING");
        var join: Join = .{ .arena = self.arena };
        while (true) {
            const tok = try self.peek();
            if (!isAlphaNumToken(tok.kind)) break;
            _ = try self.next();
            try join.add(tok.text);
        }
        const value = try join.finish();
        return value;
    }

    fn parseText(self: *Parser) Error!Text {
        const first = try self.peek();
        if (first.kind == .str) {
            _ = try self.next();
            return .{ .text = first.text, .label_type = .string };
        }
        if (first.kind == .md_str) {
            _ = try self.next();
            return .{ .text = first.text, .label_type = .markdown };
        }
        if (!isTextToken(first.kind)) {
            return self.failExpect(
                first,
                "TEXT', 'TAGSTART', 'TAGEND', 'UNICODE_TEXT', 'STR', 'MD_STR",
            );
        }
        var join: Join = .{ .arena = self.arena };
        while (true) {
            const tok = try self.peek();
            if (!isTextToken(tok.kind)) break;
            _ = try self.next();
            try join.add(tok.text);
        }
        return .{ .text = try join.finish(), .label_type = .text };
    }

    fn parseTextNoTags(self: *Parser) Error!Text {
        const first = try self.peek();
        if (first.kind == .str) {
            _ = try self.next();
            return .{ .text = first.text, .label_type = .text };
        }
        if (first.kind == .md_str) {
            _ = try self.next();
            return .{ .text = first.text, .label_type = .markdown };
        }
        if (!isNoTagsToken(first.kind)) return self.failExpect(first, "NODE_STRING");
        var join: Join = .{ .arena = self.arena };
        while (true) {
            const tok = try self.peek();
            if (!isNoTagsToken(tok.kind)) break;
            _ = try self.next();
            try join.add(tok.text);
        }
        return .{ .text = try join.finish(), .label_type = .text };
    }

    fn parseEdgeText(self: *Parser) Error!Text {
        const first = try self.peek();
        if (first.kind == .str) {
            _ = try self.next();
            return .{ .text = first.text, .label_type = .string };
        }
        if (first.kind == .md_str) {
            _ = try self.next();
            return .{ .text = first.text, .label_type = .markdown };
        }
        if (first.kind != .edge_text and first.kind != .unicode_text) {
            return self.failExpect(first, "EDGE_TEXT");
        }
        var join: Join = .{ .arena = self.arena };
        while (true) {
            const tok = try self.peek();
            if (tok.kind != .edge_text and tok.kind != .unicode_text) break;
            _ = try self.next();
            try join.add(tok.text);
        }
        return .{ .text = try join.finish(), .label_type = .text };
    }

    fn parseLink(self: *Parser) Error!LinkInfo {
        var user_id: ?[]const u8 = null;
        if ((try self.peek()).kind == .link_id) {
            const id_tok = try self.next();
            user_id = id_tok.text;
        }
        const tok = try self.peek();
        if (tok.kind == .link) {
            _ = try self.next();
            var info = destructEndLink(tok.text) orelse
                return self.failAt(tok.start, "Invalid link");
            info.id = user_id;
            if ((try self.peek()).kind == .pipe) {
                _ = try self.next();
                const label = try self.parseText();
                _ = try self.expectKind(.pipe);
                info.text = label;
                if ((try self.peek()).kind == .space) _ = try self.next();
            }
            return info;
        }
        if (tok.kind == .start_link) {
            _ = try self.next();
            const label = try self.parseEdgeText();
            const close = try self.next();
            if (close.kind != .link) return self.failExpect(close, "LINK");
            var info = destructStartEndLink(close.text, tok.text) orelse
                return self.failAt(close.start, "Invalid link");
            info.text = label;
            info.id = user_id;
            return info;
        }
        return self.failExpect(tok, "LINK");
    }

    fn addLink(self: *Parser, starts: Range, ends: Range, info: LinkInfo) Error!void {
        const from: usize = starts.start;
        const from_end: usize = starts.end;
        const to: usize = ends.start;
        const to_end: usize = ends.end;
        const start_items = self.ids_buf.items[from..from_end];
        const end_items = self.ids_buf.items[to..to_end];
        const last_start = start_items[start_items.len - 1];
        const first_end = end_items[0];
        for (start_items) |s| {
            for (end_items) |e| {
                const matches = mem.eql(u8, s, last_start) and mem.eql(u8, e, first_end);
                try self.addSingleLink(s, e, info, if (matches) info.id else null);
            }
        }
    }

    fn addSingleLink(
        self: *Parser,
        start: []const u8,
        end: []const u8,
        info: LinkInfo,
        user_id: ?[]const u8,
    ) Error!void {
        if (self.edges.items.len >= self.options.max_edges) {
            return self.failCustom(
                error.EdgeLimitExceeded,
                0,
                "Edge limit exceeded. The limit is {d}.",
                .{self.options.max_edges},
            );
        }
        const pair_key: PairKey = .{ .start = start, .end = end };
        const pair_slot = try self.pairs.getOrPut(self.arena, pair_key);
        if (!pair_slot.found_existing) pair_slot.value_ptr.* = 0;
        const count = pair_slot.value_ptr.*;
        pair_slot.value_ptr.* = count + 1;
        var id: []const u8 = undefined;
        var user_defined = false;
        if (user_id) |uid| {
            if (uid.len > 0 and self.edge_index.get(uid) == null) {
                id = uid;
                user_defined = true;
            }
        }
        if (!user_defined) {
            const counter: u32 = if (count == 0) 0 else count + 1;
            id = try syntheticEdgeId(self.arena, start, end, counter);
        }
        var edge: Edge = .empty;
        edge.id = id;
        edge.is_user_defined_id = user_defined;
        edge.start = start;
        edge.end = end;
        edge.kind = info.kind;
        edge.stroke = info.stroke;
        edge.length = info.length;
        if (info.text) |label_text| {
            edge.text = unquoteTrim(label_text.text);
            edge.label_type = label_text.label_type;
        }
        const idx: u32 = @intCast(self.edges.items.len);
        try self.edges.append(self.arena, edge);
        const edge_slot = try self.edge_index.getOrPut(self.arena, id);
        if (!edge_slot.found_existing) edge_slot.value_ptr.* = idx;
    }

    fn parseStyleStatement(self: *Parser) Error!void {
        _ = try self.next();
        _ = try self.expectKind(.space);
        const id = try self.parseIdString();
        _ = try self.expectKind(.space);
        const styles = try self.parseStylesOpt();
        try self.expectSeparator();
        try self.addVertex(id, null, null, styles, null, null);
    }

    fn parseClassDefStatement(self: *Parser) Error!void {
        _ = try self.next();
        _ = try self.expectKind(.space);
        const ids = try self.parseIdString();
        _ = try self.expectKind(.space);
        const styles = try self.parseStylesOpt();
        try self.expectSeparator();
        try self.addClass(ids, styles);
    }

    fn parseClassStatement(self: *Parser) Error!void {
        _ = try self.next();
        _ = try self.expectKind(.space);
        const ids = try self.parseIdString();
        _ = try self.expectKind(.space);
        const class_names = try self.parseIdString();
        try self.expectSeparator();
        try self.applyClass(ids, class_names);
    }

    fn parseStylesOpt(self: *Parser) Error![]const []const u8 {
        var list: ArrayList([]const u8) = .empty;
        try list.append(self.arena, try self.parseStyle());
        while ((try self.peek()).kind == .comma) {
            _ = try self.next();
            try list.append(self.arena, try self.parseStyle());
        }
        const value = try list.toOwnedSlice(self.arena);
        return value;
    }

    fn parseStyle(self: *Parser) Error![]const u8 {
        const first = try self.peek();
        if (!isStyleToken(first.kind)) {
            return self.failExpect(first, "NODE_STRING', 'NUM', 'COLON', 'BRKT");
        }
        var join: Join = .{ .arena = self.arena };
        while (true) {
            const tok = try self.peek();
            if (!isStyleToken(tok.kind)) break;
            _ = try self.next();
            try join.add(tok.text);
        }
        const value = try join.finish();
        return value;
    }

    fn parseLinkStyleStatement(self: *Parser) Error!void {
        _ = try self.next();
        _ = try self.expectKind(.space);
        var positions: ArrayList(Position) = .empty;
        if ((try self.peek()).kind == .default) {
            _ = try self.next();
            try positions.append(self.arena, .{
                .is_default = true,
                .index = 0,
                .text = "default",
            });
        } else {
            const first = try self.expectKind(.num);
            try positions.append(self.arena, try parsePosition(first));
            while ((try self.peek()).kind == .comma) {
                _ = try self.next();
                const num = try self.expectKind(.num);
                try positions.append(self.arena, try parsePosition(num));
            }
        }
        _ = try self.expectKind(.space);
        var interpolate: ?[]const u8 = null;
        var styles: ?[]const []const u8 = null;
        if ((try self.peek()).kind == .interpolate) {
            _ = try self.next();
            _ = try self.expectKind(.space);
            interpolate = try self.parseAlphaNum();
            if ((try self.peek()).kind == .space) {
                _ = try self.next();
                styles = try self.parseStylesOpt();
            }
        } else {
            styles = try self.parseStylesOpt();
        }
        try self.expectSeparator();
        if (interpolate) |value| try self.applyLinkInterpolate(positions.items, value);
        if (styles) |items| try self.applyLinkStyle(positions.items, items);
    }

    fn applyLinkInterpolate(
        self: *Parser,
        positions: []const Position,
        value: []const u8,
    ) Error!void {
        for (positions) |pos| {
            if (pos.is_default) {
                self.default_interpolate = value;
            } else {
                const idx = try self.resolveEdgePosition(pos);
                const edge = &self.edges.items[idx];
                if (edge.curve == null) edge.interpolate = value;
            }
        }
    }

    fn applyLinkStyle(
        self: *Parser,
        positions: []const Position,
        styles: []const []const u8,
    ) Error!void {
        for (positions) |pos| {
            if (pos.is_default) {
                self.default_link_style = styles;
                continue;
            }
            const idx = try self.resolveEdgePosition(pos);
            const edge = &self.edges.items[idx];
            edge.styles = try self.withFillNone(styles);
        }
    }

    fn withFillNone(self: *Parser, styles: []const []const u8) Error![]const []const u8 {
        if (styles.len == 0) return styles;
        var has_fill = false;
        for (styles) |s| {
            if (mem.startsWith(u8, s, "fill")) has_fill = true;
        }
        if (has_fill) return styles;
        const out = try self.arena.alloc([]const u8, styles.len + 1);
        @memcpy(out[0..styles.len], styles);
        out[styles.len] = "fill:none";
        return out;
    }

    fn resolveEdgePosition(self: *Parser, pos: Position) Error!usize {
        if (pos.index >= self.edges.items.len) {
            const max_index: i64 = @as(i64, @intCast(self.edges.items.len)) - 1;
            return self.failCustom(
                error.LinkStyleOutOfBounds,
                pos.offset,
                "The index {s} for linkStyle is out of bounds. Valid indices for linkStyle " ++
                    "are between 0 and {d}. (Help: Ensure that the index is within the range of " ++
                    "existing edges.)",
                .{ pos.text, max_index },
            );
        }
        return pos.index;
    }

    fn parseClickStatement(self: *Parser) Error!void {
        const id_tok = try self.next();
        const id = id_tok.text;
        while ((try self.peek()).kind == .space) _ = try self.next();
        const tok = try self.peek();
        switch (tok.kind) {
            .href => {
                _ = try self.next();
                while ((try self.peek()).kind == .space) _ = try self.next();
                const url = try self.expectKind(.str);
                var target: ?[]const u8 = null;
                var tooltip: ?[]const u8 = null;
                try self.parseClickLinkTail(&tooltip, &target);
                try self.recordLink(id, url.text, target, tooltip);
                try self.expectSeparator();
            },
            .str => {
                _ = try self.next();
                var target: ?[]const u8 = null;
                var tooltip: ?[]const u8 = null;
                try self.parseClickLinkTail(&tooltip, &target);
                try self.recordLink(id, tok.text, target, tooltip);
                try self.expectSeparator();
            },
            .callback_name => {
                _ = try self.next();
                var args: ?[]const u8 = null;
                if ((try self.peek()).kind == .callback_args) {
                    const arg_tok = try self.next();
                    args = arg_tok.text;
                }
                var tooltip: ?[]const u8 = null;
                if ((try self.peek()).kind == .space) {
                    _ = try self.next();
                    const tip = try self.expectKind(.str);
                    tooltip = tip.text;
                }
                try self.recordCallback(id, tok.text, args, tooltip);
                try self.expectSeparator();
            },
            else => {
                const name = try self.parseAlphaNum();
                var tooltip: ?[]const u8 = null;
                if ((try self.peek()).kind == .space) {
                    _ = try self.next();
                    const tip = try self.expectKind(.str);
                    tooltip = tip.text;
                }
                try self.recordCallback(id, name, null, tooltip);
                try self.expectSeparator();
            },
        }
    }

    fn parseClickLinkTail(
        self: *Parser,
        tooltip: *?[]const u8,
        target: *?[]const u8,
    ) Error!void {
        if ((try self.peek()).kind != .space) return;
        _ = try self.next();
        const tok = try self.peek();
        if (tok.kind == .newline or tok.kind == .semi or tok.kind == .eof) return;
        if (tok.kind == .link_target) {
            _ = try self.next();
            target.* = tok.text;
            return;
        }
        if (tok.kind != .str) return self.failExpect(tok, "STR");
        _ = try self.next();
        tooltip.* = tok.text;
        if ((try self.peek()).kind != .space) return;
        _ = try self.next();
        const tail = try self.peek();
        if (tail.kind == .newline or tail.kind == .semi or tail.kind == .eof) return;
        _ = try self.expectKind(.link_target);
        target.* = tail.text;
    }

    fn recordCallback(
        self: *Parser,
        id: []const u8,
        name: []const u8,
        args: ?[]const u8,
        tooltip: ?[]const u8,
    ) Error!void {
        const idx = try self.ensureClick(id);
        const click = &self.clicks.items[idx];
        click.callback = mem.trim(u8, name, " \t\r\n");
        if (args) |value| click.args = value;
        if (tooltip) |value| {
            click.tooltip = value;
            try self.setTooltip(id, value);
        }
        if (self.vertex_index.get(id)) |vi| self.vertices.items[vi].has_callback = true;
    }

    fn recordLink(
        self: *Parser,
        id: []const u8,
        url: []const u8,
        target: ?[]const u8,
        tooltip: ?[]const u8,
    ) Error!void {
        const idx = try self.ensureClick(id);
        const click = &self.clicks.items[idx];
        const trimmed = mem.trim(u8, url, " \t\r\n");
        click.link = trimmed;
        if (target) |value| click.target = value;
        if (tooltip) |value| {
            click.tooltip = value;
            try self.setTooltip(id, value);
        }
        if (self.vertex_index.get(id)) |vi| {
            const vertex = &self.vertices.items[vi];
            vertex.link = trimmed;
            if (target) |value| vertex.link_target = value;
        }
    }

    fn ensureClick(self: *Parser, id: []const u8) Error!usize {
        if (self.click_index.get(id)) |idx| return idx;
        const idx: u32 = @intCast(self.clicks.items.len);
        try self.clicks.append(self.arena, .{ .id = id });
        try self.click_index.put(self.arena, id, idx);
        return idx;
    }

    fn setTooltip(self: *Parser, ids: []const u8, text: []const u8) Error!void {
        var it = mem.splitScalar(u8, ids, ',');
        while (it.next()) |id| {
            if (id.len == 0) continue;
            var idx: u32 = undefined;
            if (self.tooltip_index.get(id)) |existing| {
                idx = existing;
                self.tooltips.items[idx].text = text;
            } else {
                idx = @intCast(self.tooltips.items.len);
                try self.tooltips.append(self.arena, .{ .id = id, .text = text });
                try self.tooltip_index.put(self.arena, id, idx);
            }
            if (self.vertex_index.get(id)) |vi| self.vertices.items[vi].tooltip = text;
        }
    }

    fn applyClass(self: *Parser, ids: []const u8, class_names: []const u8) Error!void {
        var id_it = mem.splitScalar(u8, ids, ',');
        while (id_it.next()) |id| {
            if (id.len == 0) continue;
            var name_it = mem.splitScalar(u8, class_names, ',');
            while (name_it.next()) |name| {
                if (name.len == 0) continue;
                if (self.vertex_index.get(id)) |vi| {
                    try appendString(self.arena, &self.vertices.items[vi].classes, name);
                }
                if (self.edge_index.get(id)) |ei| {
                    try appendString(self.arena, &self.edges.items[ei].classes, name);
                }
                if (self.subgraph_index.get(id)) |si| {
                    try appendString(self.arena, &self.subgraphs.items[si].classes, name);
                }
            }
        }
    }

    fn addClass(self: *Parser, ids: []const u8, styles: []const []const u8) Error!void {
        const final_styles = try self.classStyleList(styles);
        var id_it = mem.splitScalar(u8, ids, ',');
        while (id_it.next()) |id| {
            if (id.len == 0) continue;
            var idx: u32 = undefined;
            if (self.class_index.get(id)) |existing| {
                idx = existing;
            } else {
                idx = @intCast(self.classes.items.len);
                try self.classes.append(self.arena, .{
                    .id = id,
                    .styles = &.{},
                    .text_styles = &.{},
                });
                try self.class_index.put(self.arena, id, idx);
            }
            const class_def = &self.classes.items[idx];
            for (final_styles) |style| {
                try appendString(self.arena, &class_def.styles, style);
                if (mem.find(u8, style, "color") != null) {
                    const text_style = try replaceFirst(self.arena, style, "fill", "bgFill");
                    try appendString(self.arena, &class_def.text_styles, text_style);
                }
            }
        }
    }

    fn classStyleList(self: *Parser, styles: []const []const u8) Error![]const []const u8 {
        var has_backslash = false;
        for (styles) |style| {
            if (mem.findScalar(u8, style, '\\') != null) has_backslash = true;
        }
        if (!has_backslash) return styles;
        const joined = try joinStrings(self.arena, styles, ",");
        var out: ArrayList(u8) = .empty;
        var ranges: ArrayList(Range) = .empty;
        var piece_start: u32 = 0;
        var i: usize = 0;
        while (i < joined.len) {
            if (joined[i] == '\\' and i + 1 < joined.len and joined[i + 1] == ',') {
                try out.append(self.arena, ',');
                i += 2;
                continue;
            }
            if (joined[i] == ',') {
                try ranges.append(self.arena, .{
                    .start = piece_start,
                    .end = @intCast(out.items.len),
                });
                piece_start = @intCast(out.items.len);
                i += 1;
                continue;
            }
            try out.append(self.arena, joined[i]);
            i += 1;
        }
        try ranges.append(self.arena, .{ .start = piece_start, .end = @intCast(out.items.len) });
        const final = try out.toOwnedSlice(self.arena);
        const result = try self.arena.alloc([]const u8, ranges.items.len);
        for (ranges.items, 0..) |r, idx| {
            const from: usize = r.start;
            const to: usize = r.end;
            result[idx] = final[from..to];
        }
        return result;
    }

    fn addVertex(
        self: *Parser,
        id: []const u8,
        label: ?Text,
        legacy_type: ?[]const u8,
        styles: ?[]const []const u8,
        prop: ?Prop,
        meta: ?MetaBlob,
    ) Error!void {
        if (id.len == 0 or mem.trim(u8, id, " \t\r\n").len == 0) return;
        var entries: []const MetaEntry = &.{};
        if (meta) |blob| {
            entries = self.parseMetaEntries(blob.raw) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.failAt(blob.offset, "Invalid metadata"),
            };
        }
        const has_doc = entries.len > 0;
        if (has_doc) {
            if (self.subgraph_index.get(id)) |sg_idx| {
                const sg = &self.subgraphs.items[sg_idx];
                try self.mergeMetadata(&sg.metadata, entries);
                return;
            }
        }
        if (self.edge_index.get(id)) |edge_idx| {
            if (has_doc) try self.applyEdgeMetadata(&self.edges.items[edge_idx], entries);
            return;
        }
        var idx: u32 = undefined;
        if (self.vertex_index.get(id)) |existing| {
            idx = existing;
        } else {
            idx = @intCast(self.vertices.items.len);
            const initial_text = if (label) |l| unquoteTrim(l.text) else id;
            const label_type: LabelType = if (label) |l| l.label_type else .text;
            const shape: Shape = if (legacy_type) |t| shapeFromSyntax(t) else .rect;
            var vertex: Vertex = .empty;
            vertex.id = id;
            vertex.text = initial_text;
            vertex.label_type = label_type;
            vertex.legacy_type = legacy_type;
            vertex.shape = shape;
            try self.vertices.append(self.arena, vertex);
            try self.vertex_index.put(self.arena, id, idx);
        }
        const vertex = &self.vertices.items[idx];
        if (label) |l| {
            vertex.text = unquoteTrim(l.text);
            vertex.label_type = l.label_type;
        }
        if (legacy_type) |t| {
            vertex.legacy_type = t;
            vertex.shape = shapeFromSyntax(t);
        }
        if (prop) |pr| try self.mergeProp(vertex, pr);
        if (styles) |list| {
            for (list) |style| try appendString(self.arena, &vertex.styles, style);
        }
        if (has_doc) {
            const meta_offset: usize = if (meta) |blob| blob.offset else 0;
            try self.applyVertexMetadata(vertex, id, entries, meta_offset);
            try self.mergeMetadata(&vertex.metadata, entries);
        }
    }

    fn parseMetaEntries(self: *Parser, raw: []const u8) Error![]const MetaEntry {
        var reader: MetaReader = .{ .arena = self.arena, .raw = raw };
        return reader.readAll();
    }

    fn mergeProp(self: *Parser, vertex: *Vertex, prop: Prop) Error!void {
        for (vertex.props, 0..) |existing, i| {
            if (mem.eql(u8, existing.field, prop.field)) {
                const out = try self.arena.alloc(Prop, vertex.props.len);
                @memcpy(out, vertex.props);
                out[i].value = prop.value;
                vertex.props = out;
                return;
            }
        }
        vertex.props = try appendValue(self.arena, Prop, vertex.props, prop);
    }

    fn mergeMetadata(
        self: *Parser,
        target: *[]const MetaEntry,
        entries: []const MetaEntry,
    ) Error!void {
        if (target.*.len == 0) {
            target.* = entries;
            return;
        }
        var list: ArrayList(MetaEntry) = .empty;
        try list.appendSlice(self.arena, target.*);
        for (entries) |entry| {
            var updated = false;
            for (list.items) |*existing| {
                if (mem.eql(u8, existing.key, entry.key)) {
                    existing.value = entry.value;
                    updated = true;
                    break;
                }
            }
            if (!updated) try list.append(self.arena, entry);
        }
        target.* = try list.toOwnedSlice(self.arena);
    }

    fn applyEdgeMetadata(self: *Parser, edge: *Edge, entries: []const MetaEntry) Error!void {
        _ = self;
        if (metaValueEntries(entries, "animate")) |value| {
            switch (value) {
                .boolean => |b| edge.animate = b,
                .string => |s| {
                    if (mem.eql(u8, s, "true")) edge.animate = true;
                    if (mem.eql(u8, s, "false")) edge.animate = false;
                },
                else => {},
            }
        }
        if (metaValueEntries(entries, "animation")) |value| {
            if (value == .string) edge.animation = value.string;
        }
        if (metaValueEntries(entries, "curve")) |value| {
            if (value == .string) {
                edge.curve = value.string;
                edge.interpolate = value.string;
            }
        }
    }

    fn applyVertexMetadata(
        self: *Parser,
        vertex: *Vertex,
        id: []const u8,
        entries: []const MetaEntry,
        offset: usize,
    ) Error!void {
        if (metaValueEntries(entries, "shape")) |value| {
            const name = try self.metaAsString(value);
            if (!isValidShapeName(name)) {
                return self.failCustom(
                    error.InvalidShape,
                    offset,
                    "No such shape: {s}. Shape names should be lowercase.",
                    .{name},
                );
            }
            const shape = shapeFromName(name) orelse {
                return self.failCustom(error.InvalidShape, offset, "No such shape: {s}.", .{name});
            };
            vertex.legacy_type = name;
            vertex.shape = shape;
        }
        var label_blank = false;
        if (metaValueEntries(entries, "label")) |value| {
            const text = try self.metaAsString(value);
            if (text.len > 0) {
                vertex.text = text;
                vertex.label_type = sanitizeLabelType(metaValueEntries(entries, "labelType"));
                label_blank = mem.trim(u8, text, " \t\r\n").len > 0;
            }
        }
        if (metaValueEntries(entries, "icon")) |value| {
            const icon = try self.metaAsString(value);
            if (icon.len > 0) {
                vertex.icon = icon;
                if (!label_blank and mem.eql(u8, vertex.text, id)) vertex.text = "";
            }
        }
        if (metaValueEntries(entries, "form")) |value| {
            const form = try self.metaAsString(value);
            if (form.len > 0) vertex.form = form;
        }
        if (metaValueEntries(entries, "pos")) |value| {
            const pos = try self.metaAsString(value);
            if (pos.len > 0) vertex.pos = pos;
        }
        if (metaValueEntries(entries, "img")) |value| {
            const img = try self.metaAsString(value);
            if (img.len > 0) {
                vertex.img = img;
                if (!label_blank and mem.eql(u8, vertex.text, id)) vertex.text = "";
            }
        }
        if (metaValueEntries(entries, "constraint")) |value| {
            const constraint = try self.metaAsString(value);
            if (constraint.len > 0) vertex.constraint = constraint;
        }
        if (metaValueEntries(entries, "w")) |value| {
            if (try self.metaAsNumber(value)) |number| {
                if (number != 0) vertex.asset_width = number;
            }
        }
        if (metaValueEntries(entries, "h")) |value| {
            if (try self.metaAsNumber(value)) |number| {
                if (number != 0) vertex.asset_height = number;
            }
        }
    }

    fn metaAsString(self: *Parser, value: MetaValue) Error![]const u8 {
        return switch (value) {
            .string => |s| s,
            .number => |n| try self.arena.print("{d}", .{n}),
            .boolean => |b| if (b) "true" else "false",
        };
    }

    fn metaAsNumber(self: *Parser, value: MetaValue) Error!?f64 {
        _ = self;
        return switch (value) {
            .number => |n| n,
            .string => |s| parseMetaNumber(s),
            .boolean => null,
        };
    }

    fn finish(self: *Parser) Error!Model {
        try self.assignDeclarationIndexes();
        self.syncInteractivity();
        return .{
            .direction = self.direction,
            .vertices = try self.vertices.toOwnedSlice(self.arena),
            .edges = try self.edges.toOwnedSlice(self.arena),
            .subgraphs = try self.subgraphs.toOwnedSlice(self.arena),
            .classes = try self.classes.toOwnedSlice(self.arena),
            .tooltips = try self.tooltips.toOwnedSlice(self.arena),
            .clicks = try self.clicks.toOwnedSlice(self.arena),
            .acc_title = self.acc_title,
            .acc_description = self.acc_description,
            .default_interpolate = self.default_interpolate,
            .default_link_style = self.default_link_style,
            .vertex_index = self.vertex_index,
            .edge_index = self.edge_index,
            .subgraph_index = self.subgraph_index,
            .class_index = self.class_index,
            .tooltip_index = self.tooltip_index,
            .click_index = self.click_index,
        };
    }

    fn assignDeclarationIndexes(self: *Parser) Error!void {
        const count = self.subgraphs.items.len;
        if (count == 0) return;
        const parents = try self.arena.alloc(?u32, count);
        @memset(parents, null);
        for (self.subgraphs.items, 0..) |sg, sg_idx| {
            for (sg.nodes) |node_id| {
                const child_idx = self.subgraph_index.get(node_id) orelse continue;
                if (child_idx == sg_idx) continue;
                if (parents[child_idx] == null) parents[child_idx] = @intCast(sg_idx);
            }
        }
        var child_lists = try self.arena.alloc(ArrayList(u32), count);
        for (child_lists) |*list| list.* = .empty;
        for (parents, 0..) |parent, child_idx| {
            if (parent) |p| try child_lists[p].append(self.arena, @intCast(child_idx));
        }
        var roots: ArrayList(u32) = .empty;
        for (parents, 0..) |parent, idx| {
            if (parent == null) try roots.append(self.arena, @intCast(idx));
        }
        var stack: ArrayList(u32) = .empty;
        var i: usize = roots.items.len;
        while (i > 0) {
            i -= 1;
            try stack.append(self.arena, roots.items[i]);
        }
        var next_index: u32 = 0;
        while (stack.pop()) |sg_idx| {
            const idx: usize = sg_idx;
            const children = child_lists[idx].items;
            var ci: usize = children.len;
            while (ci > 0) {
                ci -= 1;
                try stack.append(self.arena, children[ci]);
            }
            self.subgraphs.items[idx].declaration_index = next_index;
            next_index += 1;
        }
    }

    fn syncInteractivity(self: *Parser) void {
        for (self.tooltips.items) |tip| {
            if (self.vertex_index.get(tip.id)) |vi| self.vertices.items[vi].tooltip = tip.text;
        }
        for (self.clicks.items) |click| {
            const vi = self.vertex_index.get(click.id) orelse continue;
            const vertex = &self.vertices.items[vi];
            if (click.callback != null) vertex.has_callback = true;
            if (click.link) |link| vertex.link = link;
            if (click.target) |target| vertex.link_target = target;
            if (click.tooltip) |tooltip| vertex.tooltip = tooltip;
        }
    }
};

fn decimalLen(value: u32) usize {
    var v = value;
    var len: usize = 1;
    while (v >= 10) {
        v = @divTrunc(v, 10);
        len += 1;
    }
    return len;
}

fn syntheticEdgeId(
    arena: Allocator,
    start: []const u8,
    end: []const u8,
    counter: u32,
) Error![]const u8 {
    const digits = decimalLen(counter);
    const total = 2 + start.len + 1 + end.len + 1 + digits;
    const out = try arena.alloc(u8, total);
    out[0] = 'L';
    out[1] = '_';
    var pos: usize = 2;
    @memcpy(out[pos .. pos + start.len], start);
    pos += start.len;
    out[pos] = '_';
    pos += 1;
    @memcpy(out[pos .. pos + end.len], end);
    pos += end.len;
    out[pos] = '_';
    pos += 1;
    var value = counter;
    var i = digits;
    while (i > 0) {
        i -= 1;
        out[pos + i] = @intCast('0' + value % 10);
        value = @divTrunc(value, 10);
    }
    return out;
}

const Position = struct {
    is_default: bool,
    index: usize,
    text: []const u8,
    offset: usize = 0,
};

fn parsePosition(tok: Token) Error!Position {
    const value = std.fmt.parseInt(u32, tok.text, 10) catch {
        return error.SyntaxError;
    };
    return .{
        .is_default = false,
        .index = @intCast(value),
        .text = tok.text,
        .offset = tok.start,
    };
}

fn isIdStart(kind: Kind) bool {
    return switch (kind) {
        .num,
        .node_string,
        .down,
        .minus,
        .default,
        .comma,
        .colon,
        .amp,
        .brkt,
        .mult,
        .unicode_text,
        => true,
        else => false,
    };
}

fn isIdToken(kind: Kind) bool {
    return isIdStart(kind);
}

fn isAlphaNumToken(kind: Kind) bool {
    return switch (kind) {
        .num,
        .unicode_text,
        .node_string,
        .dir,
        .down,
        .minus,
        .comma,
        .colon,
        .amp,
        .brkt,
        .mult,
        => true,
        else => false,
    };
}

fn isTextToken(kind: Kind) bool {
    return switch (kind) {
        .text, .tagstart, .tagend, .unicode_text => true,
        else => false,
    };
}

fn isNoTagsToken(kind: Kind) bool {
    return switch (kind) {
        .num,
        .node_string,
        .space,
        .minus,
        .amp,
        .unicode_text,
        .colon,
        .mult,
        .brkt,
        .style,
        .linkstyle,
        .classdef,
        .class,
        .click_id,
        .graph,
        .dir,
        .subgraph,
        .end,
        .down,
        .up,
        .start_link,
        => true,
        else => false,
    };
}

fn isStyleToken(kind: Kind) bool {
    return switch (kind) {
        .num, .node_string, .colon, .space, .brkt, .style => true,
        else => false,
    };
}

fn isValidShapeName(name: []const u8) bool {
    for (name) |c| {
        if (c >= 'A' and c <= 'Z') return false;
        if (c == '_') return false;
    }
    return true;
}

fn sanitizeLabelType(value: ?MetaValue) LabelType {
    const v = value orelse return .markdown;
    if (v != .string) return .markdown;
    if (mem.eql(u8, v.string, "text")) return .text;
    if (mem.eql(u8, v.string, "string")) return .string;
    if (mem.eql(u8, v.string, "markdown")) return .markdown;
    return .markdown;
}

fn metaValueEntries(entries: []const MetaEntry, key: []const u8) ?MetaValue {
    return model.metaValue(entries, key);
}

fn concatStrings(
    arena: Allocator,
    a: []const []const u8,
    b: []const []const u8,
) Error![]const []const u8 {
    const out = try arena.alloc([]const u8, a.len + b.len);
    @memcpy(out[0..a.len], a);
    @memcpy(out[a.len..], b);
    return out;
}

fn appendString(arena: Allocator, slice: *[]const []const u8, item: []const u8) Error!void {
    slice.* = try concatStrings(arena, slice.*, &.{item});
}

fn appendValue(arena: Allocator, comptime T: type, slice: []const T, item: T) Error![]const T {
    const out = try arena.alloc(T, slice.len + 1);
    @memcpy(out[0..slice.len], slice);
    out[slice.len] = item;
    return out;
}

fn joinStrings(arena: Allocator, parts: []const []const u8, sep: []const u8) Error![]const u8 {
    var total: usize = 0;
    for (parts) |part| total += part.len;
    if (parts.len > 1) total += sep.len * (parts.len - 1);
    const out = try arena.alloc(u8, total);
    var pos: usize = 0;
    for (parts, 0..) |part, idx| {
        if (idx > 0 and parts.len > 1) {
            @memcpy(out[pos .. pos + sep.len], sep);
            pos += sep.len;
        }
        @memcpy(out[pos .. pos + part.len], part);
        pos += part.len;
    }
    return out;
}

fn replaceFirst(
    arena: Allocator,
    text: []const u8,
    needle: []const u8,
    replacement: []const u8,
) Error![]const u8 {
    const idx = mem.find(u8, text, needle) orelse return text;
    const new_len = text.len - needle.len + replacement.len;
    const out = try arena.alloc(u8, new_len);
    @memcpy(out[0..idx], text[0..idx]);
    @memcpy(out[idx .. idx + replacement.len], replacement);
    @memcpy(out[idx + replacement.len ..], text[idx + needle.len ..]);
    return out;
}

fn doubleKind(kind: ArrowKind) ?ArrowKind {
    return switch (kind) {
        .arrow_point => .double_arrow_point,
        .arrow_cross => .double_arrow_cross,
        .arrow_circle => .double_arrow_circle,
        else => null,
    };
}

fn clampLength(length: usize) u8 {
    return @intCast(@min(length, 10));
}

fn destructEndLink(raw: []const u8) ?LinkInfo {
    const str = mem.trim(u8, raw, " \t\r\n");
    if (str.len == 0) return null;
    var line = str[0 .. str.len - 1];
    var kind: ArrowKind = .arrow_open;
    switch (str[str.len - 1]) {
        'x' => {
            kind = .arrow_cross;
            if (str[0] == 'x' and line.len > 0) {
                kind = .double_arrow_cross;
                line = line[1..];
            }
        },
        '>' => {
            kind = .arrow_point;
            if (str[0] == '<' and line.len > 0) {
                kind = .double_arrow_point;
                line = line[1..];
            }
        },
        'o' => {
            kind = .arrow_circle;
            if (str[0] == 'o' and line.len > 0) {
                kind = .double_arrow_circle;
                line = line[1..];
            }
        },
        else => {},
    }
    var stroke: Stroke = .normal;
    if (line.len > 0 and line[0] == '=') stroke = .thick;
    if (line.len > 0 and line[0] == '~') stroke = .invisible;
    var dots: usize = 0;
    for (line) |c| {
        if (c == '.') dots += 1;
    }
    var length: usize = undefined;
    if (dots > 0) {
        stroke = .dotted;
        length = dots;
    } else {
        length = if (line.len >= 1) line.len - 1 else 0;
    }
    return .{ .kind = kind, .stroke = stroke, .length = clampLength(length) };
}

fn destructStartEndLink(end_raw: []const u8, start_raw: []const u8) ?LinkInfo {
    var info = destructEndLink(end_raw) orelse return null;
    const start = mem.trim(u8, start_raw, " \t\r\n");
    var kind: ArrowKind = .arrow_open;
    var idx: usize = 0;
    if (start.len > 0) {
        switch (start[0]) {
            '<' => {
                kind = .arrow_point;
                idx = 1;
            },
            'x' => {
                kind = .arrow_cross;
                idx = 1;
            },
            'o' => {
                kind = .arrow_circle;
                idx = 1;
            },
            else => {},
        }
    }
    const rest = start[idx..];
    var stroke: Stroke = .normal;
    for (rest) |c| {
        if (c == '=') stroke = .thick;
    }
    for (rest) |c| {
        if (c == '.') stroke = .dotted;
    }
    if (stroke != info.stroke) return null;
    if (kind == .arrow_open) return info;
    if (kind != info.kind) return null;
    info.kind = doubleKind(kind) orelse return null;
    return info;
}

fn stripFrontmatterAndComments(arena: Allocator, input: []const u8) Error![]const u8 {
    var pos: usize = 0;
    if (mem.startsWith(u8, input, "---")) {
        const first_end = mem.findScalar(u8, input, '\n') orelse input.len;
        const first_line = mem.trimEnd(u8, input[0..first_end], "\r");
        if (mem.eql(u8, first_line, "---")) {
            var scan = if (first_end < input.len) first_end + 1 else input.len;
            while (scan < input.len) {
                const end = mem.findScalarPos(u8, input, scan, '\n') orelse input.len;
                const line = mem.trimEnd(u8, input[scan..end], "\r");
                if (mem.eql(u8, line, "---")) {
                    pos = if (end < input.len) end + 1 else input.len;
                    break;
                }
                scan = if (end < input.len) end + 1 else input.len;
            }
        }
    }
    var out: ArrayList(u8) = .empty;
    var scan = pos;
    while (scan < input.len) {
        const end = mem.findScalarPos(u8, input, scan, '\n') orelse input.len;
        const raw_line = input[scan..end];
        const trimmed = mem.trimStart(u8, raw_line, " \t\r");
        const is_comment = mem.startsWith(u8, trimmed, "%%") and
            !mem.startsWith(u8, trimmed, "%%{") and trimmed.len > 2;
        if (!is_comment) {
            try out.appendSlice(arena, raw_line);
            if (end < input.len) try out.append(arena, '\n');
        }
        scan = if (end < input.len) end + 1 else input.len;
    }
    return out.toOwnedSlice(arena);
}

test "docs corpus parses" {
    const data = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/flowchart-docs.json",
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(data);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, data, .{});
    defer parsed.deinit();
    const items = parsed.value.array.items;
    try testing.expectEqual(@as(usize, 114), items.len);
    var failed: usize = 0;
    for (items, 0..) |item, idx| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const clean = try stripFrontmatterAndComments(arena, item.string);
        var diag: Diagnostics = .empty;
        _ = parseWithDiagnostics(arena, clean, &diag) catch |err| {
            print("docs[{d}] FAIL {s}: {s}\n", .{ idx, @errorName(err), diag.message });
            failed += 1;
        };
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

fn testParse(arena: Allocator, src: []const u8) !Model {
    var diag: Diagnostics = .empty;
    return parseWithDiagnostics(arena, src, &diag) catch |err| {
        print(
            "\nparse failed: {s} at {d}:{d} ({s})\nsource:\n{s}\n",
            .{ @errorName(err), diag.line, diag.column, diag.message, src },
        );
        return err;
    };
}

fn containsString(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| {
        if (mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn expectParseError(arena: Allocator, src: []const u8, expected_err: Error) !Diagnostics {
    var diag: Diagnostics = .empty;
    const result = parseWithDiagnostics(arena, src, &diag);
    try testing.expectError(expected_err, result);
    return diag;
}

fn parseInNewArena(src: []const u8) !struct { arena: std.heap.ArenaAllocator, model: Model } {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    const m = try testParse(arena, src);
    return .{ .arena = arena_state, .model = m };
}

test "headers and directions" {
    const cases = [_]struct { src: []const u8, dir: Direction, arrow: ArrowKind }{
        .{ .src = "graph TD;A-->B;", .dir = .TB, .arrow = .arrow_point },
        .{ .src = "flowchart LR\nA-->B", .dir = .LR, .arrow = .arrow_point },
        .{ .src = "flowchart RL\nA-->B", .dir = .RL, .arrow = .arrow_point },
        .{ .src = "flowchart TB\nA-->B", .dir = .TB, .arrow = .arrow_point },
        .{ .src = "flowchart BT\nA-->B", .dir = .BT, .arrow = .arrow_point },
        .{ .src = "flowchart TD\nA-->B", .dir = .TB, .arrow = .arrow_point },
        .{ .src = "flowchart-elk LR;A-->B;", .dir = .LR, .arrow = .arrow_point },
        .{ .src = "swimlane-beta LR;A-->B;", .dir = .LR, .arrow = .arrow_point },
        .{ .src = "graph >;A-->B;", .dir = .LR, .arrow = .arrow_point },
        .{ .src = "graph <;A-->B;", .dir = .RL, .arrow = .arrow_point },
        .{ .src = "graph ^;A-->B;", .dir = .BT, .arrow = .arrow_point },
        .{ .src = "graph v;A-->B;", .dir = .TB, .arrow = .arrow_point },
        .{ .src = "flowchart\nA-->B", .dir = .TB, .arrow = .arrow_point },
    };
    for (cases) |case| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try testParse(arena_state.allocator(), case.src);
        try testing.expectEqual(case.dir, m.direction);
        try testing.expectEqual(@as(usize, 1), m.edges.len);
        try testing.expectEqual(case.arrow, m.edges[0].kind);
        try testing.expectEqualStrings("A", m.edges[0].start);
        try testing.expectEqualStrings("B", m.edges[0].end);
    }
}

test "header whitespace, blank lines, semicolons, leading spaces" {
    const parsed = try parseInNewArena("  \n\n   flowchart LR\n\n;\n  A-->B ; \n B-->C;");
    defer parsed.arena.deinit();
    try testing.expectEqual(Direction.LR, parsed.model.direction);
    try testing.expectEqual(@as(usize, 2), parsed.model.edges.len);
    try testing.expectEqualStrings("A", parsed.model.edges[0].start);
    try testing.expectEqualStrings("C", parsed.model.edges[1].end);

    const parsed2 = try parseInNewArena("    flowchart LR\n        A[\"A double quote:#" ++
        "quot;\"] --> B[\"A dec c" ++
        "har:#9829;\"]\n");
    defer parsed2.arena.deinit();
    try testing.expectEqual(Direction.LR, parsed2.model.direction);
    try testing.expectEqualStrings("A double quote:#quot;", parsed2.model.vertices[0].text);
    try testing.expectEqualStrings("A dec char:#9829;", parsed2.model.vertices[1].text);
    try testing.expectEqual(LabelType.string, parsed2.model.vertices[0].label_type);
}

test "all bracket shapes and label types" {
    const Case = struct {
        src: []const u8,
        legacy: []const u8,
        shape: Shape,
        text: []const u8,
    };
    const cases = [_]Case{
        .{ .src = "A[Square]", .legacy = "square", .shape = .rect, .text = "Square" },
        .{ .src = "A(Round)", .legacy = "round", .shape = .rounded, .text = "Round" },
        .{ .src = "A((Circle))", .legacy = "circle", .shape = .circle, .text = "Circle" },
        .{ .src = "A(((Double)))", .legacy = "doublecircle", .shape = .dbl_circ, .text = "Double" },
        .{ .src = "A(-Ellipse-)", .legacy = "ellipse", .shape = .ellipse, .text = "Ellipse" },
        .{ .src = "A([Stadium])", .legacy = "stadium", .shape = .stadium, .text = "Stadium" },
        .{ .src = "A[[Sub]]", .legacy = "subroutine", .shape = .fr_rect, .text = "Sub" },
        .{ .src = "A[(Cyl)]", .legacy = "cylinder", .shape = .cyl, .text = "Cyl" },
        .{ .src = "A{Diamond}", .legacy = "diamond", .shape = .diam, .text = "Diamond" },
        .{ .src = "A{{Hex}}", .legacy = "hexagon", .shape = .hex, .text = "Hex" },
        .{ .src = "A>Odd]", .legacy = "odd", .shape = .odd, .text = "Odd" },
        .{ .src = "A[/Trap\\]", .legacy = "trapezoid", .shape = .trap_b, .text = "Trap" },
        .{ .src = "A[\\Inv/]", .legacy = "inv_trapezoid", .shape = .trap_t, .text = "Inv" },
        .{ .src = "A[/LeanRight/]", .legacy = "lean_right", .shape = .lean_r, .text = "LeanRight" },
        .{ .src = "A[\\LeanLeft\\]", .legacy = "lean_left", .shape = .lean_l, .text = "LeanLeft" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        const src = try mem.print(&buf, "graph TD;{s};", .{case.src});
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try testParse(arena_state.allocator(), src);
        try testing.expectEqual(@as(usize, 1), m.vertices.len);
        const v = m.vertices[0];
        try testing.expectEqualStrings("A", v.id);
        try testing.expectEqualStrings(case.legacy, v.legacy_type.?);
        try testing.expectEqual(case.shape, v.shape);
        try testing.expectEqualStrings(case.text, v.text);
        try testing.expectEqual(LabelType.text, v.label_type);
    }
}

test "quoted, markdown, and empty labels" {
    {
        const parsed = try parseInNewArena("graph TD;A[\"chimpansen hoppar ()[]\"] --> B;");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("chimpansen hoppar ()[]", parsed.model.vertices[0].text);
        try testing.expectEqual(LabelType.string, parsed.model.vertices[0].label_type);
        try testing.expectEqual(Shape.rect, parsed.model.vertices[0].shape);
    }
    {
        const parsed = try parseInNewArena("graph TD;A(( ));B((Test));C;style D border:" ++
            "1px solid red;");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("", parsed.model.findVertex("A").?.text);
        try testing.expectEqualStrings("Test", parsed.model.findVertex("B").?.text);
        try testing.expectEqualStrings("C", parsed.model.findVertex("C").?.text);
        try testing.expectEqualStrings("D", parsed.model.findVertex("D").?.text);
        try testing.expectEqual(Shape.circle, parsed.model.findVertex("A").?.shape);
    }
    {
        const parsed = try parseInNewArena("graph TD;A[\"`Line1\n    Line 2\n    Line 3`\"];");
        defer parsed.arena.deinit();
        const v = parsed.model.vertices[0];
        try testing.expectEqual(LabelType.markdown, v.label_type);
        try testing.expectEqualStrings("Line1\n    Line 2\n    Line 3", v.text);
    }
    {
        const parsed = try parseInNewArena("graph TD;A[  hello  ];");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("hello", parsed.model.vertices[0].text);
    }
    {
        const parsed = try parseInNewArena("graph TD;A[hello];A;B(Other);B;");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("hello", parsed.model.findVertex("A").?.text);
        try testing.expectEqualStrings("Other", parsed.model.findVertex("B").?.text);
        try testing.expectEqual(Shape.rounded, parsed.model.findVertex("B").?.shape);
        try testing.expectEqualStrings("round", parsed.model.findVertex("B").?.legacy_type.?);
    }
    {
        const parsed = try parseInNewArena("graph TD;A[Hello];A;");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("Hello", parsed.model.vertices[0].text);
    }
}

test "vertex props and special labels" {
    {
        const parsed = try parseInNewArena("graph TD;A[|borders:lt|Label];");
        defer parsed.arena.deinit();
        const v = parsed.model.vertices[0];
        try testing.expectEqualStrings("rect", v.legacy_type.?);
        try testing.expectEqual(Shape.rect, v.shape);
        try testing.expectEqualStrings("Label", v.text);
        try testing.expectEqual(@as(usize, 1), v.props.len);
        try testing.expectEqualStrings("borders", v.props[0].field);
        try testing.expectEqualStrings("lt", v.props[0].value);
    }
    {
        const parsed = try parseInNewArena("graph TD;A_node-->odd->Vertex Text];");
        defer parsed.arena.deinit();
        const v = parsed.model.findVertex("odd-").?;
        try testing.expectEqualStrings("odd", v.legacy_type.?);
        try testing.expectEqualStrings("Vertex Text", v.text);
    }
    {
        const parsed = try parseInNewArena("graph TD;A_node-->B[/This node has a / as t" ++
            "ext/];C[\\This node has a \\" ++
            " as text\\];");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("lean_right", parsed.model.findVertex("B").?.legacy_type.?);
        try testing.expectEqualStrings("This node ha" ++
            "s a / as tex" ++
            "t", parsed.model.findVertex("B").?.text);
        try testing.expectEqualStrings("lean_left", parsed.model.findVertex("C").?.legacy_type.?);
        try testing.expectEqualStrings("This node ha" ++
            "s a \\ as te" ++
            "xt", parsed.model.findVertex("C").?.text);
    }
    {
        const parsed = try parseInNewArena("graph TD;A-->C(Chimpansen hoppar åäö  <br> " ++
            "-  ÅÄÖ);D(c:\\windows);E(,." ++
            "?!+-*);F(Начало);");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("Chimpansen h" ++
            "oppar åäö  <" ++
            "br> -  ÅÄÖ", parsed.model.findVertex("C").?.text);
        try testing.expectEqualStrings("c:\\windows", parsed.model.findVertex("D").?.text);
        try testing.expectEqualStrings(",.?!+-*", parsed.model.findVertex("E").?.text);
        try testing.expectEqualStrings("Начало", parsed.model.findVertex("F").?.text);
    }
    {
        const parsed = try parseInNewArena("graph TD;A[\"This ❤ Unicode\"];");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("This ❤ Unicode", parsed.model.vertices[0].text);
    }
}

test "vertex keyword labels inside every shape and rect props" {
    const keywords = [_][]const u8{
        "graph",       "flowchart", "flowchart-elk", "style", "default", "linkStyle",
        "interpolate", "classDef",  "class",         "href",  "call",    "click",
        "_self",       "_blank",    "_parent",       "_top",  "end",     "subgraph",
        "kitty",
    };
    const shapes = [_]struct { start: []const u8, end: []const u8, name: []const u8 }{
        .{ .start = "[", .end = "]", .name = "square" },
        .{ .start = "(", .end = ")", .name = "round" },
        .{ .start = "{", .end = "}", .name = "diamond" },
        .{ .start = "(-", .end = "-)", .name = "ellipse" },
        .{ .start = "([", .end = "])", .name = "stadium" },
        .{ .start = ">", .end = "]", .name = "odd" },
        .{ .start = "[(", .end = ")]", .name = "cylinder" },
        .{ .start = "(((", .end = ")))", .name = "doublecircle" },
        .{ .start = "[/", .end = "\\]", .name = "trapezoid" },
        .{ .start = "[\\", .end = "/]", .name = "inv_trapezoid" },
        .{ .start = "[/", .end = "/]", .name = "lean_right" },
        .{ .start = "[\\", .end = "\\]", .name = "lean_left" },
        .{ .start = "[[", .end = "]]", .name = "subroutine" },
        .{ .start = "{{", .end = "}}", .name = "hexagon" },
    };
    for (shapes) |shape| {
        for (keywords) |keyword| {
            var buf: [256]u8 = undefined;
            const src = try mem.print(
                &buf,
                "graph TD;A_{s}_node-->B{s}This node has a {s} as text{s};",
                .{ keyword, shape.start, keyword, shape.end },
            );
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const m = try testParse(arena_state.allocator(), src);
            const v = m.findVertex("B").?;
            try testing.expectEqualStrings(shape.name, v.legacy_type.?);
            var want_buf: [128]u8 = undefined;
            const want = try mem.print(&want_buf, "This node has a {s} as text", .{keyword});
            try testing.expectEqualStrings(want, v.text);
        }
    }
    for (keywords) |keyword| {
        var buf: [256]u8 = undefined;
        const src = try mem.print(
            &buf,
            "graph TD;A_{s}_node-->B[|borders:lt|This node has a {s} as text];",
            .{ keyword, keyword },
        );
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try testParse(arena_state.allocator(), src);
        const v = m.findVertex("B").?;
        try testing.expectEqualStrings("rect", v.legacy_type.?);
        var want_buf: [128]u8 = undefined;
        const want = try mem.print(&want_buf, "This node has a {s} as text", .{keyword});
        try testing.expectEqualStrings(want, v.text);
    }
}

test "edge forms, strokes, arrows and lengths" {
    const cases = [_]struct { src: []const u8, kind: ArrowKind, stroke: Stroke, length: u8 }{
        .{ .src = "A-->B", .kind = .arrow_point, .stroke = .normal, .length = 1 },
        .{ .src = "A---B", .kind = .arrow_open, .stroke = .normal, .length = 1 },
        .{ .src = "A----B", .kind = .arrow_open, .stroke = .normal, .length = 2 },
        .{ .src = "A-----B", .kind = .arrow_open, .stroke = .normal, .length = 3 },
        .{ .src = "A--xB", .kind = .arrow_cross, .stroke = .normal, .length = 1 },
        .{ .src = "A--oB", .kind = .arrow_circle, .stroke = .normal, .length = 1 },
        .{ .src = "A--->B", .kind = .arrow_point, .stroke = .normal, .length = 2 },
        .{ .src = "A===>B", .kind = .arrow_point, .stroke = .thick, .length = 2 },
        .{ .src = "A==>B", .kind = .arrow_point, .stroke = .thick, .length = 1 },
        .{ .src = "A===B", .kind = .arrow_open, .stroke = .thick, .length = 1 },
        .{ .src = "A====B", .kind = .arrow_open, .stroke = .thick, .length = 2 },
        .{ .src = "A==xB", .kind = .arrow_cross, .stroke = .thick, .length = 1 },
        .{ .src = "A==oB", .kind = .arrow_circle, .stroke = .thick, .length = 1 },
        .{ .src = "A-.->B", .kind = .arrow_point, .stroke = .dotted, .length = 1 },
        .{ .src = "A-.-B", .kind = .arrow_open, .stroke = .dotted, .length = 1 },
        .{ .src = "A-..-B", .kind = .arrow_open, .stroke = .dotted, .length = 2 },
        .{ .src = "A-...->B", .kind = .arrow_point, .stroke = .dotted, .length = 3 },
        .{ .src = "A-..-xB", .kind = .arrow_cross, .stroke = .dotted, .length = 2 },
        .{ .src = "A<-->B", .kind = .double_arrow_point, .stroke = .normal, .length = 1 },
        .{ .src = "A x--x B", .kind = .double_arrow_cross, .stroke = .normal, .length = 1 },
        .{ .src = "A o--o B", .kind = .double_arrow_circle, .stroke = .normal, .length = 1 },
        .{ .src = "A <==> B", .kind = .double_arrow_point, .stroke = .thick, .length = 1 },
        .{ .src = "A <--> B", .kind = .double_arrow_point, .stroke = .normal, .length = 1 },
        .{ .src = "A <-.-> B", .kind = .double_arrow_point, .stroke = .dotted, .length = 1 },
        .{ .src = "A <-..-> B", .kind = .double_arrow_point, .stroke = .dotted, .length = 2 },
        .{ .src = "A x==x B", .kind = .double_arrow_cross, .stroke = .thick, .length = 1 },
        .{ .src = "A o-..-o B", .kind = .double_arrow_circle, .stroke = .dotted, .length = 2 },
        .{ .src = "A ~~~ B", .kind = .arrow_open, .stroke = .invisible, .length = 1 },
        .{ .src = "A ~~~~ B", .kind = .arrow_open, .stroke = .invisible, .length = 2 },
        .{ .src = "A---------------->B", .kind = .arrow_point, .stroke = .normal, .length = 10 },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        const src = try mem.print(&buf, "flowchart TD;{s};", .{case.src});
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try testParse(arena_state.allocator(), src);
        try testing.expectEqual(@as(usize, 1), m.edges.len);
        const e = m.edges[0];
        try testing.expectEqual(case.kind, e.kind);
        try testing.expectEqual(case.stroke, e.stroke);
        try testing.expectEqual(case.length, e.length);
        try testing.expectEqualStrings("", e.text);
        try testing.expectEqual(LabelType.text, e.label_type);
    }
}

test "edge labels pipe, inline, quoted, markdown" {
    {
        const parsed = try parseInNewArena("graph TD;A--x|text including URL space|B;");
        defer parsed.arena.deinit();
        const e = parsed.model.edges[0];
        try testing.expectEqual(ArrowKind.arrow_cross, e.kind);
        try testing.expectEqualStrings("text including URL space", e.text);
        try testing.expectEqual(LabelType.text, e.label_type);
    }
    {
        const parsed = try parseInNewArena("graph TD;A ---|This is the 123 s text|B;\nA" ++
            "---|This is the second edge" ++
            "|B;");
        defer parsed.arena.deinit();
        try testing.expectEqual(@as(usize, 2), parsed.model.edges.len);
        try testing.expectEqual(ArrowKind.arrow_open, parsed.model.edges[0].kind);
        try testing.expectEqualStrings("This is the 123 s text", parsed.model.edges[0].text);
        try testing.expectEqualStrings("This is the second edge", parsed.model.edges[1].text);
    }
    {
        const parsed = try parseInNewArena("graph TD;V-- \"test string()\" -->a[v];");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("test string()", parsed.model.edges[0].text);
        try testing.expectEqual(LabelType.string, parsed.model.edges[0].label_type);
        try testing.expectEqualStrings("v", parsed.model.findVertex("a").?.text);
    }
    {
        const parsed = try parseInNewArena("graph TD;A-- text -->B;A -. text .-> C;A ==" ++
            " text ==> D;");
        defer parsed.arena.deinit();
        try testing.expectEqual(@as(usize, 3), parsed.model.edges.len);
        try testing.expectEqualStrings("text", parsed.model.edges[0].text);
        try testing.expectEqual(ArrowKind.arrow_point, parsed.model.edges[0].kind);
        try testing.expectEqual(Stroke.dotted, parsed.model.edges[1].stroke);
        try testing.expectEqualStrings("text", parsed.model.edges[1].text);
        try testing.expectEqual(Stroke.thick, parsed.model.edges[2].stroke);
        try testing.expectEqualStrings("text", parsed.model.edges[2].text);
    }
    {
        const parsed = try parseInNewArena("graph TD;A--  hello  -->B;A-->|  spaced  |C" ++
            ";A-->|\"quoted\"|D;A-->|\"`" ++
            "md`\"|E;");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("hello", parsed.model.edges[0].text);
        try testing.expectEqualStrings("spaced", parsed.model.edges[1].text);
        try testing.expectEqual(LabelType.string, parsed.model.edges[2].label_type);
        try testing.expectEqualStrings("quoted", parsed.model.edges[2].text);
        try testing.expectEqual(LabelType.markdown, parsed.model.edges[3].label_type);
        try testing.expectEqualStrings("md", parsed.model.edges[3].text);
    }
    {
        const parsed = try parseInNewArena("flowchart\nA[\"`The cat in **the** hat`\"]-" ++
            "- \"`The *bat* in the chat`\"" ++
            " -->B[\"The dog in the hog\"] -- \"The rat in the mat\" -->C;");
        defer parsed.arena.deinit();
        try testing.expectEqual(LabelType.markdown, parsed.model.findVertex("A").?.label_type);
        try testing.expectEqualStrings("The cat in *" ++
            "*the** hat", parsed.model.findVertex("A").?.text);
        try testing.expectEqual(LabelType.string, parsed.model.findVertex("B").?.label_type);
        try testing.expectEqual(LabelType.markdown, parsed.model.edges[0].label_type);
        try testing.expectEqualStrings("The *bat* in the chat", parsed.model.edges[0].text);
        try testing.expectEqual(LabelType.string, parsed.model.edges[1].label_type);
        try testing.expectEqualStrings("The rat in the mat", parsed.model.edges[1].text);
    }
}

test "edge ids and groups" {
    {
        const parsed = try parseInNewArena("flowchart TD\nA & B e1@--> C & D\nA1 e2@--> C1 & D1");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 6), m.edges.len);
        try testing.expectEqualStrings("L_A_C_0", m.edges[0].id);
        try testing.expectEqualStrings("L_A_D_0", m.edges[1].id);
        try testing.expectEqualStrings("e1", m.edges[2].id);
        try testing.expectEqualStrings("L_B_D_0", m.edges[3].id);
        try testing.expectEqualStrings("e2", m.edges[4].id);
        try testing.expectEqualStrings("L_A1_D1_0", m.edges[5].id);
        try testing.expect(m.edges[2].is_user_defined_id);
        try testing.expect(!m.edges[0].is_user_defined_id);
        try testing.expectEqualStrings("B", m.edges[2].start);
        try testing.expectEqualStrings("C", m.edges[2].end);
    }
    {
        const parsed = try parseInNewArena("flowchart TD\nA & B e1@--> C & D\nA1 e1@--> C1 & D1");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 6), m.edges.len);
        try testing.expectEqualStrings("e1", m.edges[2].id);
        try testing.expectEqualStrings("L_A1_C1_0", m.edges[4].id);
        try testing.expectEqualStrings("L_A1_D1_0", m.edges[5].id);
    }
    {
        const parsed = try parseInNewArena("flowchart TD\nA-->B;A-->B;");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("L_A_B_0", parsed.model.edges[0].id);
        try testing.expectEqualStrings("L_A_B_2", parsed.model.edges[1].id);
    }
}

test "edge chaining and group order" {
    {
        const parsed = try parseInNewArena("graph TD\nA-->B-->C;");
        defer parsed.arena.deinit();
        try testing.expectEqual(@as(usize, 2), parsed.model.edges.len);
        try testing.expectEqualStrings("A", parsed.model.edges[0].start);
        try testing.expectEqualStrings("B", parsed.model.edges[0].end);
        try testing.expectEqualStrings("B", parsed.model.edges[1].start);
        try testing.expectEqualStrings("C", parsed.model.edges[1].end);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA & B--> C & D;");
        defer parsed.arena.deinit();
        const want = [_][2][]const u8{
            .{ "A", "C" }, .{ "A", "D" }, .{ "B", "C" }, .{ "B", "D" },
        };
        try testing.expectEqual(@as(usize, 4), parsed.model.edges.len);
        for (want, 0..) |pair, i| {
            try testing.expectEqualStrings(pair[0], parsed.model.edges[i].start);
            try testing.expectEqualStrings(pair[1], parsed.model.edges[i].end);
        }
    }
    {
        const parsed = try parseInNewArena("graph TD\nA --> B & B2 & C --> D2;");
        defer parsed.arena.deinit();
        const want = [_][2][]const u8{
            .{ "A", "B" },  .{ "A", "B2" },  .{ "A", "C" },
            .{ "B", "D2" }, .{ "B2", "D2" }, .{ "C", "D2" },
        };
        try testing.expectEqual(@as(usize, 6), parsed.model.edges.len);
        for (want, 0..) |pair, i| {
            try testing.expectEqualStrings(pair[0], parsed.model.edges[i].start);
            try testing.expectEqualStrings(pair[1], parsed.model.edges[i].end);
        }
    }
    {
        const parsed = try parseInNewArena("graph TD\nA[ h ] -- hello --> B[\" test \"]" ++
            ":::exClass & C --> D;\nclas" ++
            "sDef exClass background:#bbb,border:1px solid red;");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("hello", m.edges[0].text);
        try testing.expectEqualStrings("hello", m.edges[1].text);
        try testing.expectEqualStrings("", m.edges[2].text);
        try testing.expectEqualStrings("", m.edges[3].text);
        try testing.expectEqualStrings("exClass", m.findVertex("B").?.classes[0]);
        try testing.expectEqualStrings("h", m.findVertex("A").?.text);
    }
}

test "shape metadata basic, spacing, and multiline" {
    const parsed = try parseInNewArena(
        "flowchart TB\n" ++
            "D@{ shape: rounded}\n" ++
            "E@{       shape: rounded}\n" ++
            "F@{ shape: rounded         }\n" ++
            "G@{ shape: rounded , label: \"GG\"}\n" ++
            "H@{ shape: 'rect' }\n",
    );
    defer parsed.arena.deinit();
    const m = parsed.model;
    try testing.expectEqual(@as(usize, 5), m.vertices.len);
    for ([_][]const u8{ "D", "E", "F" }) |id| {
        const v = m.findVertex(id).?;
        try testing.expectEqual(Shape.rounded, v.shape);
        try testing.expectEqualStrings("rounded", v.legacy_type.?);
        try testing.expectEqualStrings(id, v.text);
    }
    const g = m.findVertex("G").?;
    try testing.expectEqual(Shape.rounded, g.shape);
    try testing.expectEqualStrings("GG", g.text);
    try testing.expectEqual(LabelType.markdown, g.label_type);
    const h = m.findVertex("H").?;
    try testing.expectEqual(Shape.rect, h.shape);
    try testing.expectEqualStrings("rect", h.legacy_type.?);
}

test "shape metadata ampersand and edge chains" {
    {
        const parsed = try parseInNewArena("flowchart TB\nD@{ shape: rounded } & E");
        defer parsed.arena.deinit();
        try testing.expectEqual(@as(usize, 2), parsed.model.vertices.len);
        try testing.expectEqual(Shape.rounded, parsed.model.vertices[0].shape);
        try testing.expectEqualStrings("D", parsed.model.vertices[0].text);
        try testing.expectEqualStrings("E", parsed.model.vertices[1].text);
    }
    {
        const parsed = try parseInNewArena("flowchart TB\nD@{ shape: rounded } --> E");
        defer parsed.arena.deinit();
        try testing.expectEqual(@as(usize, 2), parsed.model.vertices.len);
        try testing.expectEqual(@as(usize, 1), parsed.model.edges.len);
        try testing.expectEqual(Shape.rounded, parsed.model.findVertex("D").?.shape);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TB\n" ++
                "D@{ shape: rounded } & E@{ shape: rounded } --> F@{ shape: rounded } &" ++
                " G@{ shape: rounded }",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 4), m.vertices.len);
        for (m.vertices) |v| try testing.expectEqual(Shape.rounded, v.shape);
        try testing.expectEqual(@as(usize, 4), m.edges.len);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TB\n" ++
                "D@{ shape: rounded } & E@{ shape: rounded } --> F{ shape: rounded } & " ++
                "G{ shape: rounded }    ",
        );
        defer parsed.arena.deinit();
        try testing.expectEqual(@as(usize, 4), parsed.model.vertices.len);
        try testing.expectEqual(Shape.rounded, parsed.model.vertices[0].shape);
        try testing.expectEqual(Shape.rounded, parsed.model.vertices[1].shape);
    }
}

test "shape metadata multiline, block scalar, quoted braces and at" {
    {
        const parsed = try parseInNewArena(
            "flowchart TB\n" ++
                "A --> D@{\n" ++
                "  shape: circle\n" ++
                "  other: \"clock\"\n" ++
                "}\n",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 2), m.vertices.len);
        try testing.expectEqual(Shape.rect, m.vertices[0].shape);
        try testing.expectEqual(Shape.circle, m.vertices[1].shape);
        try testing.expectEqualStrings("D", m.vertices[1].text);
        try testing.expectEqual(@as(usize, 1), m.edges.len);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TB\n" ++
                "A@{\n" ++
                "  label: \"This is }\"\n" ++
                "  other: \"clock\"\n" ++
                "}\n",
        );
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("This is }", parsed.model.vertices[0].text);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TB\n" ++
                "A@{\n" ++
                "  label: \"This is a string with}\"\n" ++
                "  other: \"clock\"\n" ++
                "}\n",
        );
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("This is a string with}", parsed.model.vertices[0].text);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TB\n" ++
                "A@{\n" ++
                "  label: \"This is a string with @\"\n" ++
                "  other: \"clock\"\n" ++
                "}\n",
        );
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("This is a string with @", parsed.model.vertices[0].text);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TB\n" ++
                "A@{\n" ++
                "  label: |\n" ++
                "    This is a\n" ++
                "    multiline string\n" ++
                "  other: \"clock\"\n" ++
                "}\n",
        );
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("This is a\nmulti" ++
            "line string\n", parsed.model.vertices[0].text);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TB\n" ++
                "A@{\n" ++
                "  label: \"This is a\n" ++
                "    multiline string\"\n" ++
                "  other: \"clock\"\n" ++
                "}\n",
        );
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("This is a<br/>mu" ++
            "ltiline string", parsed.model.vertices[0].text);
    }
}

test "shape metadata label overrides and image/icon metadata" {
    {
        const parsed = try parseInNewArena(
            "flowchart TB\n" ++
                "A[hello]\n" ++
                "B@{\n" ++
                "  shape: circle\n" ++
                "  other: \"clock\"\n" ++
                "}\n" ++
                "C[Hello]@{\n" ++
                "  shape: circle\n" ++
                "  other: \"clock\"\n" ++
                "}\n",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("hello", m.findVertex("A").?.text);
        try testing.expectEqualStrings("B", m.findVertex("B").?.text);
        try testing.expectEqual(Shape.circle, m.findVertex("B").?.shape);
        try testing.expectEqualStrings("Hello", m.findVertex("C").?.text);
        try testing.expectEqual(Shape.circle, m.findVertex("C").?.shape);
        try testing.expectEqual(@as(usize, 2), m.findVertex("B").?.metadata.len);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TD\n" ++
                "A@{ icon: \"fa:user\", form: \"square\", label: \"User Icon\", pos: \"" ++
                "t\", h: 60 }\n" ++
                "B@{ img: \"https://mermaid.js.org/favicon.svg\", label: \"My example i" ++
                "mage label\", pos: \"t\", h: 60, constraint: \"on\" }\n" ++
                "C@{ icon: \"fa:user\" }\n" ++
                "D@{ label: \"Explicit\", labelType: \"text\" }\n",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        const a = m.findVertex("A").?;
        try testing.expectEqualStrings("fa:user", a.icon.?);
        try testing.expectEqualStrings("square", a.form.?);
        try testing.expectEqualStrings("User Icon", a.text);
        try testing.expectEqualStrings("t", a.pos.?);
        try testing.expectEqual(@as(f64, 60), a.asset_height.?);
        try testing.expectEqual(LabelType.markdown, a.label_type);
        const b = m.findVertex("B").?;
        try testing.expectEqualStrings("https://mermaid.js.org/favicon.svg", b.img.?);
        try testing.expectEqualStrings("My example image label", b.text);
        try testing.expectEqualStrings("on", b.constraint.?);
        try testing.expectEqual(@as(f64, 60), b.asset_height.?);
        const c = m.findVertex("C").?;
        try testing.expectEqualStrings("", c.text);
        const d = m.findVertex("D").?;
        try testing.expectEqualStrings("Explicit", d.text);
        try testing.expectEqual(LabelType.text, d.label_type);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TB\n" ++
                "n2[\"label for n2\"] & n4@{ label: \"label for n4\"} & n5@{ label: \"l" ++
                "abel for n5\"}\n",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 3), m.vertices.len);
        try testing.expectEqualStrings("label for n2", m.vertices[0].text);
        try testing.expectEqualStrings("label for n4", m.vertices[1].text);
        try testing.expectEqualStrings("label for n5", m.vertices[2].text);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TD\n" ++
                "A[\"A\"] --> B[\"for B\"] & C@{ label: \"for c\"} & E@{label : \"for E\"}\n" ++
                "D@{label: \"for D\"}\n",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 5), m.vertices.len);
        try testing.expectEqualStrings("A", m.vertices[0].text);
        try testing.expectEqualStrings("for B", m.vertices[1].text);
        try testing.expectEqualStrings("for c", m.vertices[2].text);
        try testing.expectEqualStrings("for E", m.vertices[3].text);
        try testing.expectEqualStrings("for D", m.vertices[4].text);
    }
}

test "shape metadata validation errors and unknown keys" {
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const diag = try expectParseError(
            arena_state.allocator(),
            "flowchart TB\nA@{ shape: this-shape-does-not-exist }\n",
            error.InvalidShape,
        );
        try testing.expectEqualStrings("No such shape: this-shape-does-not-exist.", diag.message);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const diag = try expectParseError(
            arena_state.allocator(),
            "flowchart TB\nA@{ shape: rect_left_inv_arrow }\n",
            error.InvalidShape,
        );
        try testing.expectEqualStrings(
            "No such shape: rect_left_inv_arrow. Shape names should be lowercase.",
            diag.message,
        );
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const diag = try expectParseError(
            arena_state.allocator(),
            "flowchart TB\nA@{ shape: Rounded }\n",
            error.InvalidShape,
        );
        try testing.expectEqualStrings(
            "No such shape: Rounded. Shape names should be lowercase.",
            diag.message,
        );
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const diag = try expectParseError(
            arena_state.allocator(),
            "flowchart TB\nA@{ shape rounded }\n",
            error.SyntaxError,
        );
        try testing.expectEqualStrings("Invalid metadata", diag.message);
    }
    {
        const parsed = try parseInNewArena("flowchart TB\nA@{ other: \"clock\", shape: " ++
            "rounded }\n");
        defer parsed.arena.deinit();
        try testing.expectEqual(Shape.rounded, parsed.model.vertices[0].shape);
    }
}

test "all documented @shape values are accepted" {
    const names = [_][]const u8{
        "manual-file", "manual-input", "docs",       "procs",    "paper-tape",
        "rect",        "rounded",      "stadium",    "subproc",  "cyl",
        "circle",      "odd",          "diamond",    "hex",      "lean-r",
        "lean-l",      "datastore",    "trap-b",     "trap-t",   "dbl-circ",
        "text",        "notch-rect",   "lin-rect",   "sm-circ",  "framed-circle",
        "fork",        "hourglass",    "comment",    "brace-r",  "braces",
        "bolt",        "doc",          "delay",      "das",      "lin-cyl",
        "curv-trap",   "div-rect",     "tri",        "win-pane", "f-circ",
        "lin-doc",     "notch-pent",   "flip-tri",   "sl-rect",  "processes",
        "flag",        "bow-rect",     "cross-circ", "tag-doc",  "tag-rect",
    };
    for (names) |name| {
        var buf: [160]u8 = undefined;
        const src = try mem.print(
            &buf,
            "flowchart TD\nA@{{ shape: {s}, label: \"L\" }}",
            .{name},
        );
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try testParse(arena_state.allocator(), src);
        const v = m.vertices[0];
        try testing.expectEqualStrings(name, v.legacy_type.?);
        try testing.expectEqualStrings("L", v.text);
        try testing.expectEqual(LabelType.markdown, v.label_type);
    }
}

test "edge metadata animate, animation, curve and routing" {
    {
        const parsed = try parseInNewArena(
            "flowchart TD\n" ++
                "A e1@--> B\n" ++
                "C e2@--> D\n" ++
                "E e3@--> F\n" ++
                "e1@{ animate: true }\n" ++
                "e2@{ animate: false }\n" ++
                "e3@{ animate: true }\n" ++
                "e3@{ animate: false }\n",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 6), m.vertices.len);
        try testing.expectEqual(@as(usize, 3), m.edges.len);
        try testing.expectEqual(@as(?bool, true), m.edges[0].animate);
        try testing.expectEqual(@as(?bool, false), m.edges[1].animate);
        try testing.expectEqual(@as(?bool, false), m.edges[2].animate);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TD\n" ++
                "A e1@--> B\n" ++
                "e1@{ animation: fast }\n" ++
                "e1@{ curve: basis }\n",
        );
        defer parsed.arena.deinit();
        const e = parsed.model.edges[0];
        try testing.expectEqualStrings("fast", e.animation.?);
        try testing.expectEqualStrings("basis", e.curve.?);
        try testing.expectEqualStrings("basis", e.interpolate.?);
        try testing.expectEqual(@as(usize, 2), parsed.model.vertices.len);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TD\n" ++
                "A e1@-->B\n" ++
                "A uniqueName@-->C\n" ++
                "e1@{curve: monotoneX}\n" ++
                "uniqueName@{curve: catmullRom}\n" ++
                "linkStyle default interpolate linear\n",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("monotoneX", m.edges[0].interpolate.?);
        try testing.expectEqualStrings("catmullRom", m.edges[1].interpolate.?);
        try testing.expectEqualStrings("linear", m.default_interpolate.?);
        try testing.expectEqualStrings("monotoneX", m.edgeCurve(&m.edges[0]).?);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TD\n" ++
                "A e1@-->B-->D\n" ++
                "A-->C e4@-->D-->E\n" ++
                "linkStyle default interpolate linear\n" ++
                "linkStyle 1 interpolate basis\n" ++
                "e1@{curve: monotoneX}\n" ++
                "e4@{curve: stepBefore}\n",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("monotoneX", m.edges[0].interpolate.?);
        try testing.expectEqualStrings("basis", m.edges[1].interpolate.?);
        try testing.expectEqualStrings("stepBefore", m.edges[3].interpolate.?);
        try testing.expectEqualStrings("linear", m.default_interpolate.?);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nA e1@-->B\nA@{ shape: 'rect' }\n",
        );
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("id1", "id1");
        try testing.expectEqualStrings("e1", parsed.model.edges[0].id);
        try testing.expectEqual(Shape.rect, parsed.model.findVertex("A").?.shape);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nA id1@-->B\nA@{ shape: 'rect' }\n",
        );
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("id1", parsed.model.edges[0].id);
    }
}

test "style statements" {
    {
        const parsed = try parseInNewArena("graph TD;style Q background:#fff;");
        defer parsed.arena.deinit();
        const q = parsed.model.findVertex("Q").?;
        try testing.expectEqual(@as(usize, 1), q.styles.len);
        try testing.expectEqualStrings("background:#fff", q.styles[0]);
        try testing.expectEqualStrings("Q", q.text);
    }
    {
        const parsed = try parseInNewArena("graph TD;style R background:#fff,border:1px" ++
            " solid red;");
        defer parsed.arena.deinit();
        const r = parsed.model.findVertex("R").?;
        try testing.expectEqual(@as(usize, 2), r.styles.len);
        try testing.expectEqualStrings("background:#fff", r.styles[0]);
        try testing.expectEqualStrings("border:1px solid red", r.styles[1]);
    }
    {
        const parsed = try parseInNewArena("graph TD;S-->T;\nstyle S background:#aaa;\n" ++
            "style T background:#bbb,bor" ++
            "der:1px solid red;");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 1), m.findVertex("S").?.styles.len);
        try testing.expectEqual(@as(usize, 2), m.findVertex("T").?.styles.len);
        try testing.expectEqualStrings("background:#aaa", m.findVertex("S").?.styles[0]);
        try testing.expectEqualStrings("background:#bbb", m.findVertex("T").?.styles[0]);
        try testing.expectEqualStrings("border:1px solid red", m.findVertex("T").?.styles[1]);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nstyle A fill:#f9f,stroke:#" ++
            "333,stroke-width:4px\nstyle" ++
            " B background:  #bbb");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("background:  #bbb", m.findVertex("B").?.styles[0]);
        try testing.expectEqual(@as(usize, 3), m.findVertex("A").?.styles.len);
    }
    {
        const parsed = try parseInNewArena("graph TD;A[Hello];style A fill:#f00;");
        defer parsed.arena.deinit();
        const a = parsed.model.findVertex("A").?;
        try testing.expectEqualStrings("Hello", a.text);
        try testing.expectEqualStrings("fill:#f00", a.styles[0]);
    }
    {
        const parsed = try parseInNewArena("graph TD;\nAA-->BB;\nstyle A fill:#f00;");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("fill:#f00", parsed.model.findVertex("A").?.styles[0]);
        try testing.expectEqualStrings("A", parsed.model.findVertex("A").?.text);
        try testing.expect(parsed.model.findVertex("AA") != null);
        try testing.expect(parsed.model.findVertex("BB") != null);
    }
}

test "classDef and text styles" {
    {
        const parsed = try parseInNewArena("graph TD;classDef exClass background:#bbb,b" ++
            "order:1px solid red;");
        defer parsed.arena.deinit();
        const c = parsed.model.findClassDef("exClass").?;
        try testing.expectEqual(@as(usize, 2), c.styles.len);
        try testing.expectEqualStrings("background:#bbb", c.styles[0]);
        try testing.expectEqualStrings("border:1px solid red", c.styles[1]);
    }
    {
        const parsed = try parseInNewArena("graph TD;classDef firstClass,secondClass ba" ++
            "ckground:#bbb,border:1px so" ++
            "lid red;");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expect(m.findClassDef("firstClass") != null);
        try testing.expect(m.findClassDef("secondClass") != null);
        try testing.expectEqualStrings("background:#" ++
            "bbb", m.findClassDef("secondClass").?.styles[0]);
        try testing.expectEqual(@as(usize, 2), m.classes.len);
    }
    {
        const parsed = try parseInNewArena("graph TD;classDef exClass background:  #bbb" ++
            ",border:1.5px solid red;");
        defer parsed.arena.deinit();
        const c = parsed.model.findClassDef("exClass").?;
        try testing.expectEqualStrings("background:  #bbb", c.styles[0]);
        try testing.expectEqualStrings("border:1.5px solid red", c.styles[1]);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclassDef exClass fill:#f96" ++
            ",stroke:#333,stroke-width:4" ++
            "px,font-size:50%,font-style:bold;");
        defer parsed.arena.deinit();
        const c = parsed.model.findClassDef("exClass").?;
        try testing.expectEqual(@as(usize, 5), c.styles.len);
        try testing.expectEqualStrings("font-size:50%", c.styles[3]);
        try testing.expectEqualStrings("font-style:bold", c.styles[4]);
    }
    {
        const parsed = try parseInNewArena("graph LR\nclassDef hot fill:#f00,stroke:#00" ++
            "0,color:#fff,stroke-width:2");
        defer parsed.arena.deinit();
        const c = parsed.model.findClassDef("hot").?;
        try testing.expectEqual(@as(usize, 4), c.styles.len);
        try testing.expectEqual(@as(usize, 1), c.text_styles.len);
        try testing.expectEqualStrings("color:#fff", c.text_styles[0]);
    }
    {
        const parsed = try parseInNewArena("graph TD\nclassDef exClass stroke-dasharray: 9\\,5");
        defer parsed.arena.deinit();
        const c = parsed.model.findClassDef("exClass").?;
        try testing.expectEqual(@as(usize, 1), c.styles.len);
        try testing.expectEqualStrings("stroke-dasharray: 9,5", c.styles[0]);
    }
    {
        const parsed = try parseInNewArena("graph TD\nclassDef animate stroke-dasharray" ++
            ": 9,5,stroke-dashoffset: 90" ++
            "0,animation: dash 25s linear infinite;");
        defer parsed.arena.deinit();
        const c = parsed.model.findClassDef("animate").?;
        try testing.expectEqual(@as(usize, 4), c.styles.len);
    }
}

test "class application to vertices, edges, subgraphs and inline classes" {
    {
        const parsed = try parseInNewArena("graph TD\nclassDef exClass background:#bbb\n" ++
            "a-->b;\na_a-->b_b;\nclass " ++
            "a,b,a_a exClass;");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("exClass", m.findVertex("a").?.classes[0]);
        try testing.expectEqualStrings("exClass", m.findVertex("a_a").?.classes[0]);
        try testing.expectEqualStrings("exClass", m.findVertex("b").?.classes[0]);
        try testing.expectEqual(@as(usize, 0), m.findVertex("b_b").?.classes.len);
    }
    {
        const parsed = try parseInNewArena("graph TD\nclassDef exClass background:#bbb\n" ++
            "A[test]:::exClass-->B[test" ++
            "2]:::exClass;");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("exClass", m.findVertex("A").?.classes[0]);
        try testing.expectEqualStrings("exClass", m.findVertex("B").?.classes[0]);
        try testing.expectEqualStrings("test", m.findVertex("A").?.text);
    }
    {
        const parsed = try parseInNewArena("graph TD\nclassDef foo stroke:#f00\nclassDe" ++
            "f bar stroke:#0f0\nA:::foo," ++
            "bar --> B;");
        defer parsed.arena.deinit();
        const a = parsed.model.findVertex("A").?;
        try testing.expectEqual(@as(usize, 2), a.classes.len);
        try testing.expectEqualStrings("foo", a.classes[0]);
        try testing.expectEqualStrings("bar", a.classes[1]);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA & B:::C1 & D:::C1 --> E:::C2\nc" ++
            "lassDef C1 stroke-dasharray" ++
            ":4\nclassDef C2 stroke-dasharray:6");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 0), m.findVertex("A").?.classes.len);
        try testing.expectEqualStrings("C1", m.findVertex("B").?.classes[0]);
        try testing.expectEqualStrings("C1", m.findVertex("D").?.classes[0]);
        try testing.expectEqualStrings("C2", m.findVertex("E").?.classes[0]);
    }
    {
        const parsed = try parseInNewArena("flowchart LR\nA e1@--> B\nclassDef animate " ++
            "stroke-dashoffset: 900\ncla" ++
            "ss e1 animate\n");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("animate", m.edges[0].classes[0]);
        try testing.expect(m.findVertex("e1") == null);
    }
    {
        const parsed = try parseInNewArena("flowchart LR\nsubgraph S\n x\nend\nclassDef" ++
            " hot fill:#f00\nclass S hot");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("hot", m.findSubgraph("S").?.classes[0]);
    }
    {
        const parsed = try parseInNewArena("graph LR\n__proto__ --> A;\nclassDef __prot" ++
            "o__ color:#ffffff,fill:#000" ++
            "000;\nclass __proto__ __proto__;\nconstructor-->B");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expect(m.findClassDef("__proto__") != null);
        try testing.expectEqualStrings("__proto__", m.findVertex("__proto__").?.classes[0]);
        try testing.expect(m.findVertex("constructor") != null);
    }
}

test "linkStyle styles and interpolation" {
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nlinkStyle 0 stroke-width:1px;");
        defer parsed.arena.deinit();
        const e = parsed.model.edges[0];
        try testing.expectEqual(@as(usize, 2), e.styles.len);
        try testing.expectEqualStrings("stroke-width:1px", e.styles[0]);
        try testing.expectEqualStrings("fill:none", e.styles[1]);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nlinkStyle 0 fill:#f00,stro" ++
            "ke-width:1px;");
        defer parsed.arena.deinit();
        const e = parsed.model.edges[0];
        try testing.expectEqual(@as(usize, 2), e.styles.len);
        try testing.expectEqualStrings("fill:#f00", e.styles[0]);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nlinkStyle default stroke-width:1px;");
        defer parsed.arena.deinit();
        try testing.expectEqual(@as(usize, 1), parsed.model.default_link_style.len);
        try testing.expectEqualStrings("stroke-width:1px", parsed.model.default_link_style[0]);
        try testing.expectEqual(@as(usize, 0), parsed.model.edges[0].styles.len);
    }
    {
        const parsed = try parseInNewArena(
            "graph TD\nA-->B\nA-->C\nlinkStyle 0,1 interpolate basis stroke-width:1px;",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("basis", m.edges[0].interpolate.?);
        try testing.expectEqualStrings("basis", m.edges[1].interpolate.?);
        try testing.expectEqualStrings("stroke-width:1px", m.edges[1].styles[0]);
        try testing.expectEqualStrings("fill:none", m.edges[1].styles[1]);
    }
    {
        const parsed = try parseInNewArena(
            "graph TD\nA-->B\nA-->C\nlinkStyle 0,1 stroke-width:1px;",
        );
        defer parsed.arena.deinit();
        try testing.expectEqual(@as(usize, 2), parsed.model.edges.len);
    }
    {
        const parsed = try parseInNewArena(
            "graph TD\nA-->B\nlinkStyle default interpolate linear\nlinkStyle defau" ++
                "lt interpolate basis\n",
        );
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("basis", parsed.model.default_interpolate.?);
    }
}

test "linkStyle out of bounds error message" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const diag = try expectParseError(
        arena_state.allocator(),
        "graph TD\nA-->B\nlinkStyle 1 stroke-width:1px;",
        error.LinkStyleOutOfBounds,
    );
    try testing.expectEqualStrings(
        "The index 1 for linkStyle is out of bounds. Valid indices for linkStyl" ++
            "e are between 0 and 0. " ++
            "(Help: Ensure that the index is within the range of existing edges.)",
        diag.message,
    );
}

test "subgraph headers, titles, ids and member order" {
    {
        const parsed = try parseInNewArena("graph TB\nsubgraph One\n\ta1-->a2\nend");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 1), m.subgraphs.len);
        const sg = m.subgraphs[0];
        try testing.expectEqual(@as(usize, 2), sg.nodes.len);
        try testing.expectEqualStrings("a2", sg.nodes[0]);
        try testing.expectEqualStrings("a1", sg.nodes[1]);
        try testing.expectEqualStrings("One", sg.title);
        try testing.expectEqualStrings("One", sg.id);
        try testing.expectEqual(LabelType.text, sg.label_type);
        try testing.expect(sg.dir == null);
    }
    {
        const parsed = try parseInNewArena("graph TB\nsubgraph One\n\ta1-->a2-->a3\nend");
        defer parsed.arena.deinit();
        const sg = parsed.model.subgraphs[0];
        try testing.expectEqual(@as(usize, 3), sg.nodes.len);
        try testing.expectEqualStrings("a3", sg.nodes[0]);
        try testing.expectEqualStrings("a2", sg.nodes[1]);
        try testing.expectEqualStrings("a1", sg.nodes[2]);
    }
    {
        const parsed = try parseInNewArena("graph TB\nsubgraph \"Some Title\"\n\ta1-->a2\nend");
        defer parsed.arena.deinit();
        const sg = parsed.model.subgraphs[0];
        try testing.expectEqualStrings("subGraph0", sg.id);
        try testing.expectEqualStrings("Some Title", sg.title);
        try testing.expectEqual(LabelType.text, sg.label_type);
        try testing.expectEqual(@as(usize, 2), sg.nodes.len);
    }
    {
        const parsed = try parseInNewArena("graph TB\nsubgraph some-id[Some Title]\n\ta" ++
            "1-->a2\nend");
        defer parsed.arena.deinit();
        const sg = parsed.model.subgraphs[0];
        try testing.expectEqualStrings("some-id", sg.id);
        try testing.expectEqualStrings("Some Title", sg.title);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA[Christmas] -->|Get money| B(Go " ++
            "shopping)\nsubgraph 1test\n" ++
            "A\nend");
        defer parsed.arena.deinit();
        const sg = parsed.model.subgraphs[0];
        try testing.expectEqualStrings("1test", sg.id);
        try testing.expectEqual(@as(usize, 1), sg.nodes.len);
        try testing.expectEqualStrings("A", sg.nodes[0]);
    }
    {
        const parsed = try parseInNewArena("graph TD;A-->B;subgraph \"title in quotes\"" ++
            ";c-->d;end;");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 1), m.subgraphs.len);
        try testing.expectEqualStrings("title in quotes", m.subgraphs[0].title);
        try testing.expectEqualStrings("subGraph0", m.subgraphs[0].id);
        try testing.expectEqual(ArrowKind.arrow_point, m.edges[0].kind);
    }
    {
        const parsed = try parseInNewArena("graph TD;A-->B;subgraph old style that is b" ++
            "roken;c-->d;end;");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("old style that is broken", parsed.model.subgraphs[0].title);
    }
    {
        const parsed = try parseInNewArena("graph TD;A-->B;subgraph a-b-c;c-->d;end;");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("a-b-c", parsed.model.subgraphs[0].title);
        try testing.expectEqualStrings("a-b-c", parsed.model.subgraphs[0].id);
    }
    {
        const parsed = try parseInNewArena("graph TD;A-->B;subgraph uid1[text of doom];c-->d;end;");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("text of doom", parsed.model.subgraphs[0].title);
        try testing.expectEqualStrings("uid1", parsed.model.subgraphs[0].id);
    }
    {
        const parsed = try parseInNewArena("graph TD;A-->B;subgraph uid2[\"text of doom\"" ++
            "];c-->d;end;");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("text of doom", parsed.model.subgraphs[0].title);
        try testing.expectEqualStrings("uid2", parsed.model.subgraphs[0].id);
        try testing.expectEqual(LabelType.string, parsed.model.subgraphs[0].label_type);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nsubgraph myTitle   \n\n   " ++
            " c-->d \nend\n");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 1), m.subgraphs.len);
        try testing.expectEqualStrings("myTitle", m.subgraphs[0].title);
        try testing.expectEqualStrings("subGraph0", m.subgraphs[0].id);
    }
}

test "subgraph markdown titles and labels" {
    const src =
        "flowchart LR\n" ++
        "subgraph \"One\"\n" ++
        "  a(\"`The **cat**\n  in the hat`\") -- \"1o\" --> b{{\"`The **dog** in the hog`\"}}\n" ++
        "end\n" ++
        "subgraph \"`**Two**`\"\n" ++
        "  c(\"`The **cat**\n  in the hat`\") -- \"`1o **ipa**`\" --> d(\"The d" ++
        "og in the hog\")\n" ++
        "end";
    const parsed = try parseInNewArena(src);
    defer parsed.arena.deinit();
    const m = parsed.model;
    try testing.expectEqual(@as(usize, 2), m.subgraphs.len);
    try testing.expectEqualStrings("One", m.subgraphs[0].title);
    try testing.expectEqual(LabelType.text, m.subgraphs[0].label_type);
    try testing.expectEqual(@as(usize, 2), m.subgraphs[0].nodes.len);
    try testing.expectEqualStrings("**Two**", m.subgraphs[1].title);
    try testing.expectEqual(LabelType.markdown, m.subgraphs[1].label_type);
    try testing.expectEqual(@as(usize, 2), m.subgraphs[1].nodes.len);
    try testing.expectEqualStrings("The **cat**\n  in the hat", m.findVertex("a").?.text);
    try testing.expectEqual(LabelType.markdown, m.findVertex("a").?.label_type);
    try testing.expectEqualStrings("1o", m.edges[0].text);
    try testing.expectEqual(LabelType.string, m.edges[0].label_type);
    try testing.expectEqualStrings("1o **ipa**", m.edges[1].text);
    try testing.expectEqual(LabelType.markdown, m.edges[1].label_type);
}

test "subgraph nesting, direction, and ordering" {
    {
        const parsed = try parseInNewArena(
            "flowchart TB\n" ++
                "subgraph A\n" ++
                "  direction BT\n" ++
                "  a --> b\n" ++
                "  direction RL\n" ++
                "end",
        );
        defer parsed.arena.deinit();
        const sg = parsed.model.subgraphs[0];
        try testing.expectEqualStrings("RL", sg.dir.?);
        try testing.expectEqual(Direction.RL, sg.directionValue().?);
        try testing.expectEqual(@as(usize, 2), sg.nodes.len);
        try testing.expectEqualStrings("b", sg.nodes[0]);
        try testing.expectEqualStrings("a", sg.nodes[1]);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TB\n" ++
                "  subgraph A\n" ++
                "    direction RL\n" ++
                "    b-->B\n" ++
                "    a\n" ++
                "  end\n" ++
                "  a-->c\n" ++
                "  subgraph B\n" ++
                "    direction LR\n" ++
                "    c\n" ++
                "  end",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 2), m.subgraphs.len);
        const a = m.findSubgraph("A").?;
        const b = m.findSubgraph("B").?;
        try testing.expectEqual(@as(usize, 1), b.nodes.len);
        try testing.expectEqualStrings("c", b.nodes[0]);
        try testing.expectEqualStrings("LR", b.dir.?);
        try testing.expectEqualStrings("RL", a.dir.?);
        try testing.expectEqual(@as(usize, 3), a.nodes.len);
        try testing.expect(containsString(a.nodes, "B"));
        try testing.expect(containsString(a.nodes, "b"));
        try testing.expect(containsString(a.nodes, "a"));
        try testing.expect(!containsString(a.nodes, "c"));
    }
    {
        const parsed = try parseInNewArena(
            "\n      graph LR\n" ++
                "        subgraph WithTD\n" ++
                "          direction TD\n" ++
                "          A1 --> A2\n" ++
                "        end\n    ",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 1), m.subgraphs.len);
        const sg = m.subgraphs[0];
        try testing.expectEqualStrings("TD", sg.dir.?);
        try testing.expectEqual(Direction.TB, sg.directionValue().?);
        try testing.expect(containsString(sg.nodes, "A1"));
        try testing.expect(containsString(sg.nodes, "A2"));
    }
    {
        const parsed = try parseInNewArena(
            "flowchart LR\n" ++
                "  subgraph TOP\n" ++
                "    direction TB\n" ++
                "    subgraph B1\n" ++
                "        direction RL\n" ++
                "        i1 -->f1\n" ++
                "    end\n" ++
                "    subgraph B2\n" ++
                "        direction BT\n" ++
                "        i2 -->f2\n" ++
                "    end\n" ++
                "  end\n" ++
                "  A --> TOP --> B\n" ++
                "  B1 --> B2\n",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 3), m.subgraphs.len);
        try testing.expectEqualStrings("B1", m.subgraphs[0].id);
        try testing.expectEqualStrings("B2", m.subgraphs[1].id);
        try testing.expectEqualStrings("TOP", m.subgraphs[2].id);
        try testing.expectEqualStrings("RL", m.findSubgraph("B1").?.dir.?);
        try testing.expectEqualStrings("BT", m.findSubgraph("B2").?.dir.?);
        try testing.expectEqualStrings("TB", m.findSubgraph("TOP").?.dir.?);
        try testing.expectEqual(@as(usize, 2), m.findSubgraph("TOP").?.nodes.len);
        try testing.expectEqualStrings("B1", m.findSubgraph("TOP").?.nodes[0]);
        try testing.expectEqualStrings("B2", m.findSubgraph("TOP").?.nodes[1]);
        try testing.expect(m.findVertex("TOP") != null);
        try testing.expect(m.findVertex("B1") != null);
        const edges = [_][2][]const u8{ .{ "A", "TOP" }, .{ "TOP", "B" }, .{ "B1", "B2" } };
        try testing.expectEqual(@as(usize, 5), m.edges.len);
        try testing.expectEqualStrings("i1", m.edges[0].start);
        try testing.expectEqualStrings("f1", m.edges[0].end);
        try testing.expectEqualStrings("i2", m.edges[1].start);
        for (edges, 0..) |pair, i| {
            try testing.expectEqualStrings(pair[0], m.edges[i + 2].start);
            try testing.expectEqualStrings(pair[1], m.edges[i + 2].end);
        }
    }
}

test "subgraph auto id counting and repeated ids" {
    {
        const parsed = try parseInNewArena(
            "flowchart LR\n" ++
                "subgraph A\n  a\nend\n" ++
                "subgraph B\n  b\nend\n" ++
                "subgraph \"Same Title\"\n  c\nend\n" ++
                "subgraph \"Same Title\"\n  d\nend",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 4), m.subgraphs.len);
        try testing.expectEqualStrings("A", m.subgraphs[0].id);
        try testing.expectEqualStrings("B", m.subgraphs[1].id);
        try testing.expectEqualStrings("subGraph2", m.subgraphs[2].id);
        try testing.expectEqualStrings("subGraph3", m.subgraphs[3].id);
        try testing.expectEqualStrings("c", m.findSubgraph("subGraph2").?.nodes[0]);
        try testing.expectEqualStrings("d", m.findSubgraph("subGraph3").?.nodes[0]);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nsubgraph S\n  x\nend\nsubgraph S\n  y\nend",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 1), m.subgraphs.len);
        try testing.expectEqualStrings("S", m.subgraphs[0].id);
        try testing.expectEqual(@as(usize, 2), m.subgraphs[0].nodes.len);
        try testing.expectEqualStrings("x", m.subgraphs[0].nodes[0]);
        try testing.expectEqualStrings("y", m.subgraphs[0].nodes[1]);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nsubgraph S [First]\n  x\nend\nsubgraph S [Second]\n  y\nend",
        );
        defer parsed.arena.deinit();
        const sg = parsed.model.subgraphs[0];
        try testing.expectEqualStrings("First", sg.title);
        try testing.expectEqualStrings("S", sg.id);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nsubgraph S\n  subgraph S\n    x\n  end\n  y\nend",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 1), m.subgraphs.len);
        const sg = m.subgraphs[0];
        try testing.expect(!containsString(sg.nodes, "S"));
        try testing.expect(containsString(sg.nodes, "x"));
        try testing.expect(containsString(sg.nodes, "y"));
    }
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nsubgraph S\nend\nsubgraph S\n  subgraph T\n    y\n  end\nend",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 2), m.subgraphs.len);
        try testing.expectEqual(@as(usize, 1), m.findSubgraph("S").?.nodes.len);
        try testing.expectEqualStrings("T", m.findSubgraph("S").?.nodes[0]);
        try testing.expectEqualStrings("y", m.findSubgraph("T").?.nodes[0]);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nsubgraph S\n  x\nend\nsubgraph S\n  y\nend\nclassDef hot" ++
                " fill:#f00\nclass S hot",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("hot", m.findSubgraph("S").?.classes[0]);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nsubgraph S\n  x\nend\nsubgraph S\n  y\nend\nS@{ view: collapsed }",
        );
        defer parsed.arena.deinit();
        const sg = parsed.model.findSubgraph("S").?;
        try testing.expect(sg.isCollapsed());
        try testing.expectEqualStrings("collapsed", model.metaValue(sg.metadata, "view").?.string);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nsubgraph S\n  x\nend\nS@{ view: collapsed }\nsubgraph S\n  y\nend",
        );
        defer parsed.arena.deinit();
        const sg = parsed.model.findSubgraph("S").?;
        try testing.expect(sg.isCollapsed());
        try testing.expectEqual(@as(usize, 2), sg.nodes.len);
    }
}

test "subgraph declaration indexes and metadata" {
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nA-->B-->C-->D\n" ++
                "subgraph first\n A\nend\nsubgraph second\n B\nend\nsubgraph third\n C\nend",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(u32, 0), m.findSubgraph("first").?.declaration_index);
        try testing.expectEqual(@as(u32, 1), m.findSubgraph("second").?.declaration_index);
        try testing.expectEqual(@as(u32, 2), m.findSubgraph("third").?.declaration_index);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nA-->B-->C-->D\n" ++
                "subgraph InnerOne\n A\nend\n" ++
                "subgraph InnerTwo\n B\nend\n" ++
                "subgraph Outer\n InnerOne & InnerTwo\nend\n" ++
                "subgraph Sibling\n D\nend",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 4), m.subgraphs.len);
        try testing.expectEqualStrings("InnerOne", m.subgraphs[0].id);
        try testing.expectEqualStrings("InnerTwo", m.subgraphs[1].id);
        try testing.expectEqualStrings("Outer", m.subgraphs[2].id);
        try testing.expectEqualStrings("Sibling", m.subgraphs[3].id);
        try testing.expectEqual(@as(u32, 0), m.findSubgraph("Outer").?.declaration_index);
        try testing.expectEqual(@as(u32, 1), m.findSubgraph("InnerOne").?.declaration_index);
        try testing.expectEqual(@as(u32, 2), m.findSubgraph("InnerTwo").?.declaration_index);
        try testing.expectEqual(@as(u32, 3), m.findSubgraph("Sibling").?.declaration_index);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart TD\n" ++
                "subgraph one [My Group]\n  A --> B\n  B --> C\nend\n" ++
                "one@{ view: collapsed, algorithm: elk.box }\n",
        );
        defer parsed.arena.deinit();
        const sg = parsed.model.findSubgraph("one").?;
        try testing.expectEqualStrings("My Group", sg.title);
        try testing.expect(sg.isCollapsed());
        try testing.expectEqualStrings("elk.box", sg.algorithm().?);
        try testing.expectEqual(@as(usize, 3), sg.nodes.len);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nsubgraph S\n x\nend\nS@{ algorithm: elk.box }",
        );
        defer parsed.arena.deinit();
        const sg = parsed.model.findSubgraph("S").?;
        try testing.expect(!sg.isCollapsed());
        try testing.expectEqualStrings("elk.box", sg.algorithm().?);
    }
}

test "subgraph error cases" {
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        _ = try expectParseError(arena_state.allocator(), "flowchart LR\n" ++
            "subgraph\nen" ++
            "d", error.SyntaxError);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        _ = try expectParseError(arena_state.allocator(), "flowchart LR\n" ++
            "subgraph S\n" ++
            " A-->B", error.SyntaxError);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        _ = try expectParseError(arena_state.allocator(), "flowchart LR\nend", error.SyntaxError);
    }
}

test "click callbacks, links, targets, tooltips" {
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclick A callback");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("callback", m.findClick("A").?.callback.?);
        try testing.expect(m.findClick("A").?.args == null);
        try testing.expect(m.findVertex("A").?.has_callback);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclick A call callback()");
        defer parsed.arena.deinit();
        const click = parsed.model.findClick("A").?;
        try testing.expectEqualStrings("callback", click.callback.?);
        try testing.expect(click.args == null);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclick A callback \"tooltip\"");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("callback", m.findClick("A").?.callback.?);
        try testing.expectEqualStrings("tooltip", m.findClick("A").?.tooltip.?);
        try testing.expectEqualStrings("tooltip", m.findTooltip("A").?);
        try testing.expectEqualStrings("tooltip", m.findVertex("A").?.tooltip.?);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclick A call callback() \"tooltip\"");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("callback", m.findClick("A").?.callback.?);
        try testing.expectEqualStrings("tooltip", m.findTooltip("A").?);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclick A call callback(\"te" ++
            "st0\", test1, test2)");
        defer parsed.arena.deinit();
        const click = parsed.model.findClick("A").?;
        try testing.expectEqualStrings("callback", click.callback.?);
        try testing.expectEqualStrings("\"test0\", test1, test2", click.args.?);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclick A \"click.html\"");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("click.html", m.findClick("A").?.link.?);
        try testing.expectEqualStrings("click.html", m.findVertex("A").?.link.?);
        try testing.expect(m.findClick("A").?.target == null);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclick A href \"click.html\"");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("click.html", parsed.model.findClick("A").?.link.?);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclick A \"click.html\" \"tooltip\"");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("click.html", m.findClick("A").?.link.?);
        try testing.expectEqualStrings("tooltip", m.findTooltip("A").?);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclick A href \"click.html\"" ++
            " \"tooltip\"");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("click.html", m.findClick("A").?.link.?);
        try testing.expectEqualStrings("tooltip", m.findTooltip("A").?);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclick A \"click.html\" _blank");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("click.html", m.findClick("A").?.link.?);
        try testing.expectEqualStrings("_blank", m.findClick("A").?.target.?);
        try testing.expectEqualStrings("_blank", m.findVertex("A").?.link_target.?);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclick A href \"click.html\" _blank");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("_blank", parsed.model.findClick("A").?.target.?);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclick A \"click.html\" \"t" ++
            "ooltip\" _blank");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("_blank", m.findClick("A").?.target.?);
        try testing.expectEqualStrings("tooltip", m.findTooltip("A").?);
    }
    {
        const parsed = try parseInNewArena("graph TD\nA-->B\nclick A href \"click.html\"" ++
            " \"tooltip\" _blank");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("_blank", m.findClick("A").?.target.?);
        try testing.expectEqualStrings("tooltip", m.findTooltip("A").?);
    }
    {
        const parsed = try parseInNewArena("graph LR\nclick __proto__ callback \"__proto__\";");
        defer parsed.arena.deinit();
        const click = parsed.model.findClick("__proto__").?;
        try testing.expectEqualStrings("callback", click.callback.?);
        try testing.expectEqualStrings("__proto__", parsed.model.findTooltip("__proto__").?);
    }
}

test "accessibility title and description" {
    {
        const parsed = try parseInNewArena(
            "graph LR\n" ++
                "      accTitle: Big decisions\n" ++
                "      accDescr: Flow chart of the decision making process\n" ++
                "      A[Hard] -->|Text| B(Round)\n",
        );
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("Big decisions", parsed.model.acc_title.?);
        try testing.expectEqualStrings(
            "Flow chart of the decision making process",
            parsed.model.acc_description.?,
        );
    }
    {
        const parsed = try parseInNewArena(
            "graph LR\n" ++
                "      accTitle: Big decisions\n\n" ++
                "      accDescr {\n" ++
                "        Flow chart of the decision making process\n" ++
                "        with a second line\n" ++
                "      }\n\n" ++
                "      A[Hard] -->|Text| B(Round)\n",
        );
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("Big decisions", parsed.model.acc_title.?);
        try testing.expectEqualStrings(
            "Flow chart of the decision making process\nwith a second line",
            parsed.model.acc_description.?,
        );
    }
}

test "keyword ids and error keyword quirks" {
    const error_keywords = [_][]const u8{
        "graph",    "flowchart", "flowchart-elk", "style",  "linkStyle", "interpolate",
        "classDef", "class",     "_self",         "_blank", "_parent",   "_top",
        "end",      "subgraph",
    };
    for (error_keywords) |keyword| {
        var buf: [256]u8 = undefined;
        const src = try mem.print(
            &buf,
            "graph TD;{s}.node;{s}-node;{s}/node",
            .{ keyword, keyword, keyword },
        );
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        try testing.expectError(error.SyntaxError, parse(arena_state.allocator(), src));
    }
    const working_keywords = [_][]const u8{ "default", "href", "click", "call" };
    for (working_keywords) |keyword| {
        var buf: [256]u8 = undefined;
        const src = try mem.print(
            &buf,
            "graph TD; {s}.node;{s}-node;{s}/node;",
            .{ keyword, keyword, keyword },
        );
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try testParse(arena_state.allocator(), src);
        var id_buf: [64]u8 = undefined;
        const dot_id = try mem.print(&id_buf, "{s}.node", .{keyword});
        try testing.expectEqualStrings(dot_id, m.findVertex(dot_id).?.text);
        var dash_buf: [64]u8 = undefined;
        const dash_id = try mem.print(&dash_buf, "{s}-node", .{keyword});
        try testing.expectEqualStrings(dash_id, m.findVertex(dash_id).?.text);
        var slash_buf: [64]u8 = undefined;
        const slash_id = try mem.print(&slash_buf, "{s}/node", .{keyword});
        try testing.expectEqualStrings(slash_id, m.findVertex(slash_id).?.text);
    }
    const keywords = [_][]const u8{
        "graph",       "flowchart", "flowchart-elk", "style", "default", "linkStyle",
        "interpolate", "classDef",  "class",         "href",  "call",    "click",
        "_self",       "_blank",    "_parent",       "_top",  "end",     "subgraph",
    };
    for (keywords) |keyword| {
        {
            var buf: [256]u8 = undefined;
            const src = try mem.print(&buf, "graph TD;a-{s}-node;", .{keyword});
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const m = try testParse(arena_state.allocator(), src);
            var want_buf: [64]u8 = undefined;
            const want = try mem.print(&want_buf, "a-{s}-node", .{keyword});
            try testing.expectEqualStrings(want, m.findVertex(want).?.text);
        }
        {
            var buf: [256]u8 = undefined;
            const src = try mem.print(&buf, "graph TD;a.{s}.node;", .{keyword});
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const m = try testParse(arena_state.allocator(), src);
            var want_buf: [64]u8 = undefined;
            const want = try mem.print(&want_buf, "a.{s}.node", .{keyword});
            try testing.expectEqualStrings(want, m.findVertex(want).?.text);
        }
        {
            var buf: [256]u8 = undefined;
            const src = try mem.print(&buf, "graph TD;a_{s}_node;", .{keyword});
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const m = try testParse(arena_state.allocator(), src);
            var want_buf: [64]u8 = undefined;
            const want = try mem.print(&want_buf, "a_{s}_node", .{keyword});
            try testing.expectEqualStrings(want, m.findVertex(want).?.text);
        }
        {
            var buf: [256]u8 = undefined;
            const src = try mem.print(&buf, "graph TD;nod" ++
                "e_{s};node.{" ++
                "s};node-{s};", .{ keyword, keyword, keyword });
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const m = try testParse(arena_state.allocator(), src);
            var want1_buf: [64]u8 = undefined;
            const w1 = try mem.print(&want1_buf, "node_{s}", .{keyword});
            try testing.expectEqualStrings(w1, m.findVertex(w1).?.text);
            var want2_buf: [64]u8 = undefined;
            const w2 = try mem.print(&want2_buf, "node.{s}", .{keyword});
            try testing.expectEqualStrings(w2, m.findVertex(w2).?.text);
            var want3_buf: [64]u8 = undefined;
            const w3 = try mem.print(&want3_buf, "node-{s}", .{keyword});
            try testing.expectEqualStrings(w3, m.findVertex(w3).?.text);
        }
    }
}

test "special character ids and ampersand id char" {
    const special_chars = [_][]const u8{
        "#", ":", "0", "&", ",", "*", ".", "\\", "v", "-", "/", "_",
    };
    for (special_chars) |ch| {
        var buf: [128]u8 = undefined;
        const src = try mem.print(&buf, "graph TD; {s} --> A", .{ch});
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try testParse(arena_state.allocator(), src);
        try testing.expectEqualStrings(ch, m.findVertex(ch).?.text);

        var buf2: [128]u8 = undefined;
        const src2 = try mem.print(&buf2, "graph TD; {s}node --> A", .{ch});
        var arena_state2: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state2.deinit();
        const m2 = try testParse(arena_state2.allocator(), src2);
        var id_buf: [32]u8 = undefined;
        const id = try mem.print(&id_buf, "{s}node", .{ch});
        try testing.expectEqualStrings(id, m2.findVertex(id).?.text);

        var buf3: [128]u8 = undefined;
        const src3 = try mem.print(&buf3, "graph TD; node{s} --> A", .{ch});
        var arena_state3: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state3.deinit();
        const m3 = try testParse(arena_state3.allocator(), src3);
        var id_buf3: [32]u8 = undefined;
        const id3 = try mem.print(&id_buf3, "node{s}", .{ch});
        try testing.expectEqualStrings(id3, m3.findVertex(id3).?.text);
    }
    {
        const parsed = try parseInNewArena("graph TD; A&B --> C;");
        defer parsed.arena.deinit();
        try testing.expectEqual(@as(usize, 2), parsed.model.vertices.len);
        try testing.expectEqualStrings("A&B", parsed.model.edges[0].start);
        try testing.expectEqualStrings("C", parsed.model.edges[0].end);
    }
    {
        const parsed = try parseInNewArena("graph TD; 1id; 1; i-d; i_d; node1TB;");
        defer parsed.arena.deinit();
        try testing.expectEqualStrings("1id", parsed.model.findVertex("1id").?.text);
        try testing.expectEqualStrings("1", parsed.model.findVertex("1").?.text);
        try testing.expectEqualStrings("i-d", parsed.model.findVertex("i-d").?.text);
        try testing.expectEqualStrings("i_d", parsed.model.findVertex("i_d").?.text);
        try testing.expectEqualStrings("node1TB", parsed.model.findVertex("node1TB").?.text);
    }
}

test "parse errors with diagnostic context" {
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const diag = try expectParseError(arena_state.allocator(), "graph TD; A[" ++
            "Oops;", error.SyntaxError);
        try testing.expect(diag.line == 1);
        try testing.expect(diag.message.len > 0);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const diag = try expectParseError(
            arena_state.allocator(),
            "graph TD;A(this node has \"string\" and text)-->|this link has \"string\" and text|C;",
            error.SyntaxError,
        );
        try testing.expect(mem.find(u8, diag.message, "got 'STR'") != null);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const diag = try expectParseError(
            arena_state.allocator(),
            "graph TD; A[This is a () in text];",
            error.SyntaxError,
        );
        try testing.expect(mem.find(u8, diag.message, "got 'PS'") != null);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const diag = try expectParseError(
            arena_state.allocator(),
            "graph TD; A[\"This is a \"()\" in text\"];",
            error.SyntaxError,
        );
        try testing.expect(mem.find(u8, diag.message, "Expecting 'SQE'") != null);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const diag = try expectParseError(
            arena_state.allocator(),
            "graph TD; node[hello ) world] --> works",
            error.SyntaxError,
        );
        try testing.expect(mem.find(u8, diag.message, "got 'PE'") != null);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        try testing.expectError(error.SyntaxError, parse(arena_state.allocator(), "graph\nX(- M" ++
            "y Text ("));
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        try testing.expectError(
            error.SyntaxError,
            parse(arena_state.allocator(), "graph TD; A[\"unterminated];"),
        );
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const diag = try expectParseError(
            arena_state.allocator(),
            "flowchart TD\nsecond line\nA-->B bad",
            error.SyntaxError,
        );
        try testing.expectEqual(@as(u32, 2), diag.line);
    }
}

test "edge limit" {
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const result = parseWithOptions(
            arena_state.allocator(),
            "graph TD;A-->B;A-->C;A-->D;",
            .{ .max_edges = 2 },
        );
        try testing.expectError(error.EdgeLimitExceeded, result);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        var list: ArrayList(u8) = .empty;
        defer list.deinit(testing.allocator);
        try list.appendSlice(testing.allocator, "graph TD;\n");
        for (0..max_edges_default + 1) |_| {
            try list.appendSlice(testing.allocator, "A-->B;\n");
        }
        try testing.expectError(
            error.EdgeLimitExceeded,
            parse(arena_state.allocator(), list.items),
        );
    }
}

test "generated 500-node 500-edge parse" {
    var input: ArrayList(u8) = .empty;
    defer input.deinit(testing.allocator);
    try input.appendSlice(testing.allocator, "flowchart LR\n");
    for (0..500) |i| {
        const next = (i + 1) % 500;
        try input.print(testing.allocator, "N{d} --> N{d}\n", .{ i, next });
    }
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const m = try testParse(arena_state.allocator(), input.items);
    try testing.expectEqual(@as(usize, 500), m.vertices.len);
    try testing.expectEqual(@as(usize, 500), m.edges.len);
    try testing.expectEqualStrings("N0", m.edges[0].start);
    try testing.expectEqualStrings("N1", m.edges[0].end);
    try testing.expectEqualStrings("N499", m.edges[499].start);
    try testing.expectEqualStrings("N0", m.edges[499].end);
    try testing.expectEqual(ArrowKind.arrow_point, m.edges[499].kind);
}

test "at-sign labels and edge text quirks" {
    {
        const parsed = try parseInNewArena(
            "flowchart TD\n" ++
                "A[\"@A@\"] --> B[\"@for@ B@\"] & C@{ label: \"@for@ c@\"} & E{\"`@for@" ++
                " E@`\"} & D((\"@for@ D@\"))\n" ++
                "H1{{\"@for@ H@\"}}\n" ++
                "H2{{\"`@for@ H@`\"}}\n" ++
                "Q1{\"@for@ Q@\"}\n" ++
                "Q2{\"`@for@ Q@`\"}\n" ++
                "AS1>\"@for@ AS@\"]\n" ++
                "AS2>\"`@for@ AS@`\"]\n",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 11), m.vertices.len);
        try testing.expectEqualStrings("@A@", m.vertices[0].text);
        try testing.expectEqualStrings("@for@ B@", m.vertices[1].text);
        try testing.expectEqualStrings("@for@ c@", m.vertices[2].text);
        try testing.expectEqualStrings("@for@ E@", m.vertices[3].text);
        try testing.expectEqualStrings("@for@ D@", m.vertices[4].text);
        try testing.expectEqualStrings("@for@ H@", m.vertices[5].text);
        try testing.expectEqualStrings("@for@ H@", m.vertices[6].text);
        try testing.expectEqualStrings("@for@ Q@", m.vertices[7].text);
        try testing.expectEqualStrings("@for@ Q@", m.vertices[8].text);
        try testing.expectEqualStrings("@for@ AS@", m.vertices[9].text);
        try testing.expectEqualStrings("@for@ AS@", m.vertices[10].text);
    }
    {
        const parsed = try parseInNewArena("graph TD;A-- text including URL space and s" ++
            "end-->B;A--x|text including" ++
            " graph space|C;A-- text including graph space and v --xD[blav];");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("text including URL space and send", m.edges[0].text);
        try testing.expectEqualStrings("text including graph space", m.edges[1].text);
        try testing.expectEqualStrings("text including graph space and v", m.edges[2].text);
        try testing.expectEqualStrings("blav", m.findVertex("D").?.text);
    }
    {
        const parsed = try parseInNewArena("graph TD;A--xv(my text);B--xcsv(my text);C-" ++
            "-xava(my text);D--xva(my te" ++
            "xt);");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("my text", m.findVertex("v").?.text);
        try testing.expectEqualStrings("my text", m.findVertex("csv").?.text);
        try testing.expectEqualStrings("my text", m.findVertex("ava").?.text);
        try testing.expectEqualStrings("my text", m.findVertex("va").?.text);
        try testing.expectEqual(ArrowKind.arrow_cross, m.edges[0].kind);
        try testing.expectEqual(ArrowKind.arrow_cross, m.edges[3].kind);
    }
    {
        const parsed = try parseInNewArena("graph TD;A-- test text with == -->B;A-. tes" ++
            "t text with == .->C;A== tes" ++
            "t text with - ==>D;");
        defer parsed.arena.deinit();
        try testing.expectEqual(Stroke.normal, parsed.model.edges[0].stroke);
        try testing.expectEqual(Stroke.dotted, parsed.model.edges[1].stroke);
        try testing.expectEqual(Stroke.thick, parsed.model.edges[2].stroke);
    }
}

test "double-ended edges with ids and labels" {
    const cases = [_]struct { start: []const u8, end: []const u8, kind: ArrowKind, stroke: Stroke }{
        .{ .start = "x--", .end = "--x", .kind = .double_arrow_cross, .stroke = .normal },
        .{ .start = "x==", .end = "==x", .kind = .double_arrow_cross, .stroke = .thick },
        .{ .start = "x-.", .end = ".-x", .kind = .double_arrow_cross, .stroke = .dotted },
        .{ .start = "o--", .end = "--o", .kind = .double_arrow_circle, .stroke = .normal },
        .{ .start = "o==", .end = "==o", .kind = .double_arrow_circle, .stroke = .thick },
        .{ .start = "o-.", .end = ".-o", .kind = .double_arrow_circle, .stroke = .dotted },
        .{ .start = "<--", .end = "-->", .kind = .double_arrow_point, .stroke = .normal },
        .{ .start = "<==", .end = "==>", .kind = .double_arrow_point, .stroke = .thick },
        .{ .start = "<-.", .end = ".->", .kind = .double_arrow_point, .stroke = .dotted },
    };
    for (cases) |case| {
        var buf: [160]u8 = undefined;
        const src = try mem.print(
            &buf,
            "flowchart TD;\nA e1@{s} label {s} B;",
            .{ case.start, case.end },
        );
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try testParse(arena_state.allocator(), src);
        try testing.expectEqual(@as(usize, 1), m.edges.len);
        const e = m.edges[0];
        try testing.expectEqualStrings("e1", e.id);
        try testing.expectEqual(case.kind, e.kind);
        try testing.expectEqual(case.stroke, e.stroke);
        try testing.expectEqualStrings("label", e.text);
    }
}

fn parseCorpusDoc(arena: Allocator, items: []const std.json.Value, idx: usize) !Model {
    const clean = try stripFrontmatterAndComments(arena, items[idx].string);
    return testParse(arena, clean);
}

test "docs corpus spot checks" {
    const data = try Io.Dir.cwd().readFileAlloc(
        testing.io,
        "corpus/mermaid-12.1.0/docs/flowchart-docs.json",
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(data);
    var parsed_json = try std.json.parseFromSlice(std.json.Value, testing.allocator, data, .{});
    defer parsed_json.deinit();
    const items = parsed_json.value.array.items;
    try testing.expectEqual(@as(usize, 114), items.len);

    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 21);
        try testing.expectEqual(Direction.RL, m.direction);
        try testing.expectEqual(@as(usize, 5), m.vertices.len);
        try testing.expectEqual(Shape.flip_tri, m.vertices[0].shape);
        try testing.expectEqualStrings("manual-file", m.vertices[0].legacy_type.?);
        try testing.expectEqualStrings("File Handling", m.vertices[0].text);
        try testing.expectEqual(Shape.sl_rect, m.vertices[1].shape);
        try testing.expectEqualStrings("manual-input", m.vertices[1].legacy_type.?);
        try testing.expectEqual(Shape.docs, m.vertices[2].shape);
        try testing.expectEqual(Shape.st_rect, m.vertices[3].shape);
        try testing.expectEqualStrings("procs", m.vertices[3].legacy_type.?);
        try testing.expectEqual(Shape.flag, m.vertices[4].shape);
        try testing.expectEqualStrings("paper-tape", m.vertices[4].legacy_type.?);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 68);
        const v = m.findVertex("A").?;
        try testing.expectEqualStrings("fa:user", v.icon.?);
        try testing.expectEqualStrings("square", v.form.?);
        try testing.expectEqualStrings("User Icon", v.text);
        try testing.expectEqualStrings("t", v.pos.?);
        try testing.expectEqual(@as(f64, 60), v.asset_height.?);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 69);
        const v = m.findVertex("A").?;
        try testing.expectEqualStrings("https://mermaid.js.org/favicon.svg", v.img.?);
        try testing.expectEqualStrings("My example image label", v.text);
        try testing.expectEqualStrings("t", v.pos.?);
        try testing.expectEqual(@as(f64, 60), v.asset_height.?);
        try testing.expectEqualStrings("on", v.constraint.?);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 80);
        try testing.expectEqual(@as(usize, 2), m.vertices.len);
        try testing.expectEqual(@as(usize, 1), m.edges.len);
        try testing.expectEqual(ArrowKind.arrow_open, m.edges[0].kind);
        try testing.expectEqual(Stroke.invisible, m.edges[0].stroke);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 85);
        try testing.expectEqualStrings("e1", m.edges[0].id);
        try testing.expect(m.edges[0].is_user_defined_id);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 86);
        try testing.expectEqual(@as(?bool, true), m.edges[0].animate);
        try testing.expectEqual(Stroke.thick, m.edges[0].stroke);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 87);
        try testing.expectEqualStrings("fast", m.edges[0].animation.?);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 88);
        try testing.expectEqualStrings("animate", m.edges[0].classes[0]);
        try testing.expectEqual(@as(usize, 4), m.findClassDef("animate").?.styles.len);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 89);
        try testing.expectEqual(ArrowKind.arrow_circle, m.edges[0].kind);
        try testing.expectEqual(Stroke.normal, m.edges[0].stroke);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 90);
        try testing.expectEqual(ArrowKind.arrow_cross, m.edges[0].kind);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 91);
        try testing.expectEqual(@as(usize, 3), m.edges.len);
        try testing.expectEqual(ArrowKind.double_arrow_circle, m.edges[0].kind);
        try testing.expectEqual(ArrowKind.double_arrow_point, m.edges[1].kind);
        try testing.expectEqual(ArrowKind.double_arrow_cross, m.edges[2].kind);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 95);
        try testing.expectEqual(Direction.LR, m.direction);
        try testing.expectEqual(@as(usize, 2), m.vertices.len);
        try testing.expectEqualStrings("A double quote:#quot;", m.vertices[0].text);
        try testing.expectEqualStrings("A dec char:#9829;", m.vertices[1].text);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 99);
        try testing.expectEqual(@as(usize, 3), m.subgraphs.len);
        try testing.expectEqualStrings("RL", m.findSubgraph("B1").?.dir.?);
        try testing.expectEqualStrings("BT", m.findSubgraph("B2").?.dir.?);
        try testing.expectEqualStrings("TB", m.findSubgraph("TOP").?.dir.?);
        try testing.expectEqual(@as(usize, 2), m.findSubgraph("TOP").?.nodes.len);
        try testing.expectEqual(@as(usize, 5), m.edges.len);
        try testing.expect(m.findVertex("TOP") != null);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 100);
        try testing.expectEqual(@as(usize, 2), m.subgraphs.len);
        try testing.expectEqualStrings("TB", m.findSubgraph("subgraph1").?.dir.?);
        try testing.expectEqualStrings("TB", m.findSubgraph("subgraph2").?.dir.?);
        try testing.expectEqual(@as(usize, 4), m.edges.len);
        try testing.expectEqualStrings("outside", m.edges[2].start);
        try testing.expectEqualStrings("subgraph1", m.edges[2].end);
        try testing.expectEqualStrings("top2", m.edges[3].end);
        try testing.expectEqual(ArrowKind.arrow_point, m.edges[3].kind);
        try testing.expectEqual(@as(u8, 2), m.edges[3].length);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 101);
        const sg = m.findSubgraph("one").?;
        try testing.expectEqualStrings("My Group", sg.title);
        try testing.expect(sg.isCollapsed());
        try testing.expectEqual(@as(usize, 3), sg.nodes.len);
        try testing.expectEqual(@as(usize, 4), m.edges.len);
        try testing.expect(m.findVertex("one") != null);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 102);
        try testing.expectEqual(@as(usize, 2), m.subgraphs.len);
        try testing.expectEqualStrings("One", m.subgraphs[0].title);
        try testing.expectEqual(LabelType.text, m.subgraphs[0].label_type);
        try testing.expectEqual(@as(usize, 2), m.subgraphs[0].nodes.len);
        try testing.expectEqualStrings("**Two**", m.subgraphs[1].title);
        try testing.expectEqual(LabelType.markdown, m.subgraphs[1].label_type);
        try testing.expectEqualStrings("The **cat**\n  in the hat", m.findVertex("a").?.text);
        try testing.expectEqual(LabelType.markdown, m.findVertex("a").?.label_type);
        try testing.expectEqualStrings("The **dog** in the hog", m.findVertex("b").?.text);
        try testing.expectEqual(LabelType.string, m.findVertex("d").?.label_type);
        try testing.expectEqualStrings("edge label", m.edges[0].text);
        try testing.expectEqual(LabelType.string, m.edges[0].label_type);
        try testing.expectEqualStrings("Bold **edge label**", m.edges[1].text);
        try testing.expectEqual(LabelType.markdown, m.edges[1].label_type);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 103);
        try testing.expectEqual(@as(usize, 4), m.clicks.len);
        try testing.expectEqualStrings("callback", m.findClick("A").?.callback.?);
        try testing.expectEqualStrings("Tooltip for a callback", m.findClick("A").?.tooltip.?);
        try testing.expectEqualStrings("https://www.github.com", m.findClick("B").?.link.?);
        try testing.expectEqualStrings("This is a tooltip" ++
            " for a link", m.findClick("B").?.tooltip.?);
        try testing.expectEqualStrings("callback", m.findClick("C").?.callback.?);
        try testing.expectEqualStrings("Tooltip for a callback", m.findClick("C").?.tooltip.?);
        try testing.expectEqualStrings("https://www.github.com", m.findClick("D").?.link.?);
        try testing.expectEqualStrings("This is a tooltip" ++
            " for a link", m.findClick("D").?.tooltip.?);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 104);
        try testing.expectEqualStrings("_blank", m.findClick("A").?.target.?);
        try testing.expect(m.findClick("A").?.tooltip == null);
        try testing.expectEqualStrings("_blank", m.findClick("B").?.target.?);
        try testing.expectEqualStrings("Open this in a new tab", m.findClick("B").?.tooltip.?);
        try testing.expectEqualStrings("https://www.github.com", m.findClick("C").?.link.?);
        try testing.expectEqualStrings("_blank", m.findClick("C").?.target.?);
        try testing.expectEqualStrings("_blank", m.findClick("D").?.target.?);
        try testing.expectEqualStrings("Open this in a new tab", m.findClick("D").?.tooltip.?);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 106);
        try testing.expectEqualStrings("linear", m.edges[0].curve.?);
        try testing.expectEqualStrings("linear", m.edges[0].interpolate.?);
        try testing.expectEqualStrings("natural", m.edges[1].curve.?);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 107);
        try testing.expectEqual(@as(usize, 3), m.findVertex("id1").?.styles.len);
        try testing.expectEqual(@as(usize, 5), m.findVertex("id2").?.styles.len);
        try testing.expectEqualStrings("stroke-dasharray: 5 5", m.findVertex("id2").?.styles[4]);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 108);
        try testing.expectEqualStrings("someclass", m.findVertex("A").?.classes[0]);
        try testing.expectEqualStrings("fill:#f96", m.findClassDef("someclass").?.styles[0]);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 109);
        try testing.expectEqualStrings("foo", m.findVertex("A").?.classes[0]);
        try testing.expectEqualStrings("bar", m.findVertex("B").?.classes[0]);
        try testing.expectEqualStrings("foobar", m.findVertex("C").?.classes[0]);
        try testing.expectEqualStrings("stroke:#f00", m.findClassDef("foo").?.styles[0]);
        try testing.expectEqualStrings("stroke:#0f0", m.findClassDef("bar").?.styles[0]);
        try testing.expectEqualStrings("stroke:#00f", m.findClassDef("foobar").?.styles[0]);
    }
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try parseCorpusDoc(arena_state.allocator(), items, 110);
        try testing.expectEqualStrings("myStyle", m.findVertex("A").?.classes[0]);
        try testing.expectEqual(@as(usize, 3), m.findClassDef("myStyle").?.styles.len);
    }
}

test "subgraph member uniqueness across siblings" {
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nsubgraph A\n x\nend\nsubgraph B\n x\nend",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 1), m.findSubgraph("A").?.nodes.len);
        try testing.expectEqualStrings("x", m.findSubgraph("A").?.nodes[0]);
        try testing.expectEqual(@as(usize, 0), m.findSubgraph("B").?.nodes.len);
    }
    {
        const parsed = try parseInNewArena(
            "flowchart LR\nsubgraph A\n x & y\nend\nsubgraph B\n x & z\nend",
        );
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqual(@as(usize, 2), m.findSubgraph("A").?.nodes.len);
        try testing.expectEqual(@as(usize, 1), m.findSubgraph("B").?.nodes.len);
        try testing.expectEqualStrings("z", m.findSubgraph("B").?.nodes[0]);
    }
}

test "vertex prop merge, metadata width, subgraph endpoint keywords" {
    {
        const parsed = try parseInNewArena("graph TD;A[|borders:lt|One];A[|borders:rr|Two];");
        defer parsed.arena.deinit();
        const a = parsed.model.findVertex("A").?;
        try testing.expectEqual(@as(usize, 1), a.props.len);
        try testing.expectEqualStrings("rr", a.props[0].value);
        try testing.expectEqualStrings("Two", a.text);
        try testing.expectEqualStrings("rect", a.legacy_type.?);
    }
    {
        const parsed = try parseInNewArena("flowchart TB\nA@{ shape: rect, w: 120, h: 45 }");
        defer parsed.arena.deinit();
        const a = parsed.model.vertices[0];
        try testing.expectEqual(@as(f64, 120), a.asset_width.?);
        try testing.expectEqual(@as(f64, 45), a.asset_height.?);
    }
    {
        const parsed = try parseInNewArena("graph TD\nendpoint --> sender\nblend --> monograph");
        defer parsed.arena.deinit();
        const m = parsed.model;
        try testing.expectEqualStrings("endpoint", m.edges[0].start);
        try testing.expectEqualStrings("sender", m.edges[0].end);
        try testing.expectEqualStrings("blend", m.edges[1].start);
        try testing.expectEqualStrings("monograph", m.edges[1].end);
    }
    {
        const parsed = try parseInNewArena("flowchart TB\nsubgraph S\n endpoint --> sender\nend");
        defer parsed.arena.deinit();
        const sg = parsed.model.findSubgraph("S").?;
        try testing.expectEqual(@as(usize, 2), sg.nodes.len);
        try testing.expectEqualStrings("sender", sg.nodes[0]);
        try testing.expectEqualStrings("endpoint", sg.nodes[1]);
    }
}

test "double-ended inline edge text" {
    const cases = [_]struct {
        src: []const u8,
        kind: ArrowKind,
        stroke: Stroke,
    }{
        .{ .src = "A<-- text -->B", .kind = .double_arrow_point, .stroke = .normal },
        .{ .src = "A<== text ==>B", .kind = .double_arrow_point, .stroke = .thick },
        .{ .src = "A<-. text .->B", .kind = .double_arrow_point, .stroke = .dotted },
        .{ .src = "A x-- text --x B", .kind = .double_arrow_cross, .stroke = .normal },
        .{ .src = "A o-. text .-o B", .kind = .double_arrow_circle, .stroke = .dotted },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        const src = try mem.print(&buf, "graph TD;\n{s};", .{case.src});
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const m = try testParse(arena_state.allocator(), src);
        try testing.expectEqual(@as(usize, 1), m.edges.len);
        try testing.expectEqual(case.kind, m.edges[0].kind);
        try testing.expectEqual(case.stroke, m.edges[0].stroke);
        try testing.expectEqualStrings("text", m.edges[0].text);
    }
}
