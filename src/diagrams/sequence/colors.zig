//! CSS color recognition for `box [COLOR] [TITLE]`, matching the browser-style
//! check Mermaid's `parseBoxData` applies to the first word or function of a
//! box header. Pure, allocation-free, and case-insensitive for color keywords
//! while preserving the source spelling in the result.

const std = @import("std");
const ascii = std.ascii;
const mem = std.mem;

const color_keywords =
    \\aliceblue antiquewhite aqua aquamarine azure beige bisque black
    \\blanchedalmond blue blueviolet brown burlywood cadetblue chartreuse
    \\chocolate coral cornflowerblue cornsilk crimson cyan darkblue darkcyan
    \\darkgoldenrod darkgray darkgreen darkgrey darkkhaki darkmagenta
    \\darkolivegreen darkorange darkorchid darkred darksalmon darkseagreen
    \\darkslateblue darkslategray darkslategrey darkturquoise darkviolet
    \\deeppink deepskyblue dimgray dimgrey dodgerblue firebrick floralwhite
    \\forestgreen fuchsia gainsboro ghostwhite gold goldenrod gray green
    \\greenyellow grey honeydew hotpink indianred indigo ivory khaki lavender
    \\lavenderblush lawngreen lemonchiffon lightblue lightcoral lightcyan
    \\lightgoldenrodyellow lightgray lightgreen lightgrey lightpink
    \\lightsalmon lightseagreen lightskyblue lightslategray lightslategrey
    \\lightsteelblue lightyellow lime limegreen linen magenta maroon
    \\mediumaquamarine mediumblue mediumorchid mediumpurple mediumseagreen
    \\mediumslateblue mediumspringgreen mediumturquoise mediumvioletred
    \\midnightblue mintcream mistyrose moccasin navajowhite navy oldlace
    \\olive olivedrab orange orangered orchid palegoldenrod palegreen
    \\paleturquoise palevioletred papayawhip peachpuff peru pink plum
    \\powderblue purple rebeccapurple red rosybrown royalblue saddlebrown
    \\salmon sandybrown seagreen seashell sienna silver skyblue slateblue
    \\slategray slategrey snow springgreen steelblue tan teal thistle tomato
    \\turquoise violet wheat white whitesmoke yellow yellowgreen transparent
    \\currentcolor inherit initial unset revert accentcolor accentcolortext
    \\activetext buttonborder buttonface buttontext canvas canvastext field
    \\fieldtext graytext highlight highlighttext linktext mark marktext
    \\selecteditem selecteditemtext visitedtext activeborder activecaption
    \\appworkspace background buttonhighlight buttonshadow captiontext
    \\inactiveborder inactivecaption inactivecaptiontext infobackground
    \\infotext menu menutext scrollbar threeddarkshadow threedface
    \\threedhighlight threedlightshadow threedshadow window windowframe
    \\windowtext
;

pub const BoxParts = struct {
    /// Source spelling of the color, or "transparent" when none was found.
    fill: []const u8,
    /// Remaining title text, leading/trailing horizontal whitespace trimmed.
    title: []const u8,
};

/// Splits a trimmed box header line into fill and title.
pub fn parseBoxParts(line: []const u8) BoxParts {
    if (hasFunctionPrefix(line)) {
        if (mem.findScalarLast(u8, line, ')')) |close| {
            const candidate = line[0 .. close + 1];
            if (isCssFunction(candidate)) {
                return .{ .fill = candidate, .title = trimSpace(line[close + 1 ..]) };
            }
        }
        return .{ .fill = "transparent", .title = line };
    }
    const word_end = wordEnd(line);
    const word = line[0..word_end];
    if (word.len > 0 and isColorKeyword(word)) {
        return .{ .fill = word, .title = trimSpace(line[word_end..]) };
    }
    return .{ .fill = "transparent", .title = line };
}

/// True for a CSS color keyword, `transparent`, current color, or a CSS
/// system color, compared case-insensitively.
pub fn isColorKeyword(color: []const u8) bool {
    var words = mem.tokenizeAny(u8, color_keywords, " \n\r\t");
    while (words.next()) |word| {
        if (ascii.eqlIgnoreCase(word, color)) return true;
    }
    return false;
}

pub fn isCssColor(color: []const u8) bool {
    if (mem.findScalar(u8, color, '(') != null) return isCssFunction(color);
    return isColorKeyword(color);
}

fn trimSpace(s: []const u8) []const u8 {
    return mem.trim(u8, s, " \t\r\n");
}

fn hasFunctionPrefix(line: []const u8) bool {
    const name_end = wordEnd(line);
    const name = line[0..name_end];
    if (!isFunctionName(name)) return false;
    var i = name_end;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return i < line.len and line[i] == '(';
}

