//! Arena-owned model for Mermaid sequence diagrams.
//!
//! Lifetimes: every slice in a `Model` is either a sub-slice of the input
//! `text` passed to `parser.parse` or allocated in the arena passed to it.
//! Callers must keep the input text and the arena alive for as long as the
//! model is used. No slice points at stack memory.
//!
//! Text policy: labels, message text, note text, frame labels, titles, links
//! and details keep bytes exactly as written, except for trimming and the
//! per-item `wrap:`/`nowrap:` prefix, which is removed. HTML entities
//! (`#9829;`, `#quot;`, ...) and `<br>` markup are not decoded here; layout
//! and render code must decode entities and split line-break markup.
//!
//! Determinism: `actors`, `boxes`, `stmts`, links, properties and the
//! created/destroyed positions are in source order. `actor_lookup` is for
//! O(1) lookup only and must never be iterated to produce output.
//!
//! Layout notes:
//! - Sequence numbers: walk `stmts` in pre-order (frame bodies in order,
//!   dividers at their position in the body). Start with
//!   `current = model.autonumber.start`, `step = model.autonumber.step`,
//!   `visible = false`, or `config.show_sequence_numbers` if the caller's
//!   config enables it. Apply each `Stmt.autonumber`: when `start` is
//!   non-null set `current`, when `step` is non-null set `step`, and set
//!   `visible` to the statement's visibility. Every `Stmt.message` receives
//!   `current` and `visible` and then advances `current = current + step`
//!   (exact hundredths). Notes, frames, dividers, activations and autonumber
//!   statements never advance the counter. `autonumber NUM` sets start to
//!   NUM and resets step to 1; bare `autonumber` and `autonumber OFF` leave
//!   start and step unchanged. `Model.autonumber` is the final summary.
//! - Activation bars: `Stmt.activate` starts a bar on `actor`;
//!   `Stmt.deactivate` ends the top bar (LIFO). On a `Stmt.message`, after
//!   drawing it: if `central == .none` and `activate` is true (`+`), start a
//!   bar on `to`; if `deactivate` is true (`-`), end the top bar on `from`.
//!   Central connections (`central != .none`) draw connection circles and do
//!   not synthesize activation bars.
//! - Statement tree: `stmts` preserves source order, including participant
//!   declarations, link/property/details/title/accessibility statements.
//!   Declarations are already reflected in `actors`/`boxes`; layout only
//!   places messages, notes, frames/dividers, activations, create/destroy,
//!   and autonumber statements. Duplicate declarations collapse in `actors`
//!   but every written declaration remains in `stmts`.
//! - Creation and destruction: `Actor.created`/`Actor.destroyed` flag the
//!   events; `created_actors`/`destroyed_actors` carry the flat message-list
//!   position (same index Mermaid records: flat message entries emitted before
//!   the declaration). The `Stmt.participant` with `create = true` and the
//!   `Stmt.destroy` remain in source order in `stmts` so layout can place the
//!   creation box at the following message and end the lifeline at the destroy
//!   message. A created actor's box belongs on the lifeline at the creation
//!   message; a destroyed actor's lifeline ends in an X and its footer actor
//!   is omitted.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const Writer = Io.Writer;

/// Index into `Model.actors`. Chosen over a slice pointer so the model can
/// grow during parsing without invalidating references.
pub const ActorId = u32;

/// Pre-order statement ordinal, used by `Actor.declared_at`.
pub const StmtOrdinal = u32;

/// Flat message-list position, matching Mermaid's `messages.length` at the
/// moment a create/destroy declaration is applied.
pub const Position = u32;

/// The draw kind and config type of an actor. Mermaid calls this `type` for
/// both the declared keyword (`participant`/`actor`) and the inline
/// `@{ "type": ... }` configuration; known config types override the keyword.
pub const ActorKind = enum {
    participant,
    actor,
    boundary,
    control,
    entity,
    database,
    collections,
    queue,

    const names: std.StaticStringMap(ActorKind) = .initComptime(.{
        .{ "participant", .participant },
        .{ "actor", .actor },
        .{ "boundary", .boundary },
        .{ "control", .control },
        .{ "entity", .entity },
        .{ "database", .database },
        .{ "collections", .collections },
        .{ "queue", .queue },
    });

    /// Maps a participant config `type` value to a kind. Absent or unknown
    /// values fall back to `.participant`, which is also the render fallback.
    pub fn fromConfigName(name: []const u8) ActorKind {
        return names.get(name) orelse .participant;
    }
};

