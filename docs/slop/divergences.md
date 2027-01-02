# Divergences from Mermaid

What this renderer does differently from `mermaid@12.1.0` (commit
`21f72f07ea22c0af48a3149c550654e80d8e40cb`), by shared pipeline and by
diagram type. The syntax authority is the pinned Jison grammar and parser
specs in `corpus/mermaid-12.1.0/`; the 78 mermaid.js renders in
`corpus/official/` are comparison references, not golden bytes. Three of the
78 captures are Mermaid error pages (`pie_basic`, `radar_basic`,
`treemap_basic`), so the visual suite compares the other 75.

Coverage: all 522 docs examples in `corpus/mermaid-12.1.0/docs/` preprocess,
detect as their file's kind, and render deterministic valid SVG in
`tests/corpus.zig` (522/522; 33 types). Parser spec skips ported from Pele are
recorded per type in `corpus/mermaid-12.1.0/specs/*/SKIPPED.md`.

## Shared pipeline

- **Frontmatter config is stripped before layout; the title is drawn above.**
  `preprocess.run` parses YAML frontmatter into `text` and extracts `title`,
  `frontmatter_line_offset`, and the flags `wrap`, `htmlLabels`,
  `showSequenceNumbers`, and `mirrorActors`. `renderTo` passes only
  `pre.text` to the diagram modules but renders `title` visibly above the
  diagram as SVG text and widens or grows the view box to fit it (and sets
  `<title>` when the diagram has no accessibility title). Every diagram
  therefore ignores frontmatter config, theme variables, and directives and
  uses the default `Options.theme` palette (a `theme.Theme` value struct, no
  CSS-variable theming). The extracted flags still stop at `renderTo`; body
  `title` statements render normally. Git example 14 still depends on
  frontmatter `mainBranchName: MetroLine1` and renders through git's
  undeclared-branch fallback.
- **Directives and comments.** `preprocess.run` removes global directives,
  rewrites attribute quoting, normalizes BOM/CRLF/CR, and removes full-line
  `%%` comments from `text`; `with_comments` keeps them. An unclosed `%%{` is
  left in place rather than consuming to EOF. Comment removal is line-based,
  so blank lines before a mid-file comment remain in `with_comments`. Clean
  input takes a zero-allocation fast path.
- **YAML subset.** Frontmatter parsing handles block mappings, simple flow
  mappings/lists, quoted scalars, comments, and skips block scalars; unknown
  keys are ignored. Malformed quotes, bad indentation, missing colons, and
  unclosed flow collections return `error.InvalidFrontMatter`.
- **Text and labels.** Labels are plain SVG `<text>` elements, not Mermaid's
  HTML labels or `foreignObject`. Label text is stored as written and
  XML-escaped at write time; there is no DOMPurify. Markdown handling is
  per-diagram (each type below states what it strips or preserves).
- **No interactivity.** SVG links (`<a>`), `click` callbacks, tooltips,
  `<title>` tooltips, and animation metadata are not emitted. `accTitle` and
  `accDescr`, where supported, become the scene's `<title>`/`<desc>`.
- **Layout and theme.** Layouts are this project's own deterministic geometry
  with Mermaid's default palette; structure and labels match, pixels do not.
  Arrowheads are explicit paths/shapes, not `<marker>` IDs; the SVG writer
  emits no `<style>` block and no CSS classes. No randomness, global counters,
  or hash-map iteration order reaches output.
- **Text metrics.** `text.TextMeasurer` defaults to Pele's Arial regular/bold
  advance tables for ASCII 32..126, mono 600, sub/sup scaled by 1.2,
  zero-width and wide ranges per Pele, uncoded fallback 580, astral 1000, and
  DEL 127 as 580. Mermaid's default font is Trebuchet MS, so widths and
  wrapping differ from mermaid.js. Callers can supply exact metrics through
  `Options.measurer.measureFn`; output bytes then follow that measurer. No
  font files, system font lookup, shaping, or kerning.
- **Numbers and geometry.** `svg.write` formats numbers with at most three
  decimals, never `-0`, and returns `error.InvalidGeometry` for NaN or Inf.
  The root group uses a fixed `font-size="16"`; `scene.Text` carries its own
  size, but `Scene` has no per-item font family or rotation.