fn isFunctionName(name: []const u8) bool {
    return mem.eql(u8, name, "rgb") or mem.eql(u8, name, "rgba") or
        mem.eql(u8, name, "hsl") or mem.eql(u8, name, "hsla");
}

fn wordEnd(s: []const u8) usize {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (!ascii.isAlphanumeric(c) and c != '_') break;
    }
    return i;
}

fn isCssFunction(color: []const u8) bool {
    const open = mem.findScalar(u8, color, '(') orelse return false;
    if (color.len > 120 or color[color.len - 1] != ')') return false;
    if (mem.findScalar(u8, color, ')') != color.len - 1) return false;
    const name = color[0..open];
    if (!isFunctionName(name)) return false;
    const hsl = mem.eql(u8, name, "hsl") or mem.eql(u8, name, "hsla");
    const inner = trimSpace(color[open + 1 .. color.len - 1]);
    if (mem.findScalar(u8, inner, ',') != null) return validLegacyArgs(inner, hsl);
    return validModernArgs(inner, hsl);
}

const TermKind = enum { invalid, number, percent, angle, none };

fn validLegacyArgs(inner: []const u8, hsl: bool) bool {
    var parts: [5][]const u8 = undefined;
    var count: usize = 0;
    var it = mem.splitScalar(u8, inner, ',');
    while (it.next()) |raw| {
        if (count >= parts.len) return false;
        parts[count] = trimSpace(raw);
        count += 1;
    }
    if (count != 3 and count != 4) return false;
    const kinds = channelKinds(parts[0..3]) orelse return false;
    if (hsl) {
        if (kinds[0] != .number and kinds[0] != .angle) return false;
        if (kinds[1] != .percent or kinds[2] != .percent) return false;
    } else {
        if (kinds[0] != .number and kinds[0] != .percent) return false;
        if (kinds[1] != kinds[0] or kinds[2] != kinds[0]) return false;
    }
    if (count == 4) {
        const alpha = termKind(parts[3]);
        if (alpha != .number and alpha != .percent) return false;
    }
    return true;
}

fn validModernArgs(inner: []const u8, hsl: bool) bool {
    var channels_text = inner;
    var alpha_text: ?[]const u8 = null;
    if (mem.findScalar(u8, inner, '/')) |slash| {
        if (mem.findScalarPos(u8, inner, slash + 1, '/') != null) return false;
        channels_text = trimSpace(inner[0..slash]);
        alpha_text = trimSpace(inner[slash + 1 ..]);
        if (alpha_text.?.len == 0) return false;
    }
    var parts: [4][]const u8 = undefined;
    var count: usize = 0;
    var it = mem.tokenizeAny(u8, channels_text, " \t\r\n");
    while (it.next()) |token| {
        if (count >= 3) return false;
        parts[count] = token;
        count += 1;
    }
    if (count != 3) return false;
    for (parts[0..3], 0..) |part, index| {
        const k = termKind(part);
        if (k == .invalid) return false;
        if (k == .number or k == .none) continue;
        if (hsl and index == 0) {
            if (k != .angle) return false;
        } else if (k != .percent) return false;
    }
    if (alpha_text) |alpha| {
        const k = termKind(alpha);
        if (k != .number and k != .percent and k != .none) return false;
    }
    return true;
}

fn channelKinds(parts: []const []const u8) ?[3]TermKind {
    var kinds: [3]TermKind = undefined;
    for (parts, 0..) |part, i| {
        const k = termKind(part);
        if (k == .invalid) return null;
        kinds[i] = k;
    }
    return kinds;
}

fn termKind(term: []const u8) TermKind {
    if (term.len == 0) return .invalid;
    if (ascii.eqlIgnoreCase(term, "none")) return .none;
    var i: usize = 0;
    if (term[i] == '+' or term[i] == '-') i += 1;
    const int_start = i;
    while (i < term.len and ascii.isDigit(term[i])) i += 1;
    var digits = i - int_start;
    if (i < term.len and term[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < term.len and ascii.isDigit(term[i])) i += 1;
        digits += i - frac_start;
    }
    if (digits == 0) return .invalid;
    if (i < term.len and (term[i] == 'e' or term[i] == 'E')) {
        i += 1;
        if (i < term.len and (term[i] == '+' or term[i] == '-')) i += 1;
        const exp_start = i;
        while (i < term.len and ascii.isDigit(term[i])) i += 1;
        if (i == exp_start) return .invalid;
    }
    const unit = term[i..];
    if (unit.len == 0) return .number;
    if (mem.eql(u8, unit, "%")) return .percent;
    if (ascii.eqlIgnoreCase(unit, "deg") or ascii.eqlIgnoreCase(unit, "grad") or
        ascii.eqlIgnoreCase(unit, "rad") or ascii.eqlIgnoreCase(unit, "turn"))
    {
        return .angle;
    }
    return .invalid;
}
