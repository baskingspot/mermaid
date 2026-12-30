# Design

Status: implemented. All 33 Mermaid 12.1.0 diagram types in the docs corpus
have a parser and layout, the pipeline (`text`, `theme`, `scene`, `svg`,
`preprocess`, `detect`, per-diagram modules, `render`), the `mermaid` CLI, the
corpus suite, and the benchmark suite are in the tree. This file records the
decisions and how the parts fit together. [divergences.md](divergences.md)
lists what differs from Mermaid with the input and observed behavior, and
[performance.md](performance.md) records the benchmark baseline, budgets, and
hotspots.

## Goal

Render Mermaid text to SVG in Zig, with no browser, no Node, no system font
lookup, and no C. Follow the Mermaid 12.1.0 syntax. Keep output deterministic
so identical input and options produce identical bytes.

Performance is part of the goal. Measure on this repo's own benchmarks with
`just bench` before making claims; `bench/bench.zig` is the suite and
[performance.md](performance.md) records the baseline, budgets, and hotspots.
The reference numbers in `references.md` are targets to compare against, not
our results.

## Decisions

- Implementation order followed `recon-breadth.md`: flowchart first because it
  forces the layered layout engine, sequence next, then the engine-sharing
  types (class, state, er, usecase, requirement, c4, architecture, block) and
  the smaller one-off layouts (charts, trees, lanes, boards). All 33 types
  have landed.
- Text metrics: a `TextMeasurer` seam in `src/text.zig` with Pele's Arial
  advance tables as the built-in default (MIT, `THIRD_PARTY.md`). No font
  files, no `fontdb`, no C. Callers with exact metrics supply their own
  measurer through `Options.measurer`.
- Visual target: our own deterministic layout with Mermaid's default palette,
  matching structure and semantics, not pixels. Labels are present, content
  fits the viewBox, geometry is finite; the official renders in
  `corpus/official/` are comparison references, not golden bytes. The SVG
  writer emits `<text>`, not `foreignObject` HTML labels, so glyph widths
  differ from mermaid.js.
- Theme: `theme.Theme` is a value struct holding Mermaid's default palette and
  spacing defaults. No allocator, no CSS-variable theming. Frontmatter
  `themeVariables` are ignored.
- CLI: a developer `mermaid` CLI, built with `zig build cli` and run with
  `zig build run -- ...` (or `just render`), reads a file or stdin and writes
  stdout or `-o PATH` through `baskingspot/cli` for argv. The release shape
  comes later.
- Name: repository and package stay `mermaid`; the exported module is
  `mermaid`.
- API: `render`/`renderTo` over `preprocess`, `detect`, per-diagram modules,
  and the allocator-free `scene`/`svg`; see the API contract below.

## Sources of truth and the corpus

- Syntax authority: Mermaid 12.1.0 (`mermaid@12.1.0`, commit
  `21f72f07ea22c0af48a3149c550654e80d8e40cb`). The 19 Jison grammars are
  vendored in `corpus/mermaid-12.1.0/grammar/`.
- Parser behavior: 157 spec files ported from Mermaid's parser tests, with
  `SKIPPED.md` per type, in `corpus/mermaid-12.1.0/specs/`.
  `corpus/mermaid-12.1.0/suites/` records the upstream file mapping so a
  skipped case can be traced back.
- Input corpus: 522 code blocks from the official syntax docs, 33 diagram
  types, in `corpus/mermaid-12.1.0/docs/`. Flowchart has 114; sequence has 38.
  `tests/corpus.zig` preprocesses, detects, renders, and re-renders every one
  of the 522 examples and asserts the total.
- Official renders: 78 `.mmd` sources with mermaid.js-rendered SVGs in
  `corpus/official/`. Three captures are Mermaid error pages; the visual
  suite compares the other 75. The SVGs are comparison references, not golden
  bytes.
- Licenses: `corpus/LICENSES/`; attribution in `THIRD_PARTY.md`. Vendored
  files are not edited. Divergences from Mermaid are recorded in
  `divergences.md` with the input and actual behavior.

## Reconnaissance

Read these before changing the shape:

- [recon-org.md](recon-org.md): org repositories, Zig 0.17 build and I/O
  wiring, house conventions, tooling.
- [recon-flowchart.md](recon-flowchart.md): flowchart parser/model inventory,
  quirks, and docs coverage.
- [recon-sequence.md](recon-sequence.md): sequence grammar and layout
  requirements, plus preprocess and detect behavior.
- [recon-theme-perf.md](recon-theme-perf.md): Mermaid theme values,
  text-measurement references, benchmark tooling and budgets.
- [recon-breadth.md](recon-breadth.md): every diagram type with counts and
  coverage order.
- [references.md](references.md): what was checked in Pele and
  mermaid-rs-renderer.

## Layers

Following the org rule to start at the lowest primitive:

1. `text`: `TextMeasurer` seam and the built-in Arial advance tables. Width
   measurement only; line splitting and wrapping belong above it. No
   allocator.