/// Fixed-point hundredths, so sequence numbering never accumulates float
/// drift. `1.5` is stored as `150`; `10.01` as `1001`.
pub const Number = struct {
    hundredths: u64,

    pub fn fromInt(value: u64) Number {
        return .{ .hundredths = value *| 100 };
    }

    /// Exact hundredths addition; saturates instead of overflowing. Finite
    /// and deterministic for any parsed input.
    pub fn add(self: Number, step: Number) Number {
        return .{ .hundredths = self.hundredths +| step.hundredths };
    }

    pub fn toFloat(self: Number) f64 {
        return @as(f64, @floatFromInt(self.hundredths)) / 100.0;
    }

    /// Formats without trailing zeros: 1000 -> "10", 1010 -> "10.1",
    /// 1001 -> "10.01", 0 -> "0".
    pub fn format(self: Number, w: *Writer) Writer.Error!void {
        try w.print("{d}", .{self.hundredths / 100});
        const frac = self.hundredths % 100;
        if (frac == 0) return;
        try w.writeByte('.');
        try w.writeByte('0' + @as(u8, @intCast(frac / 10)));
        const last: u8 = @intCast(frac % 10);
        if (last != 0) try w.writeByte('0' + last);
    }
};

/// Summary of all `autonumber` statements in the diagram. `seen` records
/// whether any appeared; `visible` is the latest visibility; `start` and
/// `step` are the latest explicit values or the defaults 1 and 1.
pub const Autonumber = struct {
    seen: bool,
    visible: bool,
    start: Number,
    step: Number,

    pub const empty: Autonumber = .{
        .seen = false,
        .visible = false,
        .start = .{ .hundredths = 100 },
        .step = .{ .hundredths = 100 },
    };
};

/// One `autonumber` statement. Null `start`/`step` mean "keep the current
/// value" (bare `autonumber` and `autonumber OFF`). `autonumber NUM` stores
/// start = NUM and step = 1; `autonumber NUM NUM` stores both.
pub const AutonumberStmt = struct {
    start: ?Number,
    step: ?Number,
    visible: bool,
};

/// Every message line style in Mermaid's sequence lexer. `lineType` maps each
/// variant to the numeric LINETYPE value used by Mermaid 12.1.0.
pub const Arrow = enum {
    solid,
    dotted,
    solid_open,
    dotted_open,
    solid_cross,
    dotted_cross,
    solid_point,
    dotted_point,
    bidir_solid,
    bidir_dotted,
    solid_top,
    solid_bottom,
    stick_top,
    stick_bottom,
    solid_top_reverse,
    solid_bottom_reverse,
    stick_top_reverse,
    stick_bottom_reverse,
    solid_top_dotted,
    solid_bottom_dotted,
    stick_top_dotted,
    stick_bottom_dotted,
    solid_top_reverse_dotted,
    solid_bottom_reverse_dotted,
    stick_top_reverse_dotted,
    stick_bottom_reverse_dotted,

    pub fn lineType(self: Arrow) u8 {
        return switch (self) {
            .solid => 0,
            .dotted => 1,
            .solid_cross => 3,
            .dotted_cross => 4,
            .solid_open => 5,
            .dotted_open => 6,
            .solid_point => 24,
            .dotted_point => 25,
            .bidir_solid => 33,
            .bidir_dotted => 34,
            .solid_top => 41,
            .solid_bottom => 42,
            .stick_top => 43,
            .stick_bottom => 44,
            .solid_top_reverse => 45,
            .solid_bottom_reverse => 46,
            .stick_top_reverse => 47,
            .stick_bottom_reverse => 48,
            .solid_top_dotted => 51,
            .solid_bottom_dotted => 52,
            .stick_top_dotted => 53,
            .stick_bottom_dotted => 54,
            .solid_top_reverse_dotted => 55,
            .solid_bottom_reverse_dotted => 56,
            .stick_top_reverse_dotted => 57,
            .stick_bottom_reverse_dotted => 58,
        };
    }

    pub fn isDotted(self: Arrow) bool {
        return switch (self) {
            .dotted,
            .dotted_open,
            .dotted_cross,
            .dotted_point,
            .bidir_dotted,
            .solid_top_dotted,
            .solid_bottom_dotted,
            .stick_top_dotted,
            .stick_bottom_dotted,
            .solid_top_reverse_dotted,
            .solid_bottom_reverse_dotted,
            .stick_top_reverse_dotted,
            .stick_bottom_reverse_dotted,
            => true,
            else => false,
        };
    }

    pub fn isBidirectional(self: Arrow) bool {
        return self == .bidir_solid or self == .bidir_dotted;
    }

    /// True for the sixteen half-head arrow variants (top/bottom, solid or
    /// stick, normal or reverse, solid or dotted line).
    pub fn isHalfHead(self: Arrow) bool {
        return switch (self) {
            .solid_top,
            .solid_bottom,
            .stick_top,
            .stick_bottom,
            .solid_top_reverse,
            .solid_bottom_reverse,
            .stick_top_reverse,
            .stick_bottom_reverse,
            .solid_top_dotted,
            .solid_bottom_dotted,
            .stick_top_dotted,
            .stick_bottom_dotted,
            .solid_top_reverse_dotted,
            .solid_bottom_reverse_dotted,
            .stick_top_reverse_dotted,
            .stick_bottom_reverse_dotted,
            => true,
            else => false,
        };
    }

    /// Half heads on the sender side.
    pub fn isReverse(self: Arrow) bool {
        return switch (self) {
            .solid_top_reverse,
            .solid_bottom_reverse,
            .stick_top_reverse,
            .stick_bottom_reverse,
            .solid_top_reverse_dotted,
            .solid_bottom_reverse_dotted,
            .stick_top_reverse_dotted,
            .stick_bottom_reverse_dotted,
            => true,
            else => false,
        };
    }
};

