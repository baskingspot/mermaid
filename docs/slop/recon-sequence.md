# Sequence, preprocess, and detection reconnaissance

Reconnaissance for baskingspot/mermaid, 2026-12-26. Mermaid 12.1.0 sequence grammar and specs plus the preprocess and diagram-detection pipeline.

Read-only reconnaissance for `/Users/matt/code/baskingspot/mermaid`. Repo state: scaffold only (`src/root.zig` is a refAllDecls stub); no parser, preprocessing, or renderer code exists yet. `AGENTS.md` and `docs/slop/design.md` say the 19 vendored Jison grammars in `corpus/mermaid-12.1.0/grammar/` and the 157 ported specs are the syntax authority, and `corpus/official/` is reference output, not golden bytes.

External references fetched for this note:

- Mermaid `mermaid@12.1.0`, commit `21f72f07ea22c0af48a3149c550654e80d8e40cb`:
  `packages/mermaid/src/preprocess.ts`, `diagram-api/regexes.ts`, `diagram-api/comments.ts`,
  `diagram-api/frontmatter.ts`, `diagram-api/detectType.ts`, `diagram-api/diagram-orchestration.ts`,
  `utils.ts`, `utils/sanitizeDirective.ts`, each diagram's `*Detector.ts`, and `schemas/config.schema.yaml`.
- Pele `obsidianmd/pele`, commit `3a2f075ee0c3d914f0fad3545fc0f193693975ac`:
  `src/core.ts`, `src/preprocess.ts`, `src/detect.ts`, `src/text/entities.ts`,
  `src/diagrams/sequence/{types,parser,lexer,render,db,actors}.ts`.
  (`docs/slop/references.md` already records this clone and commit.)

---

# Part A — Sequence diagrams

## A1. Grammar and lexer facts

Primary file: `corpus/mermaid-12.1.0/grammar/sequence/sequenceDiagram.jison` (423 lines).

Header directive: `%lex` with `%options case-insensitive`. Every keyword in this lexer is therefore case-insensitive (`participant`, `PARTICIPANT`, `Note`, `LEFT OF`, `Autonumber`, `END`, `AS`, `AccTitle`, ...). Storage of actor ids preserves the spelling used in the source (spec: `participant LINK as Channel` keeps key `LINK`).

Lexer start states: `ID` (participant id), `ALIAS` (after `as`), `LINE` (rest of a keyword line), `CONFIG` (inside `@{...}`), `CONFIG_DATA`, `acc_title`, `acc_descr`, `acc_descr_multiline`.

Rules that matter:

- `[\n]+` returns `NEWLINE` first; `\s+` skips horizontal whitespace. `;` also returns `NEWLINE`. EOF returns `NEWLINE`.
- Comments skipped in the lexer: `#` to end of line (in INITIAL, ID, ALIAS, LINE), `%%(?!\{)...` and a trailing `%%...` rule. `%%` line-leading comments are already stripped by preprocess.
- `NUM` is `([0-9]+(\.[0-9]{1,2})?|\.[0-9]{1,2})(?=[ \n]+)` — only 0, 1, or 2 decimal places, and must be followed by whitespace/newline.
- Actor id in ID state: `[^<>:\n,;@\s]+` (so no whitespace, `<`, `>`, `:`, `,`, `;`, `@`; `-`, `=`, `.` are allowed). Guarded lookaheads for `@{`, `as`, newline/`;`/`#`/EOF. Any ID line with `<` or otherwise unmatched becomes `INVALID` (parse error); a fallback `<ID>[^\n]+` becomes `INVALID`.
- Message-position actor token is the large negative-class rule at the bottom of the lexer; it avoids consuming arrow characters so `Alice-in-Wonderland->Bob` works. It trims the token.
- Actor-menu keywords `link`, `links`, `properties`, `details` match only when followed by whitespace and a character not in `/\\+()<>:,\s-`; otherwise they fall through to the actor token. `actor` in the grammar also accepts the literal `'link'` token (`actor: ACTOR | 'link'`). This is the regression covered by `keywordActors.spec.ts`.
- `title` requires whitespace then text; `title:` is the legacy form. `accTitle:` / `accDescr:` take the rest of line; `accDescr { ... }` captures lines until `}`.
- `sequenceDiagram` header token is `SD`. Header detection is case-sensitive (see Part B), unlike the lexer.

## A2. Statement inventory

| Feature              | Grammar forms                                                                                                                                    | Notes                                                                                                                                                                                                                                                                     |
| -------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Participant          | `participant ID`, `participant ID as TEXT`, `participant ID@{...}`, `participant ID@{...} as TEXT`                                               | draw kind `participant`                                                                                                                                                                                                                                                   |
| Actor                | same with `actor`                                                                                                                                | draw kind `actor` (stick figure)                                                                                                                                                                                                                                          |
| Participant config   | `ID@{ "type": "...", "alias": "..." }`, whitespace tolerated before `@{`, single/double quotes and unquoted keys accepted by the YAML-ish parser | `corpus/.../specs/sequence/sequenceDiagram.spec.js` tests quoted/unquoted/single-quote keys, hyphenated ids, malformed JSON/colon/brace errors                                                                                                                            |
| Create               | `create participant ID [as TEXT]`, `create actor ID [as TEXT]`, with config too                                                                  | `create` prefixes a `participant_statement`; resulting statement type `createParticipant`                                                                                                                                                                                 |
| Destroy              | `destroy ID`                                                                                                                                     | statement type `destroyParticipant`; does not delete the actor                                                                                                                                                                                                            |
| Box                  | `box [COLOR] [TITLE]` ... `end`; body accepts participant/actor/destroy declarations only (no nested box, no `create`)                           | parseBoxData splits leading CSS color or `rgb()/rgba()/hsl()/hsla()` function from title. No color ⇒ fill `transparent`, whole line is the title. `box aqua` ⇒ fill `aqua`, no title. `box Another Group` ⇒ `Another` is not a color ⇒ transparent, title `Another Group` |
| Autonumber           | `autonumber`, `autonumber OFF`, `autonumber NUM`, `autonumber NUM NUM`                                                                           | first NUM = start, second = step; defaults start 1, step 1. `autonumber 10.1 .01` valid; `autonumber 10.001` must error (not NUM). `off` sets `sequenceVisible:false`                                                                                                     |
| Activate/deactivate  | `activate ID`, `deactivate ID`                                                                                                                   | synthetic `ACTIVE_START` / `ACTIVE_END` entries enter the message list                                                                                                                                                                                                    |
| Activation shorthand | `A->>+B: msg` activates receiver; `A->>-B: msg` deactivates sender                                                                               | inserts synthetic `activeStart`/`activeEnd` immediately after the message entry                                                                                                                                                                                           |
| Notes                | `note left of ID: TEXT`, `note right of ID: TEXT`, `note over ID: TEXT`, `note over ID,ID: TEXT`                                                 | placement enum LEFTOF/RIGHTOF/OVER (`0/1/2`); multi-actor coerced to `[to, from]` pair preserving order                                                                                                                                                                   |
| Messages             | `A ARROW B: TEXT` (plus optional `+`/`-` after arrow, plus `()` central forms)                                                                   | see arrow table below                                                                                                                                                                                                                                                     |
| Loop                 | `loop [TEXT]` ... `end`                                                                                                                          | empty label allowed                                                                                                                                                                                                                                                       |
| Rect                 | `rect COLOR` ... `end`                                                                                                                           | nested rects allowed; label stored as message text; docs/grammar expect a color string such as `rgb(191, 223, 255)` (a `#hex` would be eaten as a comment by `restOfLine`)                                                                                                |
| Opt                  | `opt [TEXT]` ... `end`                                                                                                                           | empty label allowed                                                                                                                                                                                                                                                       |
| Alt / else           | `alt TEXT` ... `else TEXT` ... `end`                                                                                                             | multiple `else` sections allowed                                                                                                                                                                                                                                          |
| Par / and            | `par TEXT` ... `and TEXT` ... `end`                                                                                                              | multiple `and` sections allowed, nested par allowed                                                                                                                                                                                                                       |
| Par-over             | `par_over TEXT` ... `and TEXT` ... `end`                                                                                                         | start type `PAR_OVER_START` (32); ends `PAR_END`                                                                                                                                                                                                                          |
| Critical / option    | `critical TEXT` ... `option TEXT` ... `end`                                                                                                      | multiple `option` dividers                                                                                                                                                                                                                                                |
| Break                | `break TEXT` ... `end`                                                                                                                           | end entry carries `optText` in the grammar (quirk, not a separate label)                                                                                                                                                                                                  |
| Title                | `title TEXT`, `title: TEXT`                                                                                                                      | ends at `#` or `;`; substring(6) or substring(7) applied; can appear anywhere in the document; last wins                                                                                                                                                                  |
| Accessibility        | `accTitle: TEXT`, `accDescr: TEXT`, `accDescr { multiline }`                                                                                     | accTitle trims leading spaces; multiline accDescr keeps newlines and strips leading whitespace after a newline; single-line stops at newline/`;`/`#`                                                                                                                      |
| Links                | `link ID: LABEL @ URL`, `links ID: { "Label": "URL", ... }`                                                                                      | `link` splits at first `@` (`key = before@ .trim()`, value after@ trimmed); `links` is JSON parsed into a map; repeated `links` merge; invalid JSON is logged/ignored (Pele: silently ignored)                                                                            |
| Properties           | `properties ID: { "class": "...", "icon": "@clock" }`                                                                                            | experimental JSON map stored per actor                                                                                                                                                                                                                                    |
| Details              | `details ID: ELEMENT_ID`                                                                                                                         | stores an element id only (Mermaid reads a DOM element; Pele/spec skip DOM read and keep the id)                                                                                                                                                                          |