2. `theme`: Mermaid's default palette and spacing defaults as a value struct.
   No allocator.
3. `scene`: geometry and paint only. `Point`, `Rect`, `Color`, `Paint`,
   `PathOp`, `Text`, `Item`. No SVG knowledge, no allocator.
4. `svg`: writes a `Scene` to a `std.Io.Writer`. XML escaping, fixed number
   formatting, dash styles, root `viewBox`. No allocator.
5. `preprocess` and `detect`: normalize line endings, strip frontmatter,
   directives, and comment lines, extract the few config flags; detect maps
   the cleaned text to a diagram kind plus the `error`,
   `malformed-frontmatter`, and unknown cases. No parsing.
6. Per-diagram parser and model: preprocessed text plus a caller-owned arena
   to a model. Syntax follows the pinned grammar. The parser does not place
   anything.
7. Per-diagram layout: model to `Scene`. Node sizes come from `text`;
   positions, edge routes, arrowheads, labels, and cluster boxes are geometry.
   `src/layout/graph.zig` is the shared layered engine; `flowchart/` has its
   own layered layout with `shapes.zig`, `style.zig`, and `labels.zig`;
   `swimlane` reuses flowchart parse and layout; `c4` and `architecture` use
   hierarchical grid layouts; the rest have type-specific layouts.
8. `render` / `renderTo`: preprocess, detect, parse, lay out, write. Thin
   calls over the layers above, with no privileged path. A test asserts
   `render` bytes equal the hand-composed scene written through `svg`.

Rules:

- No randomness, no global counters, no hash-map iteration order in output.
  Deterministic IDs and stable ordering.
- Fixed number formatting in the SVG writer; no `-0`, no NaN or Inf.
- No allocator in `scene` or `svg`. Parse and layout take an arena; document
  every borrowed slice's lifetime.
- Output geometry is finite and inside the `viewBox`; `render` returns errors
  for bad input, not panics.

## API contract

- `options.Options { measurer, theme, limits }` is a plain value struct passed
  by copy through render, layout, and per-diagram entry points.
- `options.Limits` defaults: `max_source_bytes = 50_000`,
  `max_output_bytes = 4_000_000`, `max_edges = 5_000`. Callers raise them
  through `Options.limits`.
- `preprocess.run(arena, source) !Result` returns cleaned `text`,
  `with_comments`, `title`, `frontmatter_line_offset`, and the extracted flags
  `wrap`, `html_labels`, `show_sequence_numbers`, and `mirror_actors`. Slices
  borrow `source` or `arena`. Clean input takes a zero-allocation path.
- `detect.detect(cleaned) Result` returns `.diagram` with a `Kind` (33 kinds),
  or `.error_diagram`, `.malformed_frontmatter`, `.unknown`.
- Per-diagram modules expose `parse`, `layout`, and
  `renderScene(arena, text, opts) -> !scene.Scene` (for example
  `diagrams/pie.zig`, `diagrams.<kind>` from `root.zig`). `root.zig` marks
  these entry points as not a stability promise; consumers use
  `render`/`renderTo`.
- `renderTo(arena, writer, source, opts) !void` streams SVG to the writer,
  enforces the source and output limits, and maps unknown,
  malformed-frontmatter, error-diagram, and limit failures to named errors
  (`UnknownDiagram`, `MalformedFrontMatter`, `ErrorDiagram`, `SourceTooLong`,
  `OutputTooLong`). `render(gpa, source, opts) ![]u8` owns an arena over `gpa`
  and returns a gpa-owned slice the caller frees.
- `renderTo` passes only `pre.text` into the diagram modules. Frontmatter
  `title` is rendered by the render layer above the scene with an expanded
  view box; the extracted flags (sequence wrap, mirroring, numbering) still do
  not reach layout. That boundary is recorded in `divergences.md`; wiring the
  flags is a possible follow-up.

## Layouts

What was built:

- Flowchart (`flowchart/layout.zig`): measure nodes and shapes, break cycles,
  rank by longest path with edge lengths and dummy nodes, barycenter ordering
  with crossing minimization, cross-coordinate assignment, four-direction
  mapping, shape-aware edge routing with explicit arrowheads, edge labels,
  cluster bounds and nesting, collapsed-group projection, viewBox.
- Shared graph engine (`src/layout/graph.zig`): iterative DFS cycle breaking,
  rank-group contraction, longest-path ranks with `min_len` spans and dummy
  nodes, Fenwick crossing counts and barycenter sweeps, four directions,
  clipped routes, same-rank detours, parallel-edge offsets. Used by class,
  state, er, usecase, requirement, and agentflow.
- C4 and architecture: deterministic hierarchical grid placement driven by
  row counts, boundary nesting, edge port sides, and `align` hints.