- **Limits and errors.** Defaults in `options.zig`:
  `max_source_bytes = 50_000`, `max_output_bytes = 4_000_000`,
  `max_edges = 5_000`; callers can raise them through `Options.limits`.
  `renderTo` returns `error.SourceTooLong`, `error.OutputTooLong`,
  `error.UnknownDiagram`, `error.ErrorDiagram`, and
  `error.MalformedFrontMatter`; diagram modules add named errors such as
  `InvalidSyntax`, `EdgeLimitExceeded`, `NegativeValue`, `InvalidPoint`,
  `InvalidScore`, `MissingAxis`, `MissingEffect`, `TooManyBits`,
  `TooManyStages`, `TooManyEdges`, `DuplicateFrameId`, and `ExcludeLimit`.
- **Detection differences.** `detect` uses Pele's grouped prefix rule for the
  five C4 headers instead of Mermaid's ungrouped regex (later C4 variants
  match anywhere). The literal header `architecture` is accepted alongside
  `architecture-beta`. Detection trims ASCII whitespace and a leading UTF-8
  BOM (JS `\s` covers more).
- **Non-ASCII.** Flowchart and sankey accept any valid UTF-8 sequence where
  Mermaid's lexer allows only specific ranges.

## Diagram types

### flowchart

- Per-subgraph `direction` is parsed and stored, but layout orients cluster
  members with the top-level direction (docs examples 99 and 100).
- Fallback shapes, keeping the label: `brace`, `brace_r`, `braces`, `bolt`,
  `person`, `fork`, and `console` draw as rectangles; `image_square` and
  `icon*` draw without loading any image or icon. Simplified geometry:
  `cloud` is an ellipse, `bang` a circle, `hourglass` a wide-waist pinched
  hexagon so the label fits, and `collapsed_group` a rounded rect.
- `click` links, callbacks, and tooltips are parsed into the model and not
  emitted; `click` does not auto-add Mermaid's `clickable` class. `linkStyle`
  colors, widths, and dashes apply. `accTitle`/`accDescr` map to the scene
  title/desc.
- Edge curves use `edge.curve`, then `linkStyle ... interpolate`, then
  `default ... interpolate`: `linear` is straight, `step`, `stepBefore`, and
  `stepAfter` are orthogonal polylines, and every other name (including
  `basis` and `cardinal`) is a Catmull-Rom cubic. Edge labels use a
  perpendicular offset and `theme.label_background` plate instead of on-line
  HTML label boxes.
- Markdown labels strip outer backticks and `**` markers; other emphasis is
  kept literally. A literal `\n` stays literal, matching the official render.
- Cluster separation is a bounded deterministic pass over sibling cluster
  bounds and plain nodes sharing a cross band; edges can still weave through
  dense interleaved clusters.
- Parser: mismatched start/end arrow types or strokes return
  `error.SyntaxError` instead of upstream's `INVALID` type/stroke; `style` on
  a missing node creates it silently (Mermaid logs a warning); bare `subgraph`
  errors cleanly instead of crashing; top-level `BR` maps to `LR` (Mermaid
  leaves it unmapped); `@{}` metadata is a YAML-ish subset with no
  anchors/escapes; the edge cap returns `error.EdgeLimitExceeded` on edge
  5,001.

### sequence

- `link`, `links`, `properties`, and `details` statements are parsed and
  ignored by layout (no geometry or tooltips).
- Participant `type` variants keep the 150x65 rounded actor box and draw a
  small kind glyph in the top band above the label, rather than a standalone
  figure without a box.
- A created actor box sits just below its creation message line and the
  lifeline starts at the box bottom; the creation arrow ends at the column x,
  not horizontally shortened to the box edge.
- Box groups are one tall rounded rect spanning the top through bottom actor
  rows with the title at top-left. Explicit box colors are opaque;
  `transparent` or unparseable colors fall back to `theme.actor_bkg`. `rect`
  frames use the parsed color at alpha 0.35 (fallback `theme.alt_background`)
  with no tab, title, or stroke.
- No runtime config in `Options`: labels are always centered, bottom actors
  always mirrored, self-loops orthogonal, global wrap off. Per-item
  `wrap:`/`nowrap:` is honored (250 px for messages, notes, frames, and box
  titles; `actor_width - 32` for actor labels). The preprocess flags `wrap`,
  `showSequenceNumbers`, `mirrorActors`, and `htmlLabels` do not reach this
  module.
