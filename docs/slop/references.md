# References

Checked 2026-12-26 against both clones. Both projects are MIT licensed.

## Pele

- Repository: `obsidianmd/pele`, commit `3a2f075ee0c3d914f0fad3545fc0f193693975ac` (v1.13.0).
- TypeScript, strict ESM, no runtime dependencies, synchronous rendering with no DOM or Node APIs.
- README claims every diagram type built into Mermaid 12.1.0. `src/diagrams/` has 34 directories: `agentflow`, `architecture`, `block`, `c4`, `class`, `common`, `cynefin`, `er`, `eventmodeling`, `flowchart`, `gantt`, `git`, `info`, `ishikawa`, `journey`, `kanban`, `mindmap`, `packet`, `pie`, `quadrant`, `radar`, `railroad`, `requirement`, `sankey`, `sequence`, `state`, `swimlane`, `timeline`, `treemap`, `treeview`, `usecase`, `venn`, `wardley`, `xychart`. 291 files under `src/`, about 53k lines.
- Pipeline: `src/core.ts` preprocesses (frontmatter, directives, comments, entities), detects the type, then calls the diagram's own parser, model, layout, and renderer. `src/text/measurer.ts` defines a `TextMeasurer` interface with a browser canvas implementation and an Arial advance-table fallback (`metricsMeasurer`).
- Theming: CSS custom properties (`--pele-bg`, `--pele-fg`, ...) instead of baked colors.
- Limits in `src/core.ts`: 50,000 source characters, 4,000,000 output characters, 5,000 edges, plus a nesting guard.
- Validation:
  - `tests/compat/<type>/` holds Mermaid parser specs ported to Pele adapters, with `SKIPPED.md` per type recording every skipped upstream test and its reason.
  - `scripts/sync-specs.mjs <mermaid checkout>` copies files from `packages/mermaid/src/diagrams/<type>`, rewrites imports, vendors the Jison grammars beside the specs, and extracts the Mermaid code blocks from `packages/mermaid/src/docs/syntax/*.md` into `tests/corpus/<type>-docs.json`.
  - `scripts/suites/*.mjs` holds the per-type mapping: source dirs, filename patterns, grammars, docs page, rewrites, skips, and unported spec files.
  - `tests/render/` and `tests/layout/` hold snapshots and invariants. `scripts/bench-mermaid.mjs` times Pele against Mermaid.js in headless Chrome for benchmarking only.
- `AGENTS.md` requires identical inputs and text measurer to produce identical SVG. Rendering must stay synchronous and DOM-free.

What is worth deriving:

- The spec-sync and docs-example extraction model. The corpus in this repo is built from the same pinned Mermaid tag through Pele.
- The parser adapter test shape: port Mermaid's parser expectations one diagram type at a time and keep a `SKIPPED.md` with a reason for every gap.
- The `TextMeasurer` seam with a deterministic table fallback.
- The `detect` -> parse/model -> layout -> render split per diagram type.
- Semantic invariants and snapshot tests separate from layout tests.

What not to copy:

- The TypeScript implementation itself; it is a different language and a different layout engine.
- Its exact visual style is a choice (CSS-variable theme, presentation attributes), not a spec.

## mermaid-rs-renderer (mmdr)