- The remaining types have type-specific layouts: sequence lane walk with
  frames, notes, activations, and create/destroy; gantt UTC civil-date
  scheduling and lane layout; git lanes; timeline and journey bands; mindmap
  horizontal tree; treeview rows; quadrant/xychart/radar/wardley/pie/venn
  coordinate charts; sankey columns and flow bands; treemap squarified
  rectangles; block grid with spans; packet bit grid; kanban columns; cynefin
  fixed grid; ishikawa fishbone; railroad chain/choice/loop layout;
  eventmodeling frame grid; info card; swimlane and agentflow over the
  flowchart/graph machinery.
- Original proposals that were not implemented (per-subgraph direction in
  flowchart clusters, radial mindmap, c4 directional relation hints, and
  others) are listed in `divergences.md` rather than silently approximated.

## Text measurement

Default: Pele's `metricsMeasurer` behavior behind `TextMeasurer` in
`src/text.zig`. It uses 95-entry Arial regular and bold advance tables for
printable ASCII, mono mode, sub/sup scaling, a zero-width list, wide ranges,
and 580 units for other code points. It is deterministic, dependency-free,
and fast. Mermaid's default theme font is Trebuchet MS, so the table
approximates widths rather than reproducing glyphs.

Callers with an exact measure (for example a UI with loaded fonts) supply
their own `TextMeasurer` through `Options.measurer`; output bytes then depend
on that measurer. Real font loading (`fontdb`/`ttf-parser`, as in
mermaid-rs-renderer) and calibrated Trebuchet tables were read for comparison
only; a font-file backend can be a later optional module.

## Limits and divergences

- Limits and named errors are documented in `divergences.md` under the shared
  pipeline: source 50,000 bytes, output 4,000,000 bytes, edges 5,000, plus
  per-type errors such as `NegativeValue`, `InvalidSyntax`, `MissingAxis`,
  `TooManyBits`, and `EdgeLimitExceeded`.
- `divergences.md` is the single ledger: frontmatter config and theme
  ignoring, `<text>` labels instead of HTML, no links/tooltips/interactivity,
  own layouts instead of pixel parity, and each type's fallbacks and named
  skips.
- The pinned corpus in `corpus/` is the reference and is never edited; parser
  spec skips live in the type's `SKIPPED.md`, and behavior divergences live in
  `divergences.md`.

## Working on it

- `just test` runs the unit tests and the corpus suite (`tests/corpus.zig`,
  all 522 docs examples, deterministic bytes, valid SVG, no NaN/Inf or `-0`).
- `just bench` runs the testingx suite in ReleaseFast; `just bench-smoke`
  runs every row once; `zig build bench-bin` installs
  `zig-out/bin/bench-mermaid` for profiling. Rows cover text measurement, the
  SVG writer, per-diagram parse/layout/write phases, corpus inputs, and
  generated scaling cases. The baseline numbers, budgets, known hotspots, and
  profiling commands are in [performance.md](performance.md).
- `just lint` runs `ziglint`, `ziglint fmt --check`, `nix fmt -- --ci`,
  `oxfmt --check`, `actionlint`, `zizmor .`, and `just --fmt --check`;
  `just fmt` formats what lint checks.
- Visual checks: `tests/official.zig` runs over the 75 valid Mermaid-generated
  reference pairs in `corpus/official/` (from 78 captures vendored from
  mermaid-rs-renderer's comparison set at its pinned commit; three Mermaid
  error pages are skipped). It checks that
  every visible label Mermaid rendered appears in our SVG (reading both
  `<text>` and `foreignObject` labels, skipping Mermaid's random generated git
  commit ids), then rasterizes every output with the
  pinned `resvg` and the dev-shell DejaVu face (`MERMAID_TEST_FONT`) and checks
  the PNG header and view-box aspect ratio. The separate, opt-in
  `just svg-consumer` check (`-Dsvg-consumer=true`) parses and paints our SVG
  with the pinned incubating `baskingspot/svg` + font packages; it is kept
  out of `just ci` so those releases do not gate this repo. `corpus/official/`
  files are references, not byte targets; `just cli`/`just render` still let
  you inspect single diagrams in a browser or with resvg.

## What was checked in the references

See `references.md` for paths, commits, and measurements. Short version: Pele
shows the spec-sync and a deterministic measurer; mermaid-rs-renderer shows
the IR/layout/scene/render split and the correctness invariants. Neither is
the syntax spec. Mermaid's 12.1.0 grammars and specs are.

## Not in place yet

- No logos or docs site; the repo is incubating and the audit skips it. The
  README still uses the pre-graduation layout, and the docs site, brand
  assets, and site registration are separate work.
- No corpus sync script; `corpus/README.md` lists the steps. Add one if
  refreshes become routine.
- The visual suite compares labels and rasterization, not pixels, because
  layouts are our own and the reference SVGs use `foreignObject` labels that
  rasterizers omit. Reviewing side-by-side images is still manual; see
  `divergences.md` for the known per-type gaps that remain.
- No font-file backend and no CSS-variable theme; `Options.measurer` and
  `Options.theme` are the supported seams. The extracted frontmatter flags
  still stop at the `renderTo` boundary.
- No SVG links, tooltips, or animation output; `click` and interaction
  metadata stay in models without geometry.
