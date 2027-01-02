# Changelog

All notable changes to mermaid are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Fixed

- A roundoff error no longer causes chained subgraphs to overlap in `flowchart TB`.
- Gantt charts now return `error.ExcludeLimit` above 1,000,000 day checks for exclusions per chart. The limit of 200,000 checks per task still applies.

## [0.1.0] - 2026-12-30

### Added

- `render` and `renderTo` turn Mermaid 12.1.0 source into SVG bytes through `preprocess`, `detect`, per-diagram parse and layout, an allocator-free `scene`, and `svg.write`.
- All 33 Mermaid 12.1.0 diagram types from the docs corpus: `flowchart`, `sequence`, `class`, `state`, `er`, `pie`, `gantt`, `journey`, `mindmap`, `quadrant`, `xychart`, `git`, `timeline`, `sankey`, `requirement`, `c4`, `block`, `packet`, `radar`, `treemap`, `architecture`, `kanban`, `ishikawa`, `railroad`, `swimlane`, `usecase`, `venn`, `wardley`, `cynefin`, `eventmodeling`, `agentflow`, `info`, and `treeview`.
- The `mermaid` developer CLI: `zig build cli` installs `zig-out/bin/mermaid`, which reads a file or stdin and writes SVG to stdout or `-o PATH`.
- `text.TextMeasurer`, a deterministic Arial advance-table default behind `Options.measurer` for callers with exact font metrics.
- `Options.limits` defaults: `max_source_bytes = 50_000`, `max_output_bytes = 4_000_000`, `max_edges = 5_000`. Relationship diagrams enforce `max_edges` (`flowchart` and `swimlane` return `EdgeLimitExceeded`; agentflow, architecture, block, C4, class, cynefin, ER, eventmodeling, requirement, sankey, sequence, state, usecase, and wardley return `TooManyEdges`), and raising `max_source_bytes` is honored end to end.
- `Theme.show_background` and `Theme.sceneBackground` let callers omit the root background rectangle while keeping `Theme.background` for diagram cutouts. `preprocess.runWithLimit` takes a caller-supplied source cap for `renderTo`.
- The `scene` and `svg` layers emit identical bytes for identical input and options, with finite geometry only and no `-0`, NaN, or Inf.
- Benchmarks through `just bench` and `just bench-smoke` for text measurement, the SVG writer, diagram phases, corpus inputs, and generated scaling cases.

### Changed

- Public model structs no longer carry field defaults; use the generated `init` or `empty` constructors, or set every field in a struct literal.
- C4, class, requirement, pie, gantt, and xychart output now follows Mermaid's label and axis forms: `<<kind>>` badges, `«interface»` annotations and `+method() : type` signatures, `<<satisfies>>` relation labels, `Label [value]` pie legends with percentages on every slice, d3-style gantt and xychart ticks, and xychart auto ranges starting at the data minimum.

### Fixed

- Frontmatter `title:` values render as a title above the diagram and set the SVG `<title>` when no accessibility title is present, instead of being dropped during preprocessing.
- Pie percentage labels choose ink against the slice fill, and Gantt section bands follow the theme background and text, so both stay readable with a dark `Options.theme`.