- Repository: `1jehuang/mermaid-rs-renderer`, commit `3726ccbffe0e8032361eb9668694b24f77858060`.
- Rust library and CLI (`mmdr`). 58 source files under `src/`, about 63k lines.
- README claims 23 diagram types: Flowchart, Sequence, Class, State, ER, Pie, XY Chart, Quadrant, Sankey, Gantt, Timeline, Journey, Kanban, C4, Block, Architecture, Requirement, Mindmap, Git Graph, ZenUML, Packet, Radar, Treemap.
- Pipeline in README: `.mmd -> parser.rs -> ir.rs -> layout -> render.rs -> SVG`. PNG output goes through resvg/usvg. Has optional `scene` and `benchmark` features and a `png` feature to drop the rasterizer.
- Claims from its README (not independently verified here): 100-1400x faster than mermaid-cli; tiny diagrams 500-900x with a warm font cache and over 1600x with `--fastText`; library times on its hardware: flowchart 1.49 ms, class 2.51 ms, state 2.04 ms, sequence 0.07 ms; mermaid-cli is about 2 seconds per diagram. Treat these as targets to measure against, not facts about our machine.
- Text metrics: `src/text_metrics.rs` uses `fontdb` and `ttf-parser`, loads system fonts, and writes a font cache under the user's cache directory. `--fastText` switches to calibrated fallback widths for ASCII.
- Layout: `src/layout/` has per-type layouts. Flowchart is split into rank/order/routing phases in `src/layout/flowchart/` (`analysis`, `layered_engine`, `edge_pipeline`, `path_cleanup`, `post_route`, `plan`, `roles`, `stage_validation`, `subgraph_spacing`). Other types have one file each. `src/edge_geometry.rs`, `src/layout/routing.rs`, `src/layout/text.rs`, and `src/layout/label_placement.rs` are shared helpers.
- Tests: `tests/fixtures/` has 69 `.mmd` fixtures. `benches/fixtures/` and `docs/comparison_sources/` add 86 more. `tests/correctness_suite.rs` checks SVG well-formedness, no NaN/Inf numeric attributes, a positive finite viewBox, content parity (every node, edge, and label appears), and that declared content fits the viewport. Other suites cover determinism, invariants, robustness, scene output, quality baselines, and layout regressions.
- `docs/comparisons/` holds `*_official.svg` from mermaid.js next to mmdr's own output; `docs/comparison_sources/` holds the 86 sources. Selected pairs are vendored in `corpus/official/`.

What is worth deriving:

- The parser -> IR -> layout -> scene -> render separation, with a scene layer that is independent of SVG syntax.
- The correctness-test invariants: valid XML, finite geometry, every label present, content inside the viewBox.
- Keeping a comparison corpus of official mermaid.js renders beside sources.
- The layered flowchart decomposition (ranking, ordering, edge routing, label placement) as a checklist when we design our own.
- The text-measurement problem has two known answers: a table fallback (fast, approximate, deterministic) and real font metrics (slower, needs a font source). Pick the seam first.

What not to copy:

- The font database dependency path. A Zig library with no C and no system font lookup is a goal in this org.
- Its layout heuristics or code; the files above are reference reading, not a port.
- `--fastText` numbers or benchmark claims; measure our own build.

## Mermaid upstream

- Version to follow: `mermaid@12.1.0`, commit `21f72f07ea22c0af48a3149c550654e80d8e40cb` (verified with `git ls-remote`).
- Grammars live in `packages/mermaid/src/diagrams/<type>/parser/*.jison`; the vendored copies in `corpus/mermaid-12.1.0/grammar/` carry the upstream headers.
- Syntax docs live in `packages/mermaid/src/docs/syntax/<type>.md`; the code blocks are in `corpus/mermaid-12.1.0/docs/`.
- mermaid-cli renders through mermaid.js in headless Chromium. That dependency is what this project exists to remove.

## What the org already has

- `baskingspot/svg`: SVG icon renderer to caller-owned pixels, no C, fills/strokes/gradients. Limits: 256 px per side, 256 KiB input, no text, filters, masks, or images. It is an SVG consumer, not an SVG generator, and its limits exclude full diagrams.
- `baskingspot/raster`: path rasterizer for fills and strokes into 8-bit masks, 256 x 256 `Scratch` default. Same limit. Not a diagram renderer or a text renderer.
- `baskingspot/text`: Unicode Character Database data, normalization, grapheme/word/sentence segmentation, and bidi. No font metrics or text shaping.
- `baskingspot/stdx`: fixed-capacity containers, strict parsers, base64/base32/bech32, UTF-8 state, IPv4, sorting, etc. Zero dependencies.
- `baskingspot/testingx`: plain-text test runner, Go-style benchmarks, embedded fixtures.
- `baskingspot/cli`: getopt_long-style argv parsing for a future command-line front end.
- `baskingspot/nix`: flake-parts `base`, `zig`, and `docs` modules; the repo already uses `base` and `zig.fromBuildZon` on Zig 0.17.1.

Implication from `svg` and `raster`: they can rasterize small test assets, but not diagrams with text, so visual comparison against `corpus/official/` needs `resvg` (in the nix base shell or a bench devshell) or a browser, not a dependency on these libraries.