- Label sizes: frame kind 14 px bold, frame label 16 px, message/note/actor
  label 16 px, number badge 12 px white on a `line_color` pill. Frame border
  dash `{2,2}` at width 1.5; divider and message dotted `{3,3}`. The label
  background plate is drawn only when a message label spans an intervening
  lifeline.
- View boxes can have negative origin (e.g. `-50 -10`) from the 50/10
  margins; every item stays inside.
- Parser: pending create/destroy at EOF and overlapping create/destroy
  declarations are syntax errors (Mermaid validates only when the next
  message arrives); `activate`/`deactivate`/`destroy` on an unseen actor
  interns an implicit participant, which can reorder actors; unknown
  participant config `type` collapses to `.participant`; single-line
  `accTitle:`/`accDescr:` consume the rest of the line including `;` and `#`;
  duplicate declarations keep the existing kind, box, links, and properties;
  `%%` inside label text is preserved; raw `rect #color` is treated as a
  comment with empty color; `link` without `@` stores the whole text as
  label and an empty URL; unclosed `accDescr {` consumes to EOF; nested JSON
  values in `links`/`properties` are stored as raw spans with lenient
  validation. Entity codes (`#quot;`, `#9829;`, `#infin;`, `&#NNN;`,
  `&#xHH;`, and named entities) are decoded; unknown ones stay as written.

### pie

- Full pie only: frontmatter `pie` config (`donutHole`, `textPosition`,
  `highlightSlice`) is stripped and ignored, so docs example 2
  (`donutHole: 0.2`) renders as a full pie.
- Inside percentages use integer rounding and render for every nonzero slice,
  as in Mermaid; thin wedges can overlap near the edge. `showData` legend rows
  read `Label [value]`; without it only labels are shown.
- Duplicate labels are kept as separate slices rather than merged. Strict
  numeric parsing returns `error.NegativeValue` for negative values,
  `error.ZeroTotal` for a zero total, and `error.NoSlices` for an empty
  chart.

### class

- Frontmatter config is ignored: namespaces are always hierarchical (no
  `hierarchicalNamespaces: false` compact mode) and `hideEmptyMembersBox` is
  ignored.
- Attached notes sit in a right-side column with dashed connectors; floating
  notes go below the content. `<br>` variants split labels into line items.
- Dotted links use dash `[4,4]`.
- Annotations display with guillemets (`«interface»`, `«abstract»`) while the
  model keeps `<<...>>`; method return types written without a colon after
  the parameter list display as `+area() : double`.
- Styles apply `fill`/`background`, `stroke`/`border`, `stroke-width`/
  `border-width`, `stroke-dasharray`, `color`, `font-weight`, and
  `font-style`; other CSS properties are ignored.

### state

- Concurrent regions (`--`) stack vertically with a dashed divider
  regardless of direction.
