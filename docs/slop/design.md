# Design

Status: implementation in progress (foundation + flowchart/sequence + more
types). The foundation (`text`, `theme`, `scene`, `svg`, `preprocess`,
`detect`, `render`), the `mermaid` CLI, benchmarks, and the first diagram work
are landing; further diagram types follow. This file records the decisions and
how the parts fit together.

## Goal

Render Mermaid text to SVG in Zig, with no browser, no Node, no system font
lookup, and no C. Follow the Mermaid 12.1.0 syntax. Keep output deterministic
so identical input and options produce identical bytes.

Performance is the point. Measure on this repo's own benchmarks before making
claims. The reference numbers in `references.md` are targets to beat or
compare against, not our results.

## Decisions

- First diagram types: flowchart first, because it is the most common and
  forces the layered layout engine; sequence next, because its layout is
  simpler. After those come the engine-sharing types (class, state, er,
  requirement, c4, architecture, usecase, swimlane) and quick wins (pie and
  the small one-off layouts). `recon-breadth.md` has the per-type survey,
  counts, and the full order. Pie serves as the first end-to-end smoke path
  through the pipeline.
- Text metrics: a `TextMeasurer` seam in `src/text.zig` with Pele's Arial
  advance tables as the built-in default (MIT, `THIRD_PARTY.md`). No font
  files, no `fontdb`, no C. Callers that have exact metrics can inject their
  own measurer.
- Visual target: our own layout with Mermaid's default palette, matching
  structure and semantics, not pixels. Labels are present, content fits the
  viewBox, geometry is finite; the official renders in `corpus/official/` are
  comparison references, not golden bytes. The SVG writer emits `<text>`, not
  `foreignObject` HTML labels, so glyph widths will differ from mermaid.js.
- CLI: a small developer `mermaid` CLI, built with `zig build cli` and run
  with `zig build run -- ...`, reads a file or stdin and writes stdout or
  `-o PATH`, using `baskingspot/cli` for argv. The release shape comes later.
- Name: repository and package stay `mermaid`; the exported module is
  `mermaid`.
- Layout and API: `render`/`renderTo` over preprocess, detect,
  per-diagram modules, and an allocator-free `scene`/`svg`; see the API
  contract below.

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
  Every implemented type should parse all examples of that type or record a
  named skip in `docs/slop/`.
- Official renders: 10 `.mmd` sources with mermaid.js-rendered SVGs in
  `corpus/official/`. These show Mermaid's layout and theme for comparison.
  They are not golden bytes.
- Licenses: `corpus/LICENSES/`; attribution in `THIRD_PARTY.md`. Vendored
  files are not edited. A divergence from Mermaid is recorded in `docs/slop/`
  with the input and actual behavior.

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
4. `svg`: writes a `Scene` to a `std.Io.Writer`. XML escaping, compact number
   formatting, dash styles, root `viewBox`. No allocator.
5. `preprocess` and `detect`: normalize line endings, strip frontmatter,
   directives, and comment lines, extract the few config flags we use; detect
   maps the cleaned text to a diagram kind plus the `error`,
   malformed-frontmatter, and unknown cases. No parsing.
6. Per-diagram parser and model: preprocessed text plus a caller-owned arena
   to a model. Syntax follows the pinned grammar. The parser does not place
   anything.
7. Per-diagram layout: model to `Scene`. Node sizes come from `text`;
   positions, edge routes, arrowheads, labels, and cluster boxes are geometry.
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
- Theme is a value struct with Mermaid's default palette. CSS-variable
  theming can come later if a consumer needs it.

## API contract

- `options.Options { measurer, theme, limits }` is passed through render,
  layout, and per-diagram entry points.
- `preprocess.run(arena, source) !Result` returns cleaned `text`,
  `with_comments`, `title`, `frontmatter_line_offset`, and extracted flags.
  Slices borrow `source` or `arena`.
- `detect.detect(cleaned) Result` returns `.diagram` with a `Kind`, or
  `.error_diagram`, `.malformed_frontmatter`, `.unknown`.
- Per-diagram modules expose parse/model and layout (for example
  `diagrams/pie.zig` has `parse`, `layout`, `renderScene`). `render` maps
  unknown, malformed-frontmatter, unsupported, syntax, and limit failures to
  named errors.
- `render(gpa, source, opts) ![]u8` returns a caller-freed SVG;
  `renderTo(arena, writer, source, opts) !void` streams to the writer.

## Text measurement

Default: Pele's `metricsMeasurer` behavior behind `TextMeasurer` in
`src/text.zig`. It uses 95-entry Arial regular and bold advance tables for
printable ASCII, mono mode, sub/sup scaling, a zero-width list, wide ranges,
and 580 units for other code points. It is deterministic, dependency-free,
and fast, and it matches the design's no-font goal. Mermaid's default theme
font is Trebuchet MS, so the table approximates widths rather than
reproducing glyphs.

Callers with an exact measure (for example a UI with loaded fonts) can supply
their own `TextMeasurer`; output bytes then depend on that measurer. Real font
loading (`fontdb`/`ttf-parser`, as in mermaid-rs-renderer) and calibrated
Trebuchet tables were read for comparison only; a font-file backend can be a
later optional module.

## Layout shape (flowchart)

Start with one logical layout in rank/cross coordinates, then map to the four
directions:

1. Measure node labels and shapes.
2. Break cycles, assign ranks (longest path; edge length sets the minimum
   span), insert dummy nodes for long edges.
3. Order within ranks by barycenter sweeps, keeping the best crossing count.
4. Assign cross coordinates with minimum node spacing.
5. Route edges through segment points with shape-aware boundary points, curved
   paths, explicit arrowhead paths (no `<marker>` IDs), and edge labels with
   background boxes.
6. Draw cluster boxes behind nodes from subgraph member bounds.
7. Shift to a margin, compute the total bounds, emit the `Scene`.

The parser records subgraph endpoints, collapsed subgraphs, per-subgraph
direction, and `@{...}` metadata because the corpus exercises them. The first
layout may skip or approximate those cases; each becomes a named skip in
`docs/slop/` until implemented rather than silently wrong output.

## Limits and divergences

- Default limits in `options.zig`: `max_source_bytes = 50_000`,
  `max_output_bytes = 4_000_000`, `max_edges = 5_000`. The source limit
  follows Mermaid's default `maxTextSize` and Pele's safety limits; callers
  can raise them through `Options.limits`.
- Divergences from Mermaid are recorded in `docs/slop/` with the input and
  actual behavior. The pinned corpus in `corpus/` is the reference and is
  never edited; a spec that cannot be matched gets a reason in the type's
  `SKIPPED.md` or a note in `docs/slop/`.
- Known deliberate differences: text is stored as written and XML-escaped at
  write time (no DOMPurify), labels are plain `<text>` instead of HTML labels,
  and output is deterministic but not byte-equal to mermaid.js.

## What was checked in the references

See `references.md` for paths, commits, and measurements. Short version: Pele
shows the spec-sync and a deterministic measurer; mermaid-rs-renderer shows
the IR/layout/scene/render split and the correctness invariants. Neither is
the syntax spec. Mermaid's 12.1.0 grammars and specs are.

## Not in place yet

- No layout for most diagram types yet; flowchart, sequence, and pie are the
  first in progress.
- No logos or docs site; the repo is incubating and the audit skips it.
- No corpus sync script; `corpus/README.md` lists the steps. Add one if
  refreshes become routine.
