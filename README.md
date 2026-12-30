<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="mermaid" height="48">
  </picture>
</h1>

Mermaid diagrams to SVG in Zig, with no browser and no Node.

mermaid parses Mermaid 12.1.0 source and writes deterministic SVG bytes in Zig. All 33 diagram types in the Mermaid 12.1.0 docs corpus render, with this project's own layout and default palette. It needs no browser, no Node, no system font lookup, and no C, so the same input and options always produce the same bytes.

The pipeline is layers you can stop at: `text` measures labels through a function seam, `scene` holds allocator-free geometry and paint, `svg` writes a scene to your writer with no allocator, `preprocess` and `detect` clean and classify the source, and each diagram module parses into an arena-owned model and lays it out into a `Scene`.

```zig
const mermaid = @import("mermaid");

const bytes = try mermaid.render(gpa, source, .{});
defer gpa.free(bytes);
```

## What is in it

- [Rendering](https://baskingspot.dev/mermaid/#rendering): `render` returns a byte slice owned by the allocator, and `renderTo` writes through your `std.Io.Writer` with parse and layout memory in your arena.
- [Source text](https://baskingspot.dev/mermaid/#source-text): `preprocess.run` normalizes line endings and strips frontmatter, directives, and comments, and `detect.detect` maps the cleaned source to one of 33 `Kind` values.
- [Text measurement](https://baskingspot.dev/mermaid/#text-measurement): `TextMeasurer` measures width through `measureFn`, and the default uses Pele's Arial advance tables with no font files.
- [Scene and SVG](https://baskingspot.dev/mermaid/#scene-and-svg): `Scene` holds allocator-free geometry and paint, and `svg.write` serializes it with fixed number formatting and XML escaping.
- [Diagram types](https://baskingspot.dev/mermaid/#diagram-types): `mermaid.diagrams` exposes parse and layout modules for all 33 kinds. Structure and labels follow Mermaid 12.1.0, and pixels are this project's own.
- [Developer CLI](https://baskingspot.dev/mermaid/#developer-cli): `zig build cli` installs the developer example that reads a file or stdin and writes SVG to stdout or `-o PATH`.

Not implemented:

- Frontmatter config, `themeVariables`, and directives: `preprocess.run` strips them, and `renderTo` does not pass the extracted flags to layout, so every diagram uses `Options.theme`.
- HTML labels and interactivity: labels are SVG `<text>`, not HTML in `foreignObject`, and links, tooltips, click callbacks, and animation are not emitted.
- Font files and shaping: `Options.measurer` supplies width measurement, and the default table does no font lookup, shaping, or kerning.
- Output over `Options.limits.max_output_bytes` (4,000,000 by default): `renderTo` returns `error.OutputTooLong`.
- Edge caps: relationship diagrams check `Options.limits.max_edges` (5,000 by default). Flowchart and swimlane return `error.EdgeLimitExceeded`. Agentflow, architecture, block, c4, class, cynefin, er, eventmodeling, requirement, sankey, sequence, state, usecase, and wardley return `error.TooManyEdges`.
- Per-type bounds: packet rejects past 4,096 bits or 128 rows with `error.TooManyBits`, wardley rejects past 32 stages with `error.TooManyStages`, gantt stops the excluded-day loop at 200,000 iterations with `error.ExcludeLimit`, and radar rejects a missing axis with `error.MissingAxis`.
- Pixel parity with Mermaid: layouts, edge routes, fallback shapes, and default text widths are this project's own. The default measurer uses Arial tables, not Mermaid's Trebuchet MS.

## Install

```sh
zig fetch --save git+https://github.com/baskingspot/mermaid
```

Add the module in `build.zig`:

```zig
const mermaid = b.dependency("mermaid", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("mermaid", mermaid.module("mermaid"));
```

Then import it as `const mermaid = @import("mermaid");`. mermaid builds with Zig 0.17.1 or later in the 0.17 series.

## Documentation

- The [guide](https://baskingspot.dev/mermaid/) covers rendering, source text, text measurement, the scene and SVG layers, diagram types, the developer CLI, and the limits.
- The [API reference](https://baskingspot.dev/mermaid/api/) documents every public symbol.
- [`docs/examples/`](docs/examples/) is a separate consumer of the package. `just doc-examples` compiles and runs the guide's examples.

## Work on it

```sh
just ci
```

Direnv loads the dev shell from `.envrc`, which provides Zig 0.17.1, `ziglint`, `resvg`, the pinned DejaVu font in `MERMAID_TEST_FONT`, and the site tools. `just` lists the recipes, and `just ci` runs what CI runs: `just test`, `just bench-smoke`, `just lint`, `just doc-examples`, and `just doc`. `just test` runs the unit tests and the corpus suite. `just bench` runs the testingx benchmark suite in ReleaseFast. `just svg-consumer` runs the separate pinned `baskingspot/svg` and DejaVu consumer check. `just cli` installs the developer CLI to `zig-out/bin/mermaid`, and `just render diagram.mmd -o out.svg` runs it.

## License

MIT. See [`LICENSE`](LICENSE). The pinned Mermaid corpus, the official comparison renders, and the Arial text-measurement tables come from other projects. [`THIRD_PARTY.md`](THIRD_PARTY.md) lists their terms. The logo files in `docs/static/` are baskingspot marks and are not covered by it. See [`docs/static/LICENSE`](docs/static/LICENSE).

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