/// Central-connection markers for `A ->>() B`, `A ()->> B`, `A ()->>() B`.
/// The numeric values are Mermaid's LINETYPE codes for the synthetic entries.
pub const CentralConnection = enum(u8) {
    none = 0,
    connection = 59,
    reverse = 60,
    dual = 61,

    pub fn lineType(self: CentralConnection) u8 {
        return @backingInt(self);
    }

    /// Filled connection circle at the receiver (`to`).
    pub fn hasReceiverCircle(self: CentralConnection) bool {
        return self == .connection or self == .dual;
    }

    /// Filled connection circle at the sender (`from`).
    pub fn hasSenderCircle(self: CentralConnection) bool {
        return self == .reverse or self == .dual;
    }
};

/// One participant/actor entry. `label` is Mermaid's description/alias and
/// defaults to `id`. `wrap` is the description wrap prefix override, null when
/// unspecified. `links` and `properties` are the merged maps in insertion
/// order. `declared_at` is the pre-order Stmt ordinal of the first statement
/// that mentioned the actor.
pub const Actor = struct {
    id: []const u8,
    label: []const u8,
    kind: ActorKind,
    explicit: bool,
    declared_at: StmtOrdinal,
    box: ?u32,
    wrap: ?bool,
    links: []Link,
    properties: []MapEntry,
    details: ?[]const u8,
    created: bool,
    destroyed: bool,
};

/// Key/value pair from `links`/`properties` JSON. Values are decoded strings
/// for JSON strings and raw JSON tokens for non-string values.
pub const MapEntry = struct {
    key: []const u8,
    value: []const u8,
};

/// A single link entry, used for both `link ID: LABEL @ URL` and the merged
/// actor link map.
pub const Link = struct {
    label: []const u8,
    url: []const u8,
};

/// Participant group from `box [COLOR] [TITLE]` ... `end`.
pub const Box = struct {
    name: ?[]const u8,
    /// CSS color spelling from the source, or "transparent" when no leading
    /// color word/function was recognized.
    fill: []const u8,
    /// Wrap prefix override parsed from the box title.
    wrap: ?bool,
    /// Indexes into `Model.actors`, in box declaration order.
    actor_ids: []ActorId,
};

pub const NotePlacement = enum { left_of, right_of, over };

/// Note statement. `from` and `to` are equal for single-actor notes; for
/// `note over A,B` they preserve the written order.
pub const Note = struct {
    placement: NotePlacement,
    from: ActorId,
    to: ActorId,
    text: []const u8,
    wrap: ?bool,
};