## A3. Arrow and line-type inventory

All arrows are matched by the lexer and mapped to `LINETYPE` values (numbers from `pseq/types.ts`; the values are Mermaid's and assertions in specs check them):

| Syntax                           | Token                                                                                                        | LINETYPE                    | Line   | Head(s)                     |
| -------------------------------- | ------------------------------------------------------------------------------------------------------------ | --------------------------- | ------ | --------------------------- |
| `->>`                            | `SOLID_ARROW`                                                                                                | `SOLID` (0)                 | solid  | filled arrow at receiver    |
| `-->>`                           | `DOTTED_ARROW`                                                                                               | `DOTTED` (1)                | dotted | filled arrow at receiver    |
| `<<->>`                          | `BIDIRECTIONAL_SOLID_ARROW`                                                                                  | `BIDIRECTIONAL_SOLID` (33)  | solid  | filled arrows both ends     |
| `<<-->>`                         | `BIDIRECTIONAL_DOTTED_ARROW`                                                                                 | `BIDIRECTIONAL_DOTTED` (34) | dotted | filled arrows both ends     |
| `->`                             | `SOLID_OPEN_ARROW`                                                                                           | `SOLID_OPEN` (5)            | solid  | none (open line)            |
| `-->`                            | `DOTTED_OPEN_ARROW`                                                                                          | `DOTTED_OPEN` (6)           | dotted | none                        |
| `-x`                             | `SOLID_CROSS`                                                                                                | `SOLID_CROSS` (3)           | solid  | cross at receiver           |
| `--x`                            | `DOTTED_CROSS`                                                                                               | `DOTTED_CROSS` (4)          | dotted | cross at receiver           |
| `-)`                             | `SOLID_POINT`                                                                                                | `SOLID_POINT` (24)          | solid  | open/point head at receiver |
| `--)`                            | `DOTTED_POINT`                                                                                               | `DOTTED_POINT` (25)         | dotted | open/point head at receiver |
| `-\|\`                           | `SOLID_ARROW_TOP`                                                                                            | `SOLID_TOP` (41)            | solid  | half head (top half)        |
| `-\|/`                           | `SOLID_ARROW_BOTTOM`                                                                                         | `SOLID_BOTTOM` (42)         | solid  | half head (bottom half)     |
| `-\\`                            | `STICK_ARROW_TOP`                                                                                            | `STICK_TOP` (43)            | solid  | half stick head top         |
| `-//`                            | `STICK_ARROW_BOTTOM`                                                                                         | `STICK_BOTTOM` (44)         | solid  | half stick head bottom      |
| `--\|\`, `--\|/`, `--\\`, `--//` | `SOLID_ARROW_TOP_DOTTED`, `SOLID_ARROW_BOTTOM_DOTTED`, `STICK_ARROW_TOP_DOTTED`, `STICK_ARROW_BOTTOM_DOTTED` | 51–54                       | dotted | half heads                  |
| `/\|-`, `\|-`, `//-`, `\\-`      | `..._REVERSE` variants                                                                                       | 45–48                       | solid  | half heads on sender side   |
| `/\|--`, `\|--`, `//--`, `\\--`  | `..._REVERSE_DOTTED` variants                                                                                | 55–58                       | dotted | half heads on sender side   |

Central connection syntax (token `()` appears before/after the arrow):

- `A ->>() B` → `CENTRAL_CONNECTION` (59), `activate: true`, synthetic `centralConnection` entry on receiver.
- `A ()->> B` → `CENTRAL_CONNECTION_REVERSE` (60), `activate: false`, synthetic `centralConnectionReverse` entry on sender.
- `A ()->>() B` → `CENTRAL_CONNECTION_DUAL` (61), `activate: true`, emits both synthetic entries.
- Docs example also uses `Alice->>()John`, `John()->>()Alice`; specs cover all combinations with `->>`, `-->>`, `<<->>`, `<<-->>`.

Other LINETYPE values: `NOTE` 2, `LOOP_START/END` 10/11, `ALT_START/ELSE/END` 12/13/14, `OPT_START/END` 15/16, `ACTIVE_START/END` 17/18, `PAR_START/AND/END` 19/20/21, `RECT_START/END` 22/23, `AUTONUMBER` 26, `CRITICAL_START/OPTION/END` 27/28/29, `BREAK_START/END` 30/31, `PAR_OVER_START` 32.

## A4. Message text, wrapping, entities, comments

- Message/note/loop-label text is everything after the first `:` up to `#`, `;`, or end of line. A bare `A->>B:` is valid and yields empty text (spec `should parse a message with a trailing colon but no content`).
- Optional per-item wrap prefix: `:wrap:`, `:nowrap:` immediately after the colon (also allowed on note/loop/opt/alt/par labels and box titles via `restOfLine`). `parseMessage` extracts it: `wrap=true` / `wrap=false`, or `undefined` if unspecified. Effective wrap = item override ?? global `wrap` config/directive. A `nowrap:` prefix forces no wrap even when global wrap is on.
- Text is trimmed after removing the wrap prefix.
- `<br>`, `<br/>`, `<br />`, `<br \t/>` are preserved verbatim in the model and become line breaks at render (`should handle different line breaks`); the parser does not split lines itself.
- HTML attribute normalization happens in preprocess: double quotes in `<tag a="b">` become single quotes (`<tag a='b'>`) because the parser/sanitizer expects single quotes. This applies even inside message text.
- Entity codes: the sequence lexer treats `#` as a comment start, so Mermaid hides entity codes before parsing. Mermaid `encodeEntities` replaces `#[word;]` / numeric `#9829;` with `ﬂ°` + (`°` if all digits) + inner + `¶ß`; decoding restores and decodes HTML entities. Pele implements the same placeholders plus an entity table (`&amp;`, `&lt;`, `&quot;`, `&apos;`, `&nbsp;`, Greek letters, math symbols, `&hearts;`, `&infin;`, etc.; decimal `&#NNN;` and hex `&#xHH;` via its `RE_ENTITY`). In sequence text `#9829;` → U+2665 and `#infin;` → U+221E. Unknown names are left as written. The `style`/`classDef` trailing-semicolon workaround (drop a `;` after a `#color`) is in Mermaid and Pele before entity encoding.
- Comments: preprocess removes whole lines matching `^\s*%%(?!{)[^\n]+\n?` and then `trimStart()`. A line that is exactly `%%` (nothing after it) is not removed because the regex requires `[^\n]+`. The sequence lexer also skips `#...`, `%%...`, and trailing `%%` comments.
- Semicolons act as newlines everywhere (`sequenceDiagram;Alice->Bob: hi;Note right of Bob: x;` parses), and they terminate message/note/frame labels.
- Leading/blank lines/spaces are ignored; the grammar has a vestigial `SPACE` rule but the lexer skips whitespace. EOF as newline means a final statement without a newline is accepted.
- Entity/name parsing details: `participant A as Alice` stores id `A`, description `Alice`; `participant A` → description `A`; implicit actors from messages get description = id and kind `participant`. `actor` declaration sets draw kind `actor`. External `as` alias takes precedence over inline `@{"alias": ...}`. A participant declared multiple times with the same id collapses to one actor entry (spec `should handle same actor with different whitespace properly`: `participant Alice` three times → keys `['Alice']`). Same actor in two different boxes is a semantic error.

## A5. Semantics enforced by the specs (non-skipped)

From `corpus/mermaid-12.1.0/specs/sequence/sequenceDiagram.spec.js` and `keywordActors.spec.ts`:

- State is per-parse: parsing three diagrams must not leak messages (each instance has its own DB; `Diagram.fromText` constructs fresh state).
- Default `showSequenceNumbers` false; `autonumber` makes it true. `autonumber 10.01 .01` yields message `msgModel.sequenceIndex` 10.01, 10.02, 10.03; `autonumber 10.1 .1` gives 10.1, 10.2, 10.3. `autonumber 10.001` must throw. Only line messages increment/carry numbers; notes, activations, frame markers, and the autonumber entry itself do not.
- Activations: `activate`/`deactivate` and `+`/`-` insert extra entries in `getMessages()` (e.g. one `-->>+` message produces 4 entries: message, ACTIVE_START, message, ACTIVE_END). Stacked activation is allowed (LIFO per actor). Deactivating an inactive participant is a parse/apply error (`should handle fail parsing when activating an inactive participant`, using `mermaidAPI.parse` and expecting throw).
- Message entries carry `{id, from, to, message, wrap, type, activate, centralConnection}` (spec inline snapshots check `activate:false`, `centralConnection:0`, `id:"0"`, `type:5/6`, `wrap:false`).
- Notes are appended to `getMessages()` with `type: NOTE`; `Note over A` gives `from=to=A`; `Note over A,B` gives `from=A,to=B` (order preserved, even if not left-to-right). Rect start/end are entries with `message` = color string (`rect rgb(200, 255, 200)`). Loop/opt/alt/par/critical/break start entries carry labels; end entries carry their type; `else`/`and`/`option` are divider entries.
- Special characters in labels stop at `#` and `;`: `Alice->Bob: -:<>,;# comment` → message `-:<>,`; same for notes, loop, opt, alt, par, `else`, `and`. Empty labels (`loop`, `opt # comment`, `par;Bob...`) become `''`.
- Comments and blank lines do not count as statements (`messages.length` tests).
- Links: `link a: Endpoint @ https://...` stores `{Endpoint: url}`; multiple `link`/`links` accumulate; `links` JSON merges; query strings with `@` after the first separator work. Properties JSON stored; malformed JSON ignored. Details stores id.
- Box: `box green Group 1` → `{name:'Group 1', actorKeys:['a','b'], fill:'green'}`; no color → fill `transparent`; no title (`box aqua`) → name falsy; `box Another Group` → transparent + name `Another Group` (color/word split behavior).
- Creation/destruction: `create participant c` sets `createdActors.get('c') === 1` (index into messages at the apply point), `create actor d as Donald` has type `actor`, description `Donald`, `createdActors.get('d') === 3`; `destroy a` records `destroyedActors.get('a') === 1` without deleting the actor; create+destroy of the same actor works once. Creating an id that already exists (even if previously destroyed) errors. A create must be followed by a message to the created participant; a destroy must be followed by a message involving the destroyed participant, else error.
- Central connection tests assert `CENTRAL_CONNECTION`, `_REVERSE`, `_DUAL` types/order for both solid and dotted and bidirectional arrows; parsing without `()` must be unchanged.
- Extended participant syntax: `participant Alice@{ "type" : "database" }`, single quotes, unquoted key, whitespace before `@{`; cases: malformed JSON, missing colon, missing closing brace all must throw; alias precedence external `as` over inline `alias`; inline alias without type works; actor with `@{"type":"actor","alias":"End User"}`; known types `boundary`, `control`, `entity`, `database`, `collections`, `queue`, `actor`, `participant`; unknown/absent type model kind defaults to `participant`.
- Keyword actors (`keywordActors.spec.ts`): `Link`, `link`, `LINK`, `Links`, `Properties`, `Details` are usable as participant ids and message endpoints (spaces around arrows, space before colon), preserve spelling, and words like `link` inside a message body are not directives. `link`/`links`/`properties`/`details` statements still parse. `details` statement skipped for DOM read, but parsing must keep id.
- Important skipped tests and reasons (35 bullets in `corpus/mermaid-12.1.0/specs/sequence/SKIPPED.md`, 26 skipped `sequenceDiagram.spec.js` tests, 1 `keywordActors.spec.ts` test, 8 unported spec files):
  - 6 tests exercise Mermaid renderer `bounds` bookkeeping directly, no diagram parsed (`should handle a simple bound call`, expanding bound, inserts within bound, loop bounds variants).
  - 19 tests assert pixel positions in `renderer.bounds` ("no layout parity; Pele has its own layout; parsing covered in tests/render/sequence.test.ts").
  - 1 checks Jison own-property requirements on SequenceDB (no Jison runtime).
  - 1 `keywordActors` `details` test needs DOM page element.
  - 8 unported files: `actorBandModel.spec.ts`, `actorSizing.spec.ts`, `lifelineStart.spec.ts`, `noteFontWeight.spec.ts`, `palettePicking.spec.ts`, `rectSectionFill.spec.ts`, `sequenceRenderer.spec.js`, `svgDraw.spec.js` — all DOM/d3/theme/pixel checks, not parser semantics.

## A6. Edge cases and pitfalls

1. **Header case sensitivity vs statement case insensitivity.** Detection regex for `sequenceDiagram` is case-sensitive, but the lexer is `%options case-insensitive`. `sequenceDiagram` must be exact; `participant`/`NOTE`/`END` need not be.
2. **Keywords as ids.** `end` cannot be an actor id (token wins). `link` is specially accepted as an actor (`actor: 'link'`), `links`/`properties`/`details` work only because their lookahead fails; an actor literally named `link` followed by whitespace+word may collide. `as` requires whitespace on both sides; `participant X_AutoPublishable asAAAA...` must fail with a parse error, not a hang/lexical-error only (spec has a 5s guard).
3. **`#` and `;` truncation.** Any raw `#` starts a comment, `;` ends an expression; raw `#rgb` colors in `rect`/box are unsafe. Use encoded `#35;` if literal text is needed. URLs containing `;` or `#` are truncated unless encoded.
4. **Wrap semantics.** Global `wrap` (config/frontmatter/directive) applies to messages, notes, actor descriptions, box titles, frame labels; per-item `wrap:`/`nowrap:` overrides. `wrap: false` vs unspecified (`undefined`) matters in the model and parity tests. `wrapPadding` default 10.
5. **Autonumber decimal grammar.** Only up to 2 decimal places and only when followed by whitespace/newline. Start/step are per-message counter state; `off` hides but does not necessarily reset counters (Pele leaves current/step). Round each increment to hundredths (`Math.round((current+step)*100)/100`), equivalent to fixed-point hundredths; do not accumulate float drift.
6. **Activation bookkeeping must be semantic, not best-effort.** Extra deactivation is an error, not silently ignored. Rendering must still handle an activation stack for nested bars; specs check message-list entries interleaved in a specific order (message then synthetic activation entries).
7. **Creation/destruction adjacency.** Create/destroy statements are validated against the immediately following message. Created/destroyed indices are positions in the statement/message list at the time of the declaration, not the count of arrows. Actor re-creation under the same id is forbidden even after destruction; use `as` alias. Destruction ends the lifeline (cross) and removes the bottom mirror actor in layout.
8. **Box grammar is restrictive.** `box` body can only contain participant/actor/destroy lines and newlines; nested box/`create` are syntax errors. Color and title are split by a first-word/CSS-function rule; unknown first word becomes title with transparent fill. Same participant cannot be placed in two boxes; participants after `end` are unboxed, and a later box cannot re-add a boxed actor.
9. **Frames are recursive and require matching `end`.** Unclosed frame or box is a syntax error. `else`/`and`/`option` are only valid inside their block. `par_over` is a distinct start type. `break` end carries `optText` not a fresh label. Rect labels are colors, not bracketed text in Mermaid's rendering (unlike loop/alt/opt/par/critical/break which render `[label]`).
10. **Title/acc fields.** `title` and `title:` are different lexer rules with different substring offsets; a missing space after `title` yields `titlefoo` (not title keyword). Multiple titles overwrite. `accDescr {}` preserves newlines; trim each line's leading whitespace only. `accTitle`/`accDescr` are accessibility metadata, not the visible title.
11. **Participant config parsing.** Not strict JSON: single quotes, unquoted keys, whitespace and inline alias are accepted. Malformed blocks must error. It is safest to treat the block as YAML/JSON5-like map with `type`/`alias`; reject if unparsable, missing colon, or missing brace. Unknown `type` values are stored verbatim; render fallback is `participant`.
12. **Duplicate declarations and implicit actors.** First occurrence order defines actor order and column order; a later `participant Alice` with no new description must not reset links/properties/box or reorder. Implicit actors from messages/notes are created on first mention with kind `participant`, label = id. `note over A,B` must ensure both actors become known.
13. **Comment stripping before entity encoding.** Preprocess must not lose `#name;` while removing `#` comments; encode entities before handing text to a lexer that treats `#` as a comment, or the lexer must recognize `#\w+;` as entity code first. Likewise `%%{...}%%` directives are removed globally before parsing, even if they appear inside a message line.
14. **Detection vs parsing text differ.** Detection runs on frontmatter/directive/comment-stripped text; parsing runs on text with frontmatter/directives removed but with comments removed only by the line-comment pass, and with entities encoded. Do not hand the detector the raw preprocessed-for-parse text if comments/directives are still present.
15. **Official render reference details.** `corpus/official/sequence_basic_official.svg`: viewBox `-50 -10 450 259`, actor boxes 150×65 (`rx=3`), mirrored bottom actors, 16px font, lifelines between top and bottom actors. `sequence_frames_official.svg`: frame label text is `[success]` / `[failure]`, frame kind `alt`/`loop` in a tab, dotted `-->>` uses dashed `messageLine1`, activations draw narrow rects. These are visual references only.

## A7. Proposed sequence model (Zig)

The model should be syntax-faithful but not tied to Mermaid's d3/JS observations. Suggested shape (arena-owned slices; maps as ordered arrays + index map to preserve first-mention order):

```zig
pub const ActorKind = enum { participant, actor, boundary, control, entity, database, collections, queue };

pub const Arrow = enum {
    solid_open, dotted_open, solid, dotted,
    solid_cross, dotted_cross, solid_point, dotted_point,
    bidir_solid, bidir_dotted,
    // 16 half-head styles: top/bottom x solid/stick x normal/reverse x solid/dotted
    half_solid_top, half_solid_bottom, half_stick_top, half_stick_bottom,
    // ... named explicitly or { base, dotted, reverse, stick, half }
};

pub const Message = struct {
    from: ActorId,
    to: ActorId,
    arrow: Arrow,
    text: []const u8,          // trimmed, wrap prefix stripped
    wrap: bool,                // per-item override resolved with global
    activate: bool,            // '+' shorthand / central dual
    central: enum { none, connection, reverse, dual },
    // derived in layout: line y, label box, number badge
};

pub const Note = struct {
    placement: enum { left_of, right_of, over },
    from: ActorId,
    to: ActorId,               // equal to from for single-actor notes
    text: []const u8,
    wrap: bool,
};

pub const FrameKind = enum { loop_, alt, opt, par, par_over, critical, break_, rect };

pub const Stmt = union(enum) {
    participant: struct { id: []const u8, kind: ActorKind, draw: bool, label: ?[]const u8, config: ?ParticipantConfig },
    create: struct { id: []const u8, kind: ActorKind, label: ?[]const u8, config: ?ParticipantConfig },
    destroy: []const u8,
    message: Message,
    activate: []const u8,
    deactivate: []const u8,
    note: Note,
    autonumber: struct { start: ?Number, step: ?Number, visible: bool },
    frame: struct { kind: FrameKind, label: []const u8, wrap: bool, color: ?[]const u8, body: []Stmt },
    divider: struct { kind: enum { else_, and_, option }, label: []const u8, wrap: bool },
    title: []const u8,
    acc_title: []const u8,
    acc_descr: []const u8,
    link: struct { actor: []const u8, label: []const u8, url: []const u8 },
    links: struct { actor: []const u8, json: []const u8 },
    properties: struct { actor: []const u8, json: []const u8 },
    details: struct { actor: []const u8, element_id: []const u8 },
};

pub const Actor = struct {
    id: []const u8,
    label: []const u8,          // description/alias (defaults to id)
    kind: ActorKind,
    explicit: bool,             // declared vs implicit
    declared_at: usize,
    box: ?u32,
    wrap: bool,
    links: []Link,
    properties: []Property,
    details: ?[]const u8,
};

pub const Box = struct { name: ?[]const u8, fill: []const u8, wrap: bool, actor_ids: []const u32 };

pub const SequenceModel = struct {
    actors: []Actor,            // first-mention order
    actor_index: []const u32,   // or hash map id -> index
    boxes: []Box,
    stmts: []Stmt,              // nested tree preserves frame structure
    title: ?[]const u8,
    acc_title: ?[]const u8,
    acc_descr: ?[]const u8,
    config: SequenceConfig,
};
```

If we want the ported parser specs to pass without rewriting their assertions, add a compatibility projection that expands to Mermaid's flat `messages` list: message, then synthetic `ACTIVE_START`/`ACTIVE_END`/central entries; notes as `NOTE` entries; frame start/divider/end entries; autonumber entry; even `create`/`destroy` indices as message-list positions. Do not make layout depend on that flattened list; layout is simpler on the nested `Stmt` tree.

## A8. Layout requirements (sequence)

From Mermaid's renderer behavior as exercised in the specs and Pele's reference layout (`src/diagrams/sequence/render.ts` at the Pele commit above; constants are reference, not syntax authority):

- **Columns.** One column per actor in first-mention order. Column x spacing is at least `actorMargin` plus half widths of adjacent actor boxes, and must be widened by the maximum requirement of any message/note crossing those lifelines: label widths of messages (with `messagePadding`), note widths (with `noteMargin`), self-message loop width, creation box half-width, central-connection circle diameter, and sequence-number badge width. Long messages spanning multiple lifelines distribute their required extra width across the intervening gaps. Boxes add `boxMargin` around member runs and may push outer gaps to fit the box title. Adjacent boxes get separation `boxMargin` at boundaries; unboxed actors have no box padding.
- **Actor boxes.** Top row at margin. Default `width` 150, `height` 65 (schema defaults; Pele uses minima/`actorMargin` differently). All top boxes share a common bottom line (bottom-aligned); box top is `headBottom - height`; label centered; rounded corners (`rx=3`). `actor` kind draws a stick figure above the label (kind-specific shapes: actor, boundary, control, entity, database, collections, queue); participant is a rounded rect. Actor label supports `<br>` line breaks and wrap. Created actors have no top box; their box is placed at the creation message y centered on the lifeline; lifeline begins below that box. Destroyed actors' lifelines end in an X below their destroying message.
- **Lifelines.** Vertical line from the bottom of the top actor box (or creation box) to the bottom mirror actor box (or destroyed X, or diagram bottom). Default `mirrorActors=true`: bottom row of actor boxes (same appearance, bottom labels) aligned with the top; destroyed actors are omitted from the footer. `hideUnusedParticipants` filters actors never referenced.
- **Activation bars.** Narrow rect width `activationWidth` (default 10), centered on lifeline; nested activations stack with a small horizontal offset (Pele: 4; Mermaid's renderer shifts per nesting depth). Each activation starts at the statement/message y and ends at matching deactivate/end-of-diagram, with a minimum height. Message arrows terminate at the activation-bar edge (not the lifeline center); self-messages loop from the activation edge. Explicit `activate`/`deactivate` and `+`/`-` both produce these spans; LIFO stack per actor.
- **Messages.** Horizontal line at a row y; arrowhead(s) at the receiving/sending end per arrow style; dotted styles use a dash pattern; half-arrow heads sit only on one side of the line; `rightAngles=true` makes self-message/edge routes orthogonal where implemented. Label sits above the line (centered, `messageAlign` left/center/right) with a background plate when it crosses lifelines/frames; self-message label sits to the right of the loop (or beside it when wrapping); label height increases row spacing. Sequence number badge sits on the lifeline at the message tail (just after the connection circle if central) and is included in line-width/extent calculations. Self-message is a loop to the right of the sender: leave right, short vertical, return left, with rounded turns; width extends the column requirement; its label and number must fit. Creation message arrow ends at the creation box edge, not the lifeline. `centralConnection` draws a filled circle at the receiver (and/or sender for reverse/dual) and offsets arrow/line accordingly.
- **Notes.** `left of`/`right of` are placed in the gap adjacent to the actor's lifeline with `noteMargin`; `over` a single actor is centered on the lifeline; `over A,B` spans from min to max of the two lifeline x positions with a small overlap, and can push actors further apart. Note height is its wrapped text height plus padding; each note occupies a vertical row and advances y. Notes render above lifelines but below message/actor layers as appropriate; background uses note fill.
- **Frames (loop/alt/opt/par/par_over/critical/break/rect).** Compute horizontal bounds from all enclosed views (messages, notes, nested frames), with frame padding; an empty frame spans all actor columns plus padding. Nested frames grow parent bounds by a nesting inset. Vertically, a frame starts at its header y, is drawn as a rounded rect behind contents, with a kind tab at top-left (kind text `loop`/`alt`/`opt`/`par`/`critical`/`break`/`rect`) and title label `[text]` beside it; `rect` has no tab/title and uses the color fill (semi-transparent if unspecified). `else`/`and`/`option` render a dashed horizontal divider at the row y with the divider label `[text]` on the frame edge. Frame bottom is after its last content plus padding; text may widen the frame up to a wrap limit. Frames can be nested; `par_over` uses the `par` tab label/type but distinct start semantics.
- **Title/accessibility.** Visible `title` is centered above the top actor row and widens the viewport. `accTitle`/`accDescr` populate SVG accessibility metadata (`<title>`/`<desc>`/aria fields), not drawn content.
- **Numbering derivation.** Walk statements in order with `current=1`, `step=1`, `visible=false` (overridden by `showSequenceNumbers`); each arrow line gets `index=current` and `shown=visible || config.showSequenceNumbers`, then advance `current = round((current+step)*100)/100`. Only arrow message types count (not notes, frames, activations, autonumber entries, central synthetic entries). Badge width depends on formatted index. Autonumber statements update current/step/visible where they appear (can occur mid-diagram).
- **Bounds and margins.** Include diagram margins (`diagramMarginX`/`Y` defaults 50/10), top/bottom margins, bottom mirror actor height, box extension, frame/note extents, title text, and `bottomMarginAdj`. Output viewBox must enclose everything; PNG/SVG coordinates finite. `useMaxWidth` controls responsive `max-width`; `width` is the viewport width. Default sequence theme config in Mermaid 12.1.0 schema: `theme: redux-color`, `look: neo` (docs examples explicitly override to `default`/`classic`).

Schema defaults relevant to layout (from `schemas/config.schema.yaml`, `SequenceDiagramConfig`): `activationWidth 10`, `diagramMarginX 50`, `diagramMarginY 10`, `actorMargin 50`, `width 150`, `height 65`, `boxMargin 10`, `boxTextMargin 5`, `noteMargin 10`, `messageMargin 35`, `messageAlign center`, `mirrorActors true`, `forceMenus false`, `bottomMarginAdj 1`, `rightAngles false`, `showSequenceNumbers false`, `actorFontSize 14`, `actorFontFamily '"Open Sans", sans-serif'`, `actorFontWeight 400`, `noteFontSize 14`, `noteFontFamily '"trebuchet ms", verdana, arial, sans-serif'`, `noteFontWeight 400`, `noteAlign center`, `messageFontSize 16`, `messageFontFamily '"trebuchet ms", verdana, arial, sans-serif'`, `messageFontWeight 400`, `wrap false`, `wrapPadding 10`, `labelBoxWidth 50`, `labelBoxHeight 20`, `hideUnusedParticipants false`, `useMaxWidth true`, plus top-level `fontSize 16`, `markdownAutoWrap true`. Font weight/family/size affect measurement and wrapping directly.

---

# Part B — Preprocess, detection, and diagram type headers

## B1. Mermaid preprocess pipeline (authority)

Source: Mermaid `packages/mermaid/src/preprocess.ts`, `diagram-api/{regexes,comments,frontmatter}.ts`, `utils.ts`, commit `21f72f07ea22c0af48a3149c550654e80d8e40cb`. Pele mirrors this in `src/preprocess.ts` and `src/text/entities.ts`.

Order in Mermaid `preprocessDiagram(code)`:

1. **`cleanupText`**
   - Normalize all line endings: `code.replace(/\r\n?/g, '\n')` (CRLF and lone CR become LF).
   - Normalize HTML tags: `<(word)(...)>` with double-quoted attributes `="..."` rewritten to single quotes `='...'` (so parser/sanitizer never sees double quotes inside tags). Only attributes in `<tag ...>` are changed; plain text is untouched.
2. **Frontmatter (`extractFrontMatter`)**
   - Match at start via `matchFrontMatter`, equivalent to `frontMatterRegex = /^([^\S\n\r]*)-{3}\s*[\n\r](.*?)[\n\r]\1-{3}\s*[\n\r]+/s`: opening `---` may have leading horizontal indent (spaces/tabs, not newlines); closing fence has the same indent; requires whitespace/newline after opening and at least one newline after closing. If matched, the entire block is sliced off and `frontmatterLineOffset` counts its newlines.
   - Parse body with js-yaml using `JSON_SCHEMA`; if the body is not an object/array, treat as `{}`. Then **only retain** `title`, `config`, `displayMode`. `displayMode` is copied to `config.gantt.displayMode`. Unknown frontmatter keys are dropped. (Pele throws a syntax error if YAML is invalid; Mermaid's yaml.load throw propagates likewise.)
   - Returned `title` is separate metadata (document title), not the visible `title` statement.
   - A malformed block starting with `---` is not stripped; the `'---'` pseudo-detector then produces a specific error (see B4).
3. **Directives (`processDirectives` / `detectInit`)**
   - Regex `directiveRegex = /%{2}{\s*(?:(\w+)\s*:|(\w+))\s*(?:(\w+)|((?:(?!}%{2}).|\r?\n)*))?\s*(?:}%{2})?/gi`.
   - All directive matches are removed from the text (`removeDirectives`), regardless of position.
   - `detectDirective` first replaces single quotes `'` with double quotes globally on the searched text, then for each match: `type` is the word before `:` or the standalone word; `args` is `match[3]` (single word) or `JSON.parse(match[4].trim())` (JSON body). `%%{init: {...}}%%` and `%%{initialize: {...}}%%` are recognized; `%%{wrap}%%` is recognized. Invalid JSON in a directive is caught: logs an error and returns `{type: undefined, args: null}` — **not** a parse failure.
   - `detectInit` collects all `init`/`initialize` directives, sanitizes each args object, deep-merges them in order (later overrides earlier). If the result has a top-level `config` key, it is moved to `results[detectedDiagramType]` and deleted (`flowchart-v2` maps to `flowchart`). This remap requires detecting the diagram type while directives are still present (detectType itself strips frontmatter/directives/comments).
   - `wrap` handling: any `%%{wrap}%%` (or `%%{init: {"wrap": true}}%%`) sets `initDirective.wrap = true`.
   - `sanitizeDirective` recursively drops keys that start with `__`, contain `proto`/`constr`, are null, or are not in `configKeys` (known Mermaid config keys); for `themeVariables`, non-matching values are blanked; CSS values go through brace-balance sanitization. For a Zig engine, security-level is irrelevant here; at minimum unknown keys can be ignored. Frontmatter config and directive config are merged as `merge({}, frontmatterConfig, directiveInit)` — directive values win over frontmatter.
4. **Comments (`cleanupComments`)**
   - Remove whole lines matching `/^\s*%%(?!{)[^\n]+\n?/gm` (a line whose first non-space chars are `%%` not followed by `{`; requires at least one character after `%%` before the newline), then `trimStart()` the result. Directives are already gone; this pass handles ordinary `%%` comments. It does not remove trailing `%%` comments on a statement line (diagram lexers do that).
5. **Result passed to parser:** `cleaned` text (normalized, frontmatter/directives removed, comment lines removed, trimmed). `withComments` (frontmatter/directives removed, comment lines retained) and `frontmatterLineOffset` are available for source positions; diagrams that need comments use `withComments`. Before parsing, Mermaid encodes entities (`encodeEntities`, see B2).

Order caveats:

- `%%{...}%%` is removed before comment cleanup and before parsing; it can be on a line with other text and still vanish.
- Frontmatter is only recognized at the start; a `---` block after a leading newline or after the header is not frontmatter (and `---` at trimStart triggers the pseudo-error type).
- Frontmatter `title` ≠ statement `title`: both can exist; statement title is the visible diagram title.
- `cleanupText` HTML quoting operates on the normalized string before frontmatter extraction, so it rewrites anything that looks like an HTML tag, including inside YAML/frontmatter (frontmatter is later parsed as YAML from the normalized body).
- BOM: Mermaid has no explicit BOM strip. In JS, `\s`/`trimStart` include U+FEFF, so a leading UTF-8 BOM is effectively skipped by `^\s*` detection and by `trimStart` in cleanupComments; a BOM mid-file is not stripped and can break a token. In Zig, recommend accepting and stripping a leading UTF-8 BOM (`EF BB BF`) before normalization, and preserving Mermaid's tolerant behavior otherwise.
- CRLF: normalized to LF before all steps, so lexers and line-based regexes see LF only.
- Leading whitespace: `trimStart` removes all leading whitespace (including newlines); detection regexes also use `^\s*` (JS `\s` includes newlines), so a header may appear after blank lines/comments. Lexers skip leading whitespace too.

## B2. Entities

From Mermaid `utils.ts`/`text/entities` equivalents and Pele `src/text/entities.ts`:

- Mermaid `encodeEntities` runs before parsing: regex `/#\w+;/g`. Numeric-only inner (`#35;`) becomes `ﬂ°°35¶ß`; named (`#quot;`, `#9829;`, `#infin;`) becomes `ﬂ°quot¶ß`. Placeholder chars prevent `#`/`;` from being parsed as comments/statement ends. `style`/`classDef` lines get the last `;` after a color `#...;` dropped to avoid a CSS semicolon swallowing issue.
- Decode at render/attribute time: restore placeholders back to `&#...;`/`&...;`, then decode HTML entities: decimal `&#NNN;`, hex `&#xHH;`, and named entities (`amp`, `lt`, `gt`, `quot`, `apos`, `nbsp`, `copy`, Greek letters, math symbols, `hearts` 9829, `infin` 8734, etc. — full table in Pele `src/text/entities.ts`; this is the same table Mermaid uses for its entity codes). Unknown names are left unchanged. Invalid code points fall back to the original match.
- Because sequence labels allow `<br>` and arbitrary text, decode only entity syntax, not markup; XML-escape output at SVG emission.
- `#` entities must be encoded before any lexer that treats `#` as comment; `;` entities likewise must not trigger statement termination.

## B3. Detection: exact order and regexes

Mermaid registers detectors in `diagram-api/diagram-orchestration.ts`. Order is significant; first match wins. Two pseudo-diagrams are registered before all normal ones, and three large-feature detectors (`flowchart-elk`, `mindmap`, `architecture`) are registered before the main lazy list when `includeLargeFeatures` is enabled (the default full build). Full order:

1. `error`: `text.toLowerCase().trim() === 'error'` (diagram id `error`)
2. `'---'`: `text.toLowerCase().trimStart().startsWith('---')` (diagram id `---`; its parser throws the malformed-frontmatter message)
3. `flowchart-elk`: `/^\s*flowchart-elk/` (id `flowchart-elk`; mutates `config.layout = 'elk'` and returns true)
4. `mindmap`: `/^\s*mindmap/` (id `mindmap`)
5. `architecture`: `/^\s*architecture/` (id `architecture`)
6. `agentflow`: `/^\s*agentflow-beta\b/` (id `agentflow`)
7. `c4`: `/^\s*C4Context|C4Container|C4Component|C4Dynamic|C4Deployment/` (id `c4`) — **note ungrouped alternation**: the first branch is start-anchored, the other four match anywhere in the text.
8. `kanban`: `/^\s*kanban/` (id `kanban`)
9. `classDiagram`: `/^\s*classDiagram/` (id `classDiagram`; covers `classDiagram-v2`)
10. `er`: `/^\s*erDiagram/` (id `er`)
11. `gantt`: `/^\s*gantt/` (id `gantt`)
12. `info`: `/^\s*info/` (id `info`)
13. `pie`: `/^\s*pie/` (id `pie`)
14. `requirement`: `/^\s*requirement(Diagram)?/` (id `requirement`)
15. `sequenceDiagram`: `/^\s*sequenceDiagram/` (id `sequence`)
16. `swimlane`: `/^\s*swimlane-beta\b/` (id `swimlane`)
17. `flowchart-v2`: `/^\s*(graph|flowchart)/` (id `flowchart-v2`; covers `graph`, `flowchart`, and `flowchart-elk` if not earlier)
18. `timeline`: `/^\s*timeline/` (id `timeline`)
19. `gitGraph`: `/^\s*gitGraph/` (id `gitGraph`)
20. `state`: `/^\s*stateDiagram/` (id `stateDiagram`; covers `stateDiagram` and `stateDiagram-v2`)
21. `journey`: `/^\s*journey/` (id `journey`)
22. `quadrantChart`: `/^\s*quadrantChart/` (id `quadrantChart`)
23. `sankey`: `/^\s*sankey(-beta)?/` (id `sankey`)
24. `packet`: `/^\s*packet(-beta)?/` (id `packet`)
25. `xychart`: `/^\s*xychart(-beta)?/` (id `xychart`)
26. `block`: `/^\s*block(-beta)?/` (id `block`)
27. `eventmodeling`: `/^\s*eventmodeling/` (id `eventmodeling`)
28. `treeView`: `/^\s*treeView-beta/` (id `treeView`)
29. `radar`: `/^\s*radar-beta/` (id `radar`)
30. `ishikawa`: `/^\s*ishikawa(-beta)?\b/i` (id `ishikawa`)
31. `treemap`: `/^\s*treemap/` (id `treemap`)
32. `railroad`: `/^\s*railroad-beta/i` (id `railroad`)
33. `railroadEbnf`: `/^\s*railroad-ebnf-beta/i` (id `railroadEbnf`)
34. `railroadAbnf`: `/^\s*railroad-abnf-beta/i` (id `railroadAbnf`)
35. `railroadPeg`: `/^\s*railroad-peg-beta/i` (id `railroadPeg`)
36. `venn`: `/^\s*venn-beta/` (id `venn`)
37. `wardley`: `/^\s*wardley-beta/i` (id `wardley`)
38. `cynefin`: `/^\s*cynefin-beta(?:[\s:]|$)/` (id `cynefin`)
39. `usecase`: `/^\s*usecase-beta(?:\s|$)/` (id `usecase`)

Pele's `src/detect.ts` at the pinned commit has the same 33 logical types and the same broad order (it folds railroad variants into `railroad` but records `mermaidType` `railroadEbnf`/`railroadAbnf`/`railroadPeg`). Its `c4` regex is grouped as `^\s*(?:C4Context|C4Container|C4Component|C4Dynamic|C4Deployment)`, which is a deliberate tightening versus Mermaid's ungrouped regex; record this divergence if exact Mermaid behavior is needed. Pele regexes for `ishikawa`, `railroad-*`, `wardley` carry `/i`; `c4` is case-sensitive and uppercase-prefixed; all others are case-sensitive. All detection is on text after frontmatter removal, directive removal, and `stripAnyComments` (equivalent to replacing `\s*%%.*\n` globally and leaving a final `%%` with no newline untouched), not on raw input.

`detectType` pipeline in Mermaid (exact order):

```
frontMatter = matchFrontMatter(text)
text = stripAnyComments((frontMatter ? text.slice(frontMatter.length) : text).replace(directiveRegex, ''))
for each detector in registration order: if detector(text, config) return key
throw UnknownDiagramError(`No diagram type detected matching given configuration for text: ${text}`)
```

Consequences:

- Blank lines and whitespace before the header are tolerated because of `^\s*`.
- `%%` comment lines are stripped before detection; inline `%%` after header may confuse a detector only if it appears before the header on the same line.
- Directive matches are removed before detection (`%%{init:...}%%` does not hide the header).
- A valid frontmatter block is sliced off before detection; a malformed `---` block remains and is caught by the `---` detector.
- Detectors are prefix matches without word boundaries except the noted `\b`/`(?:...)` cases, so `pie` matches `piece`, `info` matches `information`, `graph` matches `graphics`, `classDiagram` matches `classDiagram-v2`, `sequenceDiagram` matches `sequenceDiagramFoo`, `gantt` matches `ganttX`, etc.
- `flowchart-elk` is only selected by the literal header; a normal flowchart asks for ELK through `layout: elk` config, not detection.

## B4. Errors for unknown and pseudo diagram types

- **Unknown type** (no detector matched): Mermaid throws `UnknownDiagramError` with message
  `No diagram type detected matching given configuration for text: ${text}` (after the stripping above).
  Pele returns `PeleError('No diagram type detected for the given text.', 'unsupported-diagram')`.
  A known type that is not registered/implemented in Pele throws
  `PeleError('Diagram type "<type>" is not supported yet.', 'unsupported-diagram')`.
- **Malformed frontmatter / text starting with `---`**: Mermaid's `'---'` pseudo-diagram parser throws:
  ``Diagrams beginning with --- are not valid. If you were trying to use a YAML front-matter, please ensure that you've correctly opened and closed the YAML front-matter with un-indented `---` blocks``.
  (Even leading-indented `---` is matched by the `'---'` detector via `trimStart().startsWith('---')`.)
- **`error` pseudo-diagram**: exact lowercased trimmed text `error` is detected first; it loads the `error` diagram (error display), not an unknown-type error.
- **Invalid directive JSON**: ignored (logged) by `detectDirective`; it does not fail parsing. **Invalid frontmatter YAML**: throws from YAML parsing (Pele wraps it as `Front matter is not valid YAML. ...`, code `syntax`).
- **Invalid participant config** (`@{...}` malformed/missing brace/missing colon): sequence parse/apply throws (specs expect rejection), not silently ignored.
- Mermaid default `maxTextSize` is 50,000 characters (Pele uses `DEFAULT_LIMIT = 50000`, `DEFAULT_OUTPUT_LIMIT = 4_000_000`, `DEFAULT_MAX_EDGES = 5000`; these are Pele's safety limits, not Mermaid syntax). No security-level behavior is relevant to parsing/detection.

## B5. Documentation corpus headers observed (33 docs JSON files)

`corpus/mermaid-12.1.0/docs/` has 33 `*-docs.json` files. Note the task list omitted `treeview`; `treeview-docs.json` exists, so both `treeView` and `info` must be included to reach 33. First non-frontmatter/non-comment header per example:

| Detection kind | Mermaid id                                                   | Docs headers observed                                                                            | Grammar in `corpus/mermaid-12.1.0/grammar/` |
| -------------- | ------------------------------------------------------------ | ------------------------------------------------------------------------------------------------ | ------------------------------------------- |
| flowchart      | `flowchart-v2` (also `flowchart-elk`)                        | `flowchart` (114)                                                                                | `flowchart/flow.jison`                      |
| sequence       | `sequence`                                                   | `sequenceDiagram` (38)                                                                           | `sequence/sequenceDiagram.jison`            |
| class          | `classDiagram`                                               | `classDiagram` (38)                                                                              | `class/classDiagram.jison`                  |
| state          | `stateDiagram`                                               | `stateDiagram-v2` (17), `stateDiagram` (5)                                                       | `state/stateDiagram.jison`                  |
| er             | `er`                                                         | `erDiagram` (25)                                                                                 | `er/erDiagram.jison`                        |
| pie            | `pie`                                                        | `pie` (2)                                                                                        | —                                           |
| gantt          | `gantt`                                                      | `gantt` (11)                                                                                     | `gantt/gantt.jison`                         |
| journey        | `journey`                                                    | `journey` (1)                                                                                    | `journey/journey.jison`                     |
| mindmap        | `mindmap`                                                    | `mindmap` (13)                                                                                   | `mindmap/mindmap.jison`                     |
| quadrantChart  | `quadrantChart`                                              | `quadrantChart` (3)                                                                              | `quadrant/quadrant.jison`                   |
| xychart        | `xychart`                                                    | `xychart` (7), `xychart-beta` (1)                                                                | `xychart/xychart.jison`                     |
| gitGraph       | `gitGraph`                                                   | `gitGraph` (33), `gitGraph:` (2; colon still prefix-matches)                                     | —                                           |
| timeline       | `timeline`                                                   | `timeline` (14)                                                                                  | `timeline/timeline.jison`                   |
| sankey         | `sankey`                                                     | `sankey` (8)                                                                                     | `sankey/sankey.jison`                       |
| requirement    | `requirement`                                                | `requirementDiagram` (9)                                                                         | `requirement/requirementDiagram.jison`      |
| c4             | `c4`                                                         | `C4Context` (2), `C4Container` (1), `C4Component` (1), `C4Dynamic` (1), `C4Deployment` (1)       | `c4/c4Diagram.jison`                        |
| block          | `block`                                                      | `block` (30)                                                                                     | `block/block.jison`                         |
| packet         | `packet`                                                     | `packet` (4)                                                                                     | —                                           |
| radar          | `radar`                                                      | `radar-beta` (3)                                                                                 | —                                           |
| treemap        | `treemap`                                                    | `treemap-beta` (8)                                                                               | —                                           |
| architecture   | `architecture`                                               | `architecture-beta` (6)                                                                          | —                                           |
| kanban         | `kanban`                                                     | `kanban` (3)                                                                                     | `kanban/kanban.jison`                       |
| ishikawa       | `ishikawa`                                                   | `ishikawa-beta` (1)                                                                              | `ishikawa/ishikawa.jison`                   |
| railroad       | `railroad` / `railroadEbnf` / `railroadAbnf` / `railroadPeg` | `railroad-ebnf-beta` (9), `railroad-abnf-beta` (2), `railroad-peg-beta` (2), `railroad-beta` (1) | —                                           |
| swimlane       | `swimlane`                                                   | `swimlane-beta` (13)                                                                             | —                                           |
| usecase        | `usecase`                                                    | `usecase-beta` (24)                                                                              | —                                           |
| venn           | `venn`                                                       | `venn-beta` (8)                                                                                  | `venn/venn.jison`                           |
| wardley        | `wardley`                                                    | `wardley-beta` (19)                                                                              | —                                           |
| cynefin        | `cynefin`                                                    | `cynefin-beta` (3)                                                                               | —                                           |
| eventmodeling  | `eventmodeling`                                              | `eventmodeling` (12)                                                                             | —                                           |
| agentflow      | `agentflow`                                                  | `agentflow-beta` (12)                                                                            | `agentflow/agentflow.jison`                 |
| info           | `info`                                                       | `info` (2); `info showInfo`                                                                      | —                                           |
| treeView       | `treeView`                                                   | `treeView-beta` (13)                                                                             | —                                           |

Totals by docs file: agentflow 12, architecture 6, block 30, c4 6, class 38, cynefin 3, er 25, eventmodeling 12, flowchart 114, gantt 11, git 35, info 2, ishikawa 1, journey 1, kanban 3, mindmap 13, packet 4, pie 2, quadrant 3, radar 3, railroad 14, requirement 9, sankey 8, sequence 38, state 22, swimlane 13, timeline 14, treemap 8, treeview 13, usecase 24, venn 8, wardley 19, xychart 8.

Also note grammar directory presence does not imply detection variant: e.g. state grammar covers both state diagrams; class grammar covers v1/v2; flowchart grammar covers graph/flowchart/flowchart-elk. Some `*-beta` types have hand-written parsers and no Jison grammar in the corpus (c4, packet, radar, treemap, architecture, railroad, swimlane, usecase, wardley, cynefin, eventmodeling, info, git, pie, timeline? timeline has grammar, etc.—see table).

## B6. Proposed Zig preprocess/detect API and result struct

Keep the pipeline split as `preprocess -> detect -> parse -> layout -> render` (design.md), with detection callable on preprocessed text and a convenience `detectType` that does both. Suggested API (caller supplies allocator/arena; all slices borrowed from arena, documented lifetime):

```zig
pub const DiagramKind = enum {
    flowchart, sequence, class, state, er, pie, gantt, journey, mindmap,
    quadrant_chart, xychart, git_graph, timeline, sankey, requirement, c4,
    block, packet, radar, treemap, architecture, kanban, ishikawa, railroad,
    swimlane, usecase, venn, wardley, cynefin, eventmodeling, agentflow,
    info, tree_view,
};

pub const Detected = struct {
    kind: DiagramKind,
    mermaid_id: []const u8,   // e.g. "flowchart-v2", "railroadEbnf", "stateDiagram"
};

pub const DetectResult = union(enum) {
    diagram: Detected,
    error_diagram,            // exact "error" pseudo-type
    malformed_frontmatter,    // text starting with "---" (pseudo-type '---')
    unknown,                  // no detector matched
};

pub const ConfigValue = union(enum) {
    null,
    boolean: bool,
    number: f64,
    string: []const u8,
    array: []ConfigValue,
    object: []ConfigEntry,
};
pub const ConfigEntry = struct { key: []const u8, value: ConfigValue };
pub const Config = struct {
    entries: []ConfigEntry,
    pub fn get(self: Config, path: []const []const u8) ?ConfigValue { ... }
};

pub const PreprocessOptions = struct {
    max_text_chars: usize = 50_000,
    // if false, directives/frontmatter are stripped and only raw metadata is kept
};

pub const Preprocessed = struct {
    text: []const u8,             // normalized, frontmatter/directives stripped, comments removed, trimmed
    with_comments: []const u8,    // same but comment lines kept (for source positions/diagrams that need them)
    title: ?[]const u8,           // frontmatter title
    config: Config,               // frontmatter config merged with directive config (directive wins)
    frontmatter_line_offset: usize,
};

pub const PreprocessError = error{
    InvalidFrontMatter,  // YAML syntax failure or bad frontmatter shape
    SourceTooLong,
    OutOfMemory,
};

pub fn preprocess(arena: Allocator, source: []const u8, opts: PreprocessOptions) PreprocessError!Preprocessed;
pub fn detect(preprocessed_text: []const u8) DetectResult; // detection regexes only
pub fn detectSource(arena: Allocator, source: []const u8) PreprocessError!DetectResult; // preprocess + detect
pub fn parseSequence(arena: Allocator, pre: *const Preprocessed, opts: ParseOptions) ParseError!SequenceModel;
pub fn render(arena: Allocator, source: []const u8, opts: RenderOptions) ![]const u8; // errors: UnknownDiagram, UnsupportedDiagram, SyntaxError, LimitExceeded
```

Result/representation choices for directives and frontmatter:

- **Stripped from `text`, parsed into `title`/`config`.** Do not pass directives/frontmatter to the sequence parser. `with_comments` preserves comments for diagnostics; `frontmatter_line_offset` maps parser offsets back to source.
- **Frontmatter:** parse YAML subset for `title`, `config`, `displayMode` only; merge `config` deeply; map `displayMode` to `config.gantt.displayMode`; drop/ignore unknown keys. Invalid YAML is `error.InvalidFrontMatter` with a diagnostic. (If implementing a minimal YAML reader, support maps, lists, scalars, quotes, and JSON-compatible values; fall back to error on malformed.)
- **Directives:** parse `init`/`initialize` JSON (after quote normalization if needed), ignore invalid JSON (matching Mermaid), deep-merge in order, remap a top-level `config` key to the detected diagram's config section (requires running detection before finalizing the config, or return a raw init object and resolve it after `detect`). `%%{wrap}%%` sets `config.wrap = true`. All other directive forms are removed/ignored. Unknown config keys can be retained or dropped; Mermaid sanitizes them, so dropping unknown keys is safe. Represent recognized config as either the generic `Config` tree above or a typed `SequenceConfig` resolved by the sequence parser/layout; keep the generic tree if multiple diagram types share `theme`, `fontFamily`, `fontSize`, `wrap`, `look` etc.
- **Minimum scaffold option:** until config is needed, `preprocess` may still fully strip frontmatter/directives/comments and return only `{text, with_comments, title, frontmatter_line_offset}` with `config` empty/ignored; when sequence layout lands, add parsing of `theme`, `look`, `fontSize`, `fontFamily`, and the `sequence` section keys. If choosing to ignore directives, record that as a divergence from Mermaid in `docs/slop/` because specs/tests (`init directive` cases, theme/font/dark/wrap) expect directive config to affect rendering.
- **Entities:** run `encodeEntities` after preprocess and before parsing (or decode to ordinary UTF-8 early and protect `#`/`;` from the parser via a separate lexer path). Keep a helper `decodeEntities` for labels/XML output. Do not decode `<br>` markup.
- **Detection API errors:** `detect` returns a tagged result; `render` maps `unknown` to an `UnknownDiagram` error with the Mermaid-compatible message and context, `malformed_frontmatter` to the `---` message, and detected-but-unimplemented to `UnsupportedDiagram`. The `error` pseudo-type should be handled explicitly (Mermaid renders an error diagram; for a library, either return a dedicated error or render nothing).
- **Case/BOM/CRLF handling belongs in `preprocess`:** normalize `\r\n?` to `\n`, strip a leading UTF-8 BOM (recommended; effectively Mermaid-compatible because JS whitespace includes U+FEFF), normalize HTML attribute quotes, then run the byte/line scanners for frontmatter/directives/comments. Detection regexes then operate on LF-normalized ASCII-dominated text but must remain Unicode/byte-slice safe for labels.

## B7. Preprocess/detect pitfalls summary

1. Mermaid's c4 detector regex has ungrouped alternation (matches `C4Container` anywhere); Pele tightened it. Decide whether fidelity to Mermaid's detector (including this quirk) or Pele's fix is the target; record either way.
2. `detectType` strips directives/comments/frontmatter before matching; don't run the detector on raw text unless you replicate that. `cleanupText` (CRLF/HTML quotes) is preprocessing, not detection.
3. Frontmatter requires a closing fence with matching indent and a trailing newline. Leading horizontal indent is allowed before `---`; leading newlines are not. Invalid YAML errors; malformed block falls to the `---` pseudo-type and its specific message.
4. Directive JSON is tolerant of single quotes (global `'`→`"` replacement in detectDirective), invalid JSON is ignored, `config` top-level is remapped to the detected diagram key, and `wrap` is a separate boolean directive. Directive removal is a global regex replace, so it can strip text that looks like a directive mid-line.
5. Comment cleanup only removes `%%` lines with at least one non-newline character after `%%` and not followed by `{`; it does not remove trailing comments. Diagram lexers (e.g. sequence) have their own trailing `%%`/`#` handling.
6. Entity encoding must precede lexing for `#`/`;` safety; entity decode belongs at render/label time. `#name;` unknown names left as-is.
7. Detection is case-sensitive except `/i` on `ishikawa`, `railroad-*`, `wardley`; `c4` requires uppercase C4 prefixes. Prefix matches have no word boundary in most types.
8. `info` is a prefix match and can shadow text beginning `information...`; `flowchart`/`graph` match `graphics`; `gitGraph` matches `gitGraph:` (docs corpus contains this).
9. Unknown-type diagnostic is produced only after comment/directive/frontmatter stripping; include the stripped text in the diagnostic the way Mermaid does if compatibility matters.
10. Do not copy Pele's limits/security sanitization as syntax; document maxTextSize/size limits separately. No randomness/global state in detection/config.

---

# Acceptance

- Output written to the authoritative path for this run; no repo files were modified.
- All corpus reads were read-only; commands were reconnaissance (ls/grep/sed/python) plus curl of upstream reference files at pinned commits into a scratch directory (not kept in the repo).