- Composite titles and boxes use the theme palette; `choice`, `fork`, and
  `join` ids are not drawn (matching Mermaid's glyph rendering).
- Dotted links use dash `[5,5]`.
- Styles apply the same subset as class; other CSS is ignored. Frontmatter
  config is ignored.

### er

- Nested subgraph directions are ignored; the root direction drives the one
  layered layout.
- A subgraph id used as a relationship endpoint renders as an entity box in
  addition to its group boundary box; Mermaid attaches the relation to the
  cluster, while this flat-graph path keeps one engine call.
- Attribute comments render as a visible column, not tooltips. Dotted links
  use dash `[4,4]`. Styles apply the class subset; frontmatter config is
  ignored.

### usecase

- Markdown labels render as plain text with `*` and backticks stripped;
  literal labels keep their markup. Entity codes (`#40;`, `#quot;`, and
  friends) are decoded.
- Actor icon types draw generic stick-figure or icon-frame variants; there is
  no icon registry.
- Styles apply `fill`, `stroke`, `stroke-width`, `color`, `font-weight`, and
  `stroke-dasharray`; other CSS is ignored. Animation metadata is parsed but
  the output is static.
- Boundary boxes are computed from member bounds. Overlapping boundary pairs
  get up to four deterministic spacing retries, then are accepted as-is;
  empty boundaries sit to the right of the graph. Many boundaries can exhaust
  the retries and leave overlap.
- Notes are laid out as graph nodes with dotted connectors. JSON table nodes
  are flattened in source order. Frontmatter config, theme, and look are
  ignored.

### requirement

- Relations render as dashed edges with a target arrowhead for every relation
  type, including `contains` (Mermaid uses a circled plus). Labels use
  `<<satisfies>>` and `<<traces>>` as in Mermaid.
- Requirement kind lines render as `<<Requirement>>`,
  `<<Functional Requirement>>`, or `<<Element>>`; fields are single-line rows
  (`ID: 1`, `Text: ...`, `Risk: High`, `Verification: Test`, `Type: ...`,
  `Doc Ref: ...`).
- Unknown relation endpoints are skipped; unknown style, class, and metadata
  targets are ignored. Styles apply `fill`, `stroke`, `stroke-width`,
  `color`, `font-weight`, and `stroke-dasharray`; other CSS is ignored.
  Frontmatter config and theme are ignored.

### c4

- Layout is a deterministic hierarchical grid (shapes in rows of
  `c4ShapeInRow`, child boundaries in rows of `c4BoundaryInRow`), not
  Mermaid's exact spatial layout. `UpdateLayoutConfig` values are clamped to
  32; `direction` lines are ignored.
- Relations are solid strokes: `BiRel` has arrows at both ends, `Rel_Back`
  points at the source, and directional `Rel_U/D/L/R` parse but route like
  ordinary arrows. Relation-to-boundary endpoints resolve and route.
- `UpdateElementStyle` honors `$bgColor`, `$fontColor`, and `$borderColor`
  (named CSS colors plus `#rgb`/`#rrggbb`); `$shape`, `$shadowing`, `$sprite`,
  and `$link` are ignored. `UpdateRelStyle` honors line and text colors and
  applies clamped +/-40 px offsets to the label position only, not the route.
- `<br>`/`<br/>` and simple `<b>`, `<i>`, `<strong>`, `<em>` are decoded or
  stripped; other markup stays literal and XML-escaped. Descriptions wrap and
  boxes grow. Deployment node positional slot 3 is treated as the type per
  the Mermaid grammar. Unknown function calls are ignored; malformed lines and
  unclosed boundaries return clean errors.

### architecture

- Placement is a self-contained deterministic grid driven by edge port sides
  and `align row`/`column` hints; it does not use `src/layout/graph.zig`.
- The `{group}` edge suffix parses and validates (including rejecting
  same-parent traversal), but routes do not specially wrap group boundaries.
- Icons render as heuristic glyphs (cloud/lambda, database/aurora,
  disk/s3/glacier, server/ec2, internet/gateway, generic chip); no external
  icon packs are loaded.
- Edge labels are single-line with a background patch. The
  `service id "iconText"` form is not supported (not used by docs or specs);
  bare `architecture` is accepted for detect; exact reserved ids are rejected
  and a parent must be an earlier group.

### block

- Composites always use the theme secondary palette (`#ffffde` / `#aaaa33`);
  `blockColorIndex.spec.ts` per-palette CSS slots are not emitted.
- Styles accept `fill`, `stroke`, `stroke-width`, `color`, and
  `stroke-dasharray` with `#rgb`/`#rrggbb`/`none`; named colors, `rgb()`, font
  size/weight, and other properties are ignored. Docs example 28 (malformed
  `fill#969` in Mermaid too) is accepted and ignored.
- `:::` classes, `linkStyle`, `interpolate`, `default`, `accTitle`, and
  `accDescr` are not part of the block grammar and are not read.
- Spans wider than the remaining row columns clamp to the row (Pele's
  behavior) instead of overflowing, with no warning sink.
- Edge routing is orthogonal with overlap-aware straight runs and a leaf
  obstacle check; there is no full obstacle avoidance, parallel-edge
  spreading, or stacked edge labels. Self-loops use a cubic arc. Composite
  titles appear only when an explicit label is given.

### packet

- Frontmatter `packet` config (`bitsPerRow`, `bitOrder`, `showBits`) and
  theme variables are ignored (the frontmatter title is drawn above the diagram): rows are always 32 bits, ascending, with
  absolute bit numbers, byte tint and divider ticks, and adaptive label
  shrink/ellipsis. Docs example 3 (`bitsPerRow: 16`, `bitOrder: descending`)
  renders as 32-bit ascending, and `showBits: false` is not honored.
- Hard cap is 4096 bits / 128 rows (`error.TooManyBits`); fields spanning
  rows repeat their label on each row piece.

### radar

- Curves render as straight closed polygons; `curveTension` and Catmull-Rom
  smoothing are not implemented.
- Frontmatter config and theme (`axisScaleFactor`, `axisLabelFactor`,
  width/height/margins, `curveOpacity`, `cScale`/`themeVariables`) are
  ignored; geometry is fixed and the series palette is a fixed 8 colors.
  Diagram `title` lines and frontmatter `title:` render.
- `ticks 0` or negative still draws one outer ring; fractional ticks round
  up; curves whose value count differs from the axis count stay in the legend
  but omit the polygon and markers; unknown named axis entries are ignored;
  no axis returns `error.MissingAxis`.
- Numbers accept an optional negative sign and leading zeros and reject
  scientific notation; overflow or non-finite values return
  `error.InvalidNumber` instead of clamping.
- Dense axis labels have no collision avoidance and can overlap.

### quadrant

- Frontmatter `chartWidth`, `chartHeight`, and `themeVariables` are ignored.
  Defaults: 360 px plot side; fills derived from theme
  `primary_color`, `secondary_color`, `tertiary`, and `activation_bkg`.
- Point coordinates accept general decimals in 0..1 (`1.0`, `.5`, `+0.5`)
  where Mermaid's lexer accepts only `1`, `0`, and `0.<digits>`; values
  outside 0..1 return `error.InvalidPoint`. Hex colors accept 3 or 6 digits
  with an optional `#`.
- Label placement is O(n^2) in point count (about 72 us at 100 points in
  ReleaseFast) with collision nudging.
- Neither quadrant nor xychart supports `;` as a statement separator;
  parsing is line-oriented.

### xychart

- Frontmatter `width`, `height`, `showDataLabel`,
  `showDataLabelOutsideBar`, and `plotColorPalette` are ignored. Defaults:
  500x300 plot and the Tableau-10 `xyChart` palette.
- Unquoted multi-word titles and categories keep their spaces where Mermaid's
  lexer drops unquoted whitespace; quoted inner spaces are preserved to match
  the spec tests.
- Category labels are thinned deterministically when they would overlap (all
  docs examples keep every label). `showDataLabel` values are not rendered.
  Bar point labels are parsed and not drawn (matching Mermaid); line point
  labels are drawn.
- An unset axis with multiple series derives its default numeric range from
  the longest series, and auto ranges follow the data minimum without forcing
  zero for bars. Axis ticks use d3's 10-tick step ladder. Reversed
  `y-axis min --> max` ranges are swapped for finite layout. Values outside an
  explicit y range clamp to the plot edge instead of segment clipping.
- Axis titles are horizontal (`scene` has no text rotation). No `;` statement
  separator.

### sankey

- Frontmatter `sankey` config is ignored (`showValues`, `nodeWidth`,
  `nodePadding`, `nodeColors`, `labelStyle`, `prefix`/`suffix`, `linkColor`,
  `nodeAlignment`, width/height). Defaults follow Mermaid: 600x400,
  `nodeWidth` 10, `nodePadding` 12, `showValues: true`, d3 category10
  palette, so docs examples show values even where they set
  `showValues: false`.
- Link bands use the solid source-node color at opacity 0.4 (no gradients;
  `scene` has no gradient paint) and carry no `<title>` tooltips. Node totals
  appear in labels.
- Cycles and self-loops render through a deterministic lowest-index
  forced-node fallback (back edges flow right to left) instead of erroring
  like d3-sankey/Mermaid.
- Values parse strictly with Zig `parseFloat`: negative, non-finite, empty,
  and JS prefix forms such as `50%` or `2e1 kWh` fail; zero is accepted and
  renders at minimum height. UTF-8 fields are accepted beyond ASCII
  `TEXTDATA`.
- Body `title`, `accTitle:`, and `accDescr:` lines are read as metadata
  (upstream's grammar has none; a line containing a comma is always a CSV
  row; `accDescr { ... }` block form is unsupported).
- Labels use center-facing placement with crowding font shrink; there is no
  full collision avoidance, so dense diagrams can show label/band overlap.

### git

- Default direction is `LR` (matches `gitGraph.spec.ts`); `gitGraph LR/TB/BT`
  without a colon is tolerated.
- `checkout` or `switch` to an undeclared branch creates it at the current
  head instead of erroring. Docs example 14 needs `mainBranchName:
  MetroLine1` from frontmatter, which `preprocess` strips, so this keeps the
  example renderable; the spec error message is not reproduced.
- Frontmatter config keys are read only when raw text is passed directly to
  `git.parse`. Through `render` they are stripped, so defaults apply; the
  frontmatter title is drawn above by `renderTo`. `themeVariables` (`git0..git7`,
  label colors) are ignored; the default git palette is used.
- `rotateCommitLabel` is parsed and ignored; labels stay horizontal (`scene`
  has no rotation; docs examples 11 and 12 still render).
- Duplicate commit ids are kept as separate commits and rendered; id lookup
  maps to the newest one (Mermaid warns and replaces in its map). Docs
  example 14 repeats `Boston`.
- Default commit ids are deterministic decimal strings (`0`, `1`, ...), not
  Mermaid's random `<seq>-<7 hex>` ids; the visual suite skips Mermaid's
  generated commit labels. Unnamed merge and cherry-pick commits display their
  generated numeric ids; Mermaid and Pele hide those labels.
- Commit `message` is stored in the model and not rendered (Mermaid uses it
  only as a tooltip). `showBranches: false` hides lane lines and branch pills
  only when raw config is present; the pipeline always shows them.

### gantt

- Missing date/time fields default to `1970-01-01 00:00:00 UTC` and unknown
  `after`/`until` ids fall back to the Unix epoch instead of wall-clock today,
  for determinism. UTC only: no local timezone or DST.
- `todayMarker` is parsed and never drawn (it needs the wall clock).
  `displayMode: compact` frontmatter and `topAxis` are ignored: one task per
  row, axis always at the top.
- `<br>` variants in task and section names collapse to a space (single-line
  labels).
- Fixed end dates in any date format are treated as manual ends and are not
  shifted by `excludes`; Mermaid detects only `YYYY-MM-DD`.
- Invalid calendar dates are rejected instead of JS date roll-over.
  Durations and epoch timestamps are bounded (about 10k years and
  +/-4e14 ms).
- The scheduler allows 200,000 day checks for exclusions per task and
  1,000,000 across all tasks and dependency passes.
  With `excludes 1970-01-02,1970-01-03`, 200 copies of `Task :1970-01-01,4998d`
  use all 1,000,000 checks. One more `1d` task returns `error.ExcludeLimit`.
  Layout scans at most 2,000 days separately for the shaded bands.
- Tick intervals producing more than 30 ticks fall back to auto ticks;
  unsupported intervals such as `1decade` are ignored. Auto ticks follow d3's
  `ticks(10)` time ladder with UTC boundaries, and every label is drawn even
  when dense labels touch. `click` is ignored.
- The palette approximates Mermaid's gantt defaults; `active` is a translucent
  primary fill with a 2 px border.

### timeline

- Frontmatter config and theme are ignored; theme comes from `Options`, so
  config-only docs examples produce identical bytes.
- `<br>`/`<br/>`/`<br />` become separate `<text>` lines; other HTML and
  markdown stay literal and XML-escaped.
- Periods before the first `section` render with a neutral color; the reference
  does not draw them.
- Series colors derive from theme primary/secondary/tertiary plus fixed
  Mermaid pastels, because `Theme` has no `cScale*` fields.
- `TD` uses a row layout with a vertical spine. Event and section trailing
  whitespace is trimmed. Word wrapping re-measures line prefixes for candidate
  words, which is not strictly linear on very long paragraphs.

### journey

- Scores render as five colored dots filled up to the clamped 1..5 score,
  not face icons or a vertical scale.
- Sections render as bands over consecutive same-section runs.
- Actors are joined into one text string (`Alice, Bob`) inside each card;
  there is no legend.
- `<br>` in section titles stays literal. `#` starts a comment (as in
  `journey.jison`), so actor names containing `#` truncate; `;` returns
  `error.InvalidSyntax`; non-numeric scores return `error.InvalidScore`.

### mindmap

- Layout is a left-to-right horizontal tree, not Mermaid's radial,
  tidy-tree, or both-sides layout.
- Shapes use scene primitives: rect and rounded rect, ellipse for circle and
  cloud, a 6-point path hexagon, and a 12-point star path for bang. Default
  leaves are plain text and the default root/internal node is a pill.
- `::icon(...)` and `:::class` are parsed and stored but not drawn or styled.
- Backtick markdown labels keep source `**`/`*` literally; there is no
  emphasis styling or width wrapping. `<br/>` and newlines split lines.
- Mismatched shape delimiter pairs that Mermaid accepts (for example
  `((text)`) are rejected as syntax errors.
- Branch colors use a fixed 8-color categorical palette (no `cScale` fields
  in `Theme`); root uses theme primary/border. Multiple roots return an
  error.

### treeview

- Default file and folder markers are always drawn as simple rounded or
  outlined rectangles. `icon(name)` renders a generic ellipse placeholder;
  `icon(none)` and `icon()` hide the marker. `showIcons` frontmatter is
  ignored.
- Only `:::highlight` is styled (a pale row background); other classes are
  stored and unstyled. Descriptions render muted in a shared right-hand
  column; `scene` has no italic. A missing description leaves the column
  empty.
- Frontmatter treeView config (`rowIndent`, `lineThickness`,
  `themeVariables.treeView`) is ignored.
- Metadata is accepted only before the first row; `accDescr { ... }` block
  form is unsupported (single-line colon only). Syntax errors are plain
  `error.InvalidSyntax` without Pele's line remapping.

### kanban

- Frontmatter `ticketBaseUrl` is ignored; tickets render as plain
  `Ticket: ...` text with no links.
- `:::` CSS classes and `shape` are parsed and validated but not drawn;
  `::icon(name)` and metadata `icon` render as `Icon: name` text rather than
  glyphs. Priority renders as a colored accent strip plus `Priority: ...`.
- Long labels wrap. There is no body `title` syntax (matching
  `kanban.jison`).

### cynefin

- Layout is a deterministic 2x2 grid with a rounded dashed center confusion
  box, not Mermaid's seeded wavy boundaries. All five zones draw even when
  undeclared (empty).
- Items are wrapping cards; transitions are straight arrows trimmed to block
  edges with labeled white boxes. Diagonal edges may pass under the confusion
  box, and repeated transitions between the same pair can overlap.
- `cynefin-beta:` with a colon is accepted; items and transition labels must
  be quoted; a later block for a domain replaces an earlier one; self-loops
  are dropped.

### eventmodeling

- Grid layout: columns sort by numeric frame id, rows are UI, Processor,
  Command, Read Model, and Event, and unused rows are omitted. The reference
  uses a lane-band layout.
- `note`, `gwt`, and `entity` statements return `error.InvalidSyntax`.
  `accDescr:` block form is unsupported (single-line only).
- Duplicate frame ids return `error.DuplicateFrameId` without the JS
  message's line number; unknown entity kinds are rejected instead of
  defaulting to event.
- Data lines use the inherited label font (`Scene` has no per-item font
  family). Namespaces are not separate rows, and cards show the qualified
  name. `->>` resolves only to earlier frames, matching the reference model.

### agentflow

- `@{ ... }` metadata is a flat key/value reader (quoted or bare scalars):
  nested YAML mappings/sequences, anchors, aliases, and block scalars are not
  parsed (a nested key is read as its own flat entry; prototype-shaped keys
  are stripped).
- Element mappings and source positions (`getElementMappings`,
  `getElementAtPosition`) are not modelled; diagnostics carry the statement's
  start line.
- `direction` statements inside a flow are accepted, but the whole diagram
  uses the header direction. `linkStyle interpolate` curves are stored, but
  routes are polylines.
- Flow cluster boxes wrap member boxes instead of participating in compound
  ranking; sibling clusters are kept disjoint with extra spacing.
- Removed v0.7 shapes report `SHAPE_REMOVED` errors; other valid Mermaid
  shapes report `SHAPE_UNSUPPORTED` warnings and fall back to `roundedRect`.
  `view: collapsed` hides descendants, draws the flow as a `collapsedGroup`
  node, redirects crossing edges, and drops internal edges.

### swimlane

- Lanes are positioned by the layered layout around their members rather than
  as full-height parallel columns; sibling lanes do not overlap, but their
  boxes follow the members' rank span.
- All lanes share the cluster paint (`Theme.secondary_color` /
  `Theme.secondary_border`) unless a `classDef` or `style` names the lane.
- A `direction` inside a lane is ignored at render time; the top-level
  direction orients every lane, matching the shared flowchart layout. Nodes
  outside every lane are laid out without a lane frame.

### railroad

- Frontmatter config and theme variables are ignored; `Options.theme` and
  `Options.measurer` drive output.
- HTML entity codes such as `#35;` in terminals stay literal; terminal
  values are XML-escaped at write time. Control characters in terminals
  display escaped (`\n`, `\r`, `\t`) and all-space terminals display `␣`.
- Wide rules do not fold; the view box grows horizontally instead of
  wrapping rows.
- Diagram keyword matching is case-insensitive (matching Mermaid detectors);
  `title`, `accTitle`, and `accDescr` are case-sensitive. Title/accessibility
  lines use Mermaid/Pele precedence, so `title` followed by whitespace before
  the first rule is a title statement even if written `title = ...`.
- ABNF `;` terminates a rule only immediately before newline, CR, or EOF;
  otherwise it starts a comment (Mermaid/Pele token precedence). ABNF bounded
  repeats with `max < min` return `error.InvalidSyntax`; unterminated block or
  ISO comments and directives return `error.InvalidSyntax`.
- Direct `parse` does not strip YAML frontmatter; `preprocess` does (docs
  examples here have none).

### venn

- Circle fills and strokes use a fixed 8-color series palette rather than
  Mermaid's `venn1..venn8` theme variables; theme background, font, text, and
  padding are honored. Pele also uses its own series palette.
- `style` supports `fill`, `color`, `stroke`, `stroke-width`,
  `fill-opacity`, and `font-weight`; other CSS is ignored.
- Multi-set `fill` renders a rounded backdrop behind the region label instead
  of clipping the exact intersection path.
- More than 3 sets use a ring (4-8) or grid (>8) approximation; regions
  whose circles do not overlap place labels at the member centroid.

### treemap

- Frontmatter config `valueFormat`, `diagramPadding`, `nodeWidth`,
  `nodeHeight`, `showValues`, and `padding` is ignored. The canvas is fixed
  at 640x400 with theme padding and default thousands-grouped decimal
  formatting.
- Labels that do not fit inside a rectangle (and unheaded sections) move to a
  side legend instead of truncating; section totals appear in headers where
  space permits.
- `accDescr` block form is unsupported (single-line only). `classDef` supports
  `fill`, `stroke`, `stroke-width`, `color`, and `fill-opacity`; unknown CSS
  colors and properties are ignored.
- Sibling rows sort by leaf sum descending with the node index as tie-break.

### wardley

- No syntax features are skipped; all 19 docs examples parse and render.
  Layout is this project's own: nodes are boxes; `->`, `-->`, and `>` draw a
  dependency arrowhead; `+>` and `+<>` use thick purple arrows; `+<` uses a
  dark-red backward arrow; `-.->` is dashed. Forces are labeled banner
  arrows.
- `label [dx, dy]` shifts the node box (shape and text), not only the text
  around a separate marker.
- Default stages are `Genesis`, `Custom Built`, `Product`, and `Commodity`.
  Custom stage boundaries are used only when every stage has a strictly
  increasing boundary in 0..1; otherwise the bands are equal.
- Strategy decorators style box fill, stroke, and dash rather than changing
  node shape; inertia is a vertical bar beside the box.
- Frontmatter `title` and config such as `showGrid` are not read (gridlines
  are always drawn). `accTitle`/`accDescr` go to `scene.title`/`scene.desc`,
  not visible text.
- Node overlap resolution is a bounded simple push (up to 24 attempts per
  node); notes shift right away from nodes and notes. Extremely dense maps
  can still leave overlaps or grow the view box.
- Limits: `error.TooManyStages` above 32 evolution stages and
  `error.TooManyEdges` over `Options.limits.max_edges`. Pipeline parent boxes
  sit above the pipeline bar center; links from pipeline components to their
  parent are skipped (matching Pele's edge skip).

### ishikawa

- A bare header or missing effect returns `error.MissingEffect` rather than
  an empty frame; trailing text on the header line is accepted as the effect.
- Long labels are not wrapped; the layout widens instead. The grammar has no
  title or accessibility syntax. Line-based lexing does not re-lex embedded
  `ishikawa` keywords inside statement text.
- Layout is this project's own fishbone geometry, not pixel parity.

### info

- Renders a clean card with the `Info` heading, `Mermaid v12.1.0`, and the
  docs URL. `info showInfo` adds `Diagram type: info`,
  `Renderer: baskingspot/mermaid`, and `Theme: default`.
- `info unsupported` returns `error.InvalidSyntax` rather than Chevrotain's
  wording (matching the skipped spec's intent).
