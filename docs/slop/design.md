# Design

Status: scaffold only. No renderer code is written. This file says what the
scaffold assumes and what still needs a decision from Matt.

## Goal

Render Mermaid text to SVG in Zig, with no browser, no Node, no system font
lookup, and no C. Follow the Mermaid 12.1.0 syntax. Keep output deterministic
so identical input and options produce identical bytes.

Performance is the point. Measure on this repo's own benchmarks before making
claims. The reference numbers in `references.md` are targets to beat or
compare against, not our results.

## Sources of truth and the corpus

- Syntax authority: Mermaid 12.1.0 (`mermaid@12.1.0`, commit `21f72f07ea22c0af48a3149c550654e80d8e40cb`). The 19 Jison grammars are vendored in `corpus/mermaid-12.1.0/grammar/`.
- Parser behavior: 157 spec files ported from Mermaid's parser tests, with `SKIPPED.md` per type, in `corpus/mermaid-12.1.0/specs/`. `corpus/mermaid-12.1.0/suites/` records the upstream file mapping so a skipped case can be traced back.
- Input corpus: 522 code blocks from the official syntax docs, 33 diagram types, in `corpus/mermaid-12.1.0/docs/`. Flowchart has 114; sequence has 38. Every implemented type should parse all examples of that type or record a named skip in `docs/slop/`.
- Official renders: 10 `.mmd` sources with mermaid.js-rendered SVGs in `corpus/official/`. These show Mermaid's layout and theme for comparison. They are not golden bytes.
- Licenses: `corpus/LICENSES/`; attribution in `THIRD_PARTY.md`. Vendored files are not edited. A divergence from Mermaid is recorded in `docs/slop/` with the input and actual behavior.

## Proposed layers

Following the org rule to start at the lowest primitive:

1. `text`: width measurement and line splitting. A `TextMeasurer` seam with a built-in Arial advance table (the deterministic fallback Pele uses) as the default. No font files, no `fontdb`. Callers that have exact metrics can supply their own measurer.
2. `scene`: geometry and paint only. `Point`, `Rect`, `Ellipse`, `PathOp`, `Text`, `Color`, `Paint`, `Item`. No SVG knowledge.
3. `svg`: writes a `Scene` to a `std.Io.Writer`. XML escaping, compact number formatting, dash styles, root `viewBox`. The primitive layer holds the sink and the bytes. It takes no allocator.
4. Per-diagram parser and model: source text plus a caller-owned arena to a model. Syntax follows the pinned grammar. The parser does not place anything.
5. Per-diagram layout: model to `Scene`. Node sizes come from `text`; positions, edge routes, arrowheads, labels, and cluster boxes are geometry.
6. `render` / `renderTo`: preprocess, detect type, parse, lay out, write. Thin calls over the layers above, with no privileged path. A test asserts `render` bytes equal the hand-composed scene written through `svg`.

Rules:

- No randomness, no global counters, no hash-map iteration order in output. Deterministic IDs and stable ordering.
- Fixed number formatting in the SVG writer; no `-0`, no NaN or Inf.
- No allocator in `scene` or `svg`. Parse and layout take an arena; document every borrowed slice's lifetime.
- Output geometry is finite and inside the `viewBox`; `render` returns errors for bad input, not panics.
- Theme is a value struct with Mermaid's default palette. CSS-variable theming can come later if a consumer needs it.

## Text measurement

Two reference approaches:

- Pele: browser canvas when available, otherwise a 95-entry Arial advance table for ASCII plus wide/zero-width ranges for other code points. Deterministic without fonts.
- mermaid-rs-renderer: load system fonts with `fontdb`/`ttf-parser`, cache them on disk, or use calibrated ASCII fallback widths with `--fastText`.

Proposed default: the Pele-style table behind a `TextMeasurer` interface. It keeps the library dependency-free, deterministic, and fast, and a caller with an exact measure (for example a UI with loaded fonts) can override it. A font-file backend can be a later optional module.

## Proposed layout shape (flowchart)

Start with one logical layout in rank/cross coordinates, then map to the four directions:

1. Measure node labels and shapes.
2. Break cycles, assign ranks (longest path; edge length sets the minimum span), insert dummy nodes for long edges.
3. Order within ranks by barycenter sweeps, keeping the best crossing count.
4. Assign cross coordinates with minimum node spacing.
5. Route edges through segment points with shape-aware boundary points, curved paths, explicit arrowhead paths (no `<marker>` IDs), and edge labels with background boxes.
6. Draw cluster boxes behind nodes from subgraph member bounds.
7. Shift to a margin, compute the total bounds, emit the `Scene`.

Subgraph endpoints, collapsed subgraphs, and per-subgraph direction are known gaps in the first design. The corpus includes examples for all three, so they become named skips until implemented.

## What was checked in the references

See `references.md` for paths, commits, and measurements. Short version: Pele shows the spec-sync and a deterministic measurer; mermaid-rs-renderer shows the IR/layout/scene/render split and the correctness invariants. Neither is the syntax spec. Mermaid's 12.1.0 grammars and specs are.

## Open decisions for Matt

1. First diagram type. Recommendation: flowchart first, because it is the most common and forces the layered layout engine; sequence next, because its layout is simpler. Alternative: sequence first to prove the pipeline end to end sooner.
2. Text metrics. Recommendation: `TextMeasurer` seam with the built-in Arial table default. Alternative: embed font parsing and ship a default face.
3. Visual target. Recommendation: our own layout and theme using Mermaid's default palette, matching structure and semantics, not pixels. Alternative: chase the mermaid.js/dagre look more closely.
4. CLI timing. Recommendation: library first, add a small `mermaid` CLI when a consumer or benchmark needs one; it then gets the program release shape.
5. Name and package. Repository is `baskingspot/mermaid`; module name `mermaid`. Change now if this should be a different name.

## Not in this scaffold

- No renderer, parser, layout, or SVG writer code.
- No CLI.
- No logos or docs site; the repo is incubating and the audit skips it.
- No corpus sync script; `corpus/README.md` lists the steps. Add one if refreshes become routine.