/// Message statement. `activate` mirrors Mermaid's message `activate` flag:
/// true for `+` shorthand and for central connection/dual markers. `deactivate`
/// records the `-` shorthand (Mermaid stores only the synthetic activeEnd).
/// When `central` is `.none`, layout derives a receiver activation start from
/// `activate` and a sender activation end from `deactivate`, both after the
/// message is drawn. Central markers draw circles instead.
pub const Message = struct {
    from: ActorId,
    to: ActorId,
    arrow: Arrow,
    /// Trimmed text after the wrap prefix; entities and `<br>` stay verbatim.
    text: []const u8,
    /// Per-item wrap override; null means unspecified.
    wrap: ?bool,
    activate: bool,
    deactivate: bool,
    central: CentralConnection,

    pub fn lineType(self: Message) u8 {
        return self.arrow.lineType();
    }
};

pub const FrameKind = enum { loop, alt, opt, par, par_over, critical, @"break", rect };

pub const DividerKind = enum { @"else", @"and", option };

/// `else`/`and`/`option` divider inside a frame body.
pub const Divider = struct {
    kind: DividerKind,
    label: []const u8,
    wrap: ?bool,
};

/// Frame statement. `body` holds the statements and divider entries in source
/// order. `label` is the trimmed frame label (for `rect`, the color text).
/// `color` is set for `rect` frames, null otherwise.
pub const Frame = struct {
    kind: FrameKind,
    label: []const u8,
    wrap: ?bool,
    color: ?[]const u8,
    body: []Stmt,
};

pub const ParticipantStmt = struct {
    actor: ActorId,
    /// Kind resolved for this declaration (config type overrides keyword).
    kind: ActorKind,
    /// Explicit alias from `as` or inline config, when one was written.
    label: ?[]const u8,
    /// True for `create participant|actor` declarations.
    create: bool,
};

pub const ActorStmt = struct {
    actor: ActorId,
};

pub const LinkStmt = struct {
    actor: ActorId,
    label: []const u8,
    url: []const u8,
};

pub const LinksStmt = struct {
    actor: ActorId,
    /// Raw trimmed text passed to the JSON parser.
    text: []const u8,
    /// Parsed top-level object entries; empty when the JSON was invalid or
    /// not an object (Mermaid ignores invalid JSON).
    entries: []const MapEntry,
};

pub const PropertiesStmt = struct {
    actor: ActorId,
    text: []const u8,
    entries: []const MapEntry,
};

pub const DetailsStmt = struct {
    actor: ActorId,
    element_id: []const u8,
};

/// Statement tree. Frames hold nested statements and dividers in source
/// order; all other variants are leaves. Source order is preserved at every
/// level.
pub const Stmt = union(enum) {
    participant: ParticipantStmt,
    destroy: ActorStmt,
    message: Message,
    activate: ActorStmt,
    deactivate: ActorStmt,
    note: Note,
    autonumber: AutonumberStmt,
    frame: Frame,
    divider: Divider,
    title: []const u8,
    acc_title: []const u8,
    acc_descr: []const u8,
    link: LinkStmt,
    links: LinksStmt,
    properties: PropertiesStmt,
    details: DetailsStmt,
};

/// Flat message-list position of a create or destroy declaration, matching
/// Mermaid's `createdActors`/`destroyedActors` values.
pub const ActorPosition = struct {
    actor: ActorId,
    position: Position,
};

/// The parsed diagram. See the file header for lifetimes, entity policy,
/// numbering, activation, and create/destroy derivation rules.
pub const Model = struct {
    /// Actors in first-mention order.
    actors: []Actor,
    boxes: []Box,
    stmts: []Stmt,
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    autonumber: Autonumber,
    created_actors: []ActorPosition,
    destroyed_actors: []ActorPosition,
    /// Lookup only: never iterate this to produce output. The deterministic
    /// order is `actors`.
    actor_lookup: std.StringHashMapUnmanaged(ActorId),

    pub fn actorIndex(self: *const Model, id: []const u8) ?ActorId {
        return self.actor_lookup.get(id);
    }

    pub fn actor(self: *const Model, id: ActorId) *const Actor {
        assert(id < self.actors.len);
        return &self.actors[@intCast(id)];
    }

    /// Caller config `showSequenceNumbers` ORed with the latest `autonumber`
    /// visibility. Per-message visibility still walks `Stmt.autonumber`.
    pub fn showSequenceNumbers(self: *const Model, config_show: bool) bool {
        return config_show or self.autonumber.visible;
    }

    /// Resolves a per-item wrap override against the caller's global wrap.
    pub fn resolveWrap(item: ?bool, global_wrap: bool) bool {
        return item orelse global_wrap;
    }
};
