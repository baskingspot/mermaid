+++
title = "mermaid"
+++

Mermaid diagrams to SVG in Zig, with no browser and no Node.

mermaid parses Mermaid 12.1.0 source and writes deterministic SVG bytes in Zig. All 33 diagram types in the Mermaid 12.1.0 docs corpus render, with this project's own layout and default palette. It needs no browser, no Node, no system font lookup, and no C, so the same input and options always produce the same bytes.

Call `render` for SVG bytes. Each lower layer is public for callers that need one step: `text.TextMeasurer.width` measures a label, `scene.Scene` holds geometry and paint, `svg.write` serializes a scene to a writer, and `preprocess.run` with `detect.detect` returns cleaned source and its `Kind` before layout. To draw a diagram into your own `Scene`, call a module's `renderScene` and add `scene.Item` values before `svg.write`.

- [Rendering](#rendering): `render` returns a byte slice owned by the allocator and `renderTo` writes through your `std.Io.Writer`, both over the same preprocess, detect, parse, layout, and write path.
- [Source text](#source-text): `preprocess.run` normalizes line endings and strips frontmatter, directives, and comments, and `detect.detect` maps the cleaned source to a `Kind`.
- [Text measurement](#text-measurement): `TextMeasurer` measures width through `measureFn`, with Pele's Arial advance tables as the default and no font files.
- [Scene and SVG](#scene-and-svg): `Scene` holds allocator-free geometry and paint, and `svg.write` serializes it with fixed number formatting and XML escaping.
- [Diagram types](#diagram-types): `mermaid.diagrams` exposes parse and layout modules for all 33 kinds. Layouts, theme, and pixels are this project's own, and some labels and fallback shapes differ from Mermaid 12.1.0.
- [Developer CLI](#developer-cli): `zig build cli` installs the developer example that reads a file or stdin and writes SVG to stdout or `-o PATH`.
- [Limits](#limits): the source, output, edge, and per-type bounds, and the Mermaid configuration that is not applied.

The [API reference](api/) documents every public symbol.

# Getting started

## Install

Add the package to `build.zig.zon`:

```sh
zig fetch --save https://baskingspot.dev/mermaid/v0.1.0.tar.gz
```

Add the module in `build.zig`:

```zig
const mermaid = b.dependency("mermaid", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("mermaid", mermaid.module("mermaid"));
```

Then import it as `const mermaid = @import("mermaid");`. mermaid builds with Zig 0.17.1 or later in the 0.17 series.

## Import it

```zig
const mermaid = @import("mermaid");
```

The module imports only `std`. The `cli`, `testingx`, and `svg` entries in `build.zig.zon` are lazy dependencies for this repository's own build script, so a consumer fetches only `mermaid`.

## Read the examples

`docs/examples/` is a separate consumer of the package. It has its own `build.zig.zon` with a path dependency on this repository, and `just doc-examples` compiles and runs the examples in this guide.

# Rendering

## Render a diagram

`render(gpa, source, opts)` preprocesses, detects, parses, lays out, and writes SVG bytes. It builds an arena over `gpa` for the call and returns a slice owned by `gpa`. The caller frees the result.

```zig
const bytes = try mermaid.render(gpa, source, .{});
defer gpa.free(bytes);
```

The fence below is rendered by the library. The figure is the SVG output for that fence.

```mermaid
flowchart LR
  A[Read] --> B[Detect]
  B --> C[Layout]
  C --> D[Write]
```

<figure>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 575.84 70" width="575.84" height="70" role="graphics-document document"><rect x="0" y="0" width="575.84" height="70" fill="#ffffff"/><g font-family="&quot;trebuchet ms&quot;, verdana, arial, sans-serif" font-size="16"><path d="M 106.24 35 C 122.907 35 139.573 35 156.24 35" fill="none" stroke="#333333" stroke-width="1" stroke-linejoin="round"/><path d="M 156.24 35 L 146.24 39 L 146.24 31 Z" fill="#333333" stroke="#333333" stroke-width="1"/><path d="M 262.48 35 C 279.147 35 295.813 35 312.48 35" fill="none" stroke="#333333" stroke-width="1" stroke-linejoin="round"/><path d="M 312.48 35 L 302.48 39 L 302.48 31 Z" fill="#333333" stroke="#333333" stroke-width="1"/><path d="M 420.512 35 C 437.179 35 453.845 35 470.512 35" fill="none" stroke="#333333" stroke-width="1" stroke-linejoin="round"/><path d="M 470.512 35 L 460.512 39 L 460.512 31 Z" fill="#333333" stroke="#333333" stroke-width="1"/><rect x="8" y="8" width="98.24" height="54" fill="#ececff" stroke="#9370db" stroke-width="1"/><text x="57.12" y="35" font-size="16" text-anchor="middle" dominant-baseline="central" fill="#333333">Read</text><rect x="156.24" y="8" width="106.24" height="54" fill="#ececff" stroke="#9370db" stroke-width="1"/><text x="209.36" y="35" font-size="16" text-anchor="middle" dominant-baseline="central" fill="#333333">Detect</text><rect x="312.48" y="8" width="108.032" height="54" fill="#ececff" stroke="#9370db" stroke-width="1"/><text x="366.496" y="35" font-size="16" text-anchor="middle" dominant-baseline="central" fill="#333333">Layout</text><rect x="470.512" y="8" width="97.328" height="54" fill="#ececff" stroke="#9370db" stroke-width="1"/><text x="519.176" y="35" font-size="16" text-anchor="middle" dominant-baseline="central" fill="#333333">Write</text></g></svg>
<figcaption>SVG output of <code>mermaid.render</code> for the fence above.</figcaption>
</figure>

## Write to a writer

`renderTo(arena, writer, source, opts)` writes the same SVG through a `*std.Io.Writer`. Parse and layout storage lives in `arena` and does not outlive the call. `renderTo` enforces `Options.limits.max_output_bytes` while it writes.

```zig
var arena_state: std.heap.ArenaAllocator = .init(gpa);
defer arena_state.deinit();
var out: std.Io.Writer.Allocating = .init(gpa);
defer out.deinit();
try mermaid.renderTo(arena_state.allocator(), &out.writer, source, .{});
const bytes = out.written();
```

## Set options

`Options` is a plain value struct passed by copy. It has three fields: `measurer`, `theme`, and `limits`. `Limits` defaults to `max_source_bytes = 50_000`, `max_output_bytes = 4_000_000`, and `max_edges = 5_000`.

`Theme` is a value struct with Mermaid's default palette and spacing defaults. `Theme.show_background` defaults to true and emits a background rectangle. Set `Theme.show_background` to false to omit the root background rectangle. `Theme.background` still paints cutouts and gaps. `Theme.sceneBackground()` returns the nullable color that layouts put in `Scene.background`. `Theme.font_family` defaults to `"trebuchet ms", verdana, arial, sans-serif`.

```zig
var th = mermaid.theme.Theme.default;
th.show_background = false;
const opts: mermaid.Options = .{
    .theme = th,
    .limits = .{ .max_source_bytes = 1024, .max_edges = 100 },
};
```

To change text widths, set `Options.measurer` as shown in [Text measurement](#text-measurement).

## Handle errors

`renderTo` returns named errors for the shared pipeline: `error.SourceTooLong`, `error.OutputTooLong`, `error.InvalidFrontMatter`, `error.MalformedFrontMatter`, `error.UnknownDiagram`, and `error.ErrorDiagram`. Diagram modules propagate their own named errors, such as `error.InvalidSyntax`, `error.NegativeValue`, `error.ZeroTotal`, `error.NoSlices`, `error.InvalidPoint`, `error.InvalidScore`, `error.MissingAxis`, `error.MissingEffect`, `error.TooManyBits`, `error.TooManyStages`, `error.TooManyEdges`, `error.MultipleRoots`, `error.DuplicateFrameId`, `error.ExcludeLimit`, and `error.EdgeLimitExceeded`. `render` frees its arena and output on failure.

```zig
try std.testing.expectError(
    error.UnknownDiagram,
    mermaid.render(testing.allocator, "not a diagram", .{}),
);
```

## Determinism

The pipeline uses no randomness, global counters, or hash-map iteration order in output. `Scene` and `svg` use fixed attribute order and fixed number formatting. The same source and options produce identical bytes.

# Source text

`preprocess.run` cleans the source and returns a `Result`. It normalizes a leading UTF-8 BOM and CRLF or CR line endings to LF. The YAML parser handles block mappings, simple flow mappings and lists, quoted scalars, and comments. It skips block scalars and unknown keys, and returns `error.InvalidFrontMatter` on malformed input.

The preprocessor removes `%%{...}%%` directives and full-line `%%` comments from `text`. `with_comments` keeps the comment lines. The preprocessor rewrites double-quoted attribute values inside HTML tags to single quotes.

`Result` has fields `text`, `with_comments`, `title`, `frontmatter_line_offset`, `wrap`, `html_labels`, `show_sequence_numbers`, and `mirror_actors`. Slices borrow `source` or `arena`. Clean input takes a zero-allocation path and returns slices of `source`. `title` comes from frontmatter. The four flags report the last value from frontmatter or directives. `renderTo` draws `title` above the diagram.

## Preprocess the source

`preprocess.run(arena, source)` uses a 50,000-byte cap and returns `error.SourceTooLong` above it. `preprocess.runWithLimit(arena, source, max_len)` takes a caller-supplied cap. `renderTo` calls `runWithLimit` with `Options.limits.max_source_bytes`.

```zig
var arena_state: std.heap.ArenaAllocator = .init(gpa);
defer arena_state.deinit();
const pre = try mermaid.preprocess.run(arena_state.allocator(), source);
```

## Detect the type

`detect.detect(pre.text)` performs no allocation and returns a `Result`: `.diagram` with a `Kind`, `.error_diagram`, `.malformed_frontmatter`, or `.unknown`. The literal input `error` is the error diagram. A leading `---` left after preprocessing is malformed frontmatter. `renderTo` maps these cases to `error.ErrorDiagram`, `error.MalformedFrontMatter`, and `error.UnknownDiagram`. Detection trims ASCII whitespace and a leading UTF-8 BOM.

```zig
const kind = switch (mermaid.detect.detect(pre.text)) {
    .diagram => |value| value,
    else => return error.UnknownDiagram,
};
```

# Text measurement

`TextMeasurer` is the seam between label layout and font metrics. It holds a context pointer and a `measureFn` pointer with the signature `(?*anyopaque, []const u8, f32, Style) f32`. `TextMeasurer.width(text, size, style)` calls it. `Style` is a packed struct with `bold`, `italic`, `mono`, `sub`, `sup`, and `underline` flags.

## Supply a measurer

Set `Options.measurer` to use exact metrics from a loaded font or another source. The output bytes then follow that measurer.

```zig
fn measure(
    _: ?*anyopaque,
    text: []const u8,
    size: f32,
    _: mermaid.text.Style,
) f32 {
    return @as(f32, @floatFromInt(text.len)) * size * 0.5;
}

const measurer: mermaid.text.TextMeasurer = .{ .measureFn = measure };
const opts: mermaid.Options = .{ .measurer = measurer };
```

## Default metrics

`TextMeasurer.default` uses `text.defaultMeasure`, which adapts Pele's Arial advance tables. Printable ASCII 32 to 126 uses Arial regular or bold widths in thousandths of an em. Mono mode uses 600 units per glyph. Wide code points use 1000 units, or 1200 in mono. Other code points use 580 units, and DEL uses 580 in regular mode. Subscript and superscript divide the size by 1.2. Combining marks, joiners, and variation selectors have zero width. Italic and underline do not change width.

The default is deterministic, allocates nothing, and performs no font lookup, shaping, or kerning. Widths differ from Mermaid's Trebuchet MS.

```zig
const width = mermaid.text.TextMeasurer.default.width("Decision", 16, .{});
```

# Scene and SVG

## Build a scene

`Scene` holds `view_box`, `items`, `background`, `font_family`, `title`, and `desc`. `Scene.init(view_box)` uses an empty item list, a null background, the default font family `"trebuchet ms", verdana, arial, sans-serif`, and null title and desc. `Item` is a tagged union of `rect`, `ellipse`, `path`, and `text`. `Paint` holds `fill`, `stroke`, `stroke_width`, `dash`, `opacity`, `line_cap`, and `line_join`. `PathOp` has `move_to`, `line_to`, `quad_to`, `cubic_to`, `arc_to`, and `close`.

`Scene` and `Item` own no memory. Slice fields borrow their storage, so the layout that built the scene keeps those slices alive. A caller-composed scene does the same.

```zig
const box: mermaid.scene.Rect = .{ .x = 0, .y = 0, .w = 120, .h = 48 };
const items = [_]mermaid.scene.Item{
    .{ .rect = .{
        .rect = box,
        .radius = 5,
        .paint = .{
            .fill = .{ .r = 0xEC, .g = 0xEC, .b = 0xFF, .a = 1.0 },
            .stroke = .{ .r = 0x93, .g = 0x70, .b = 0xDB, .a = 1.0 },
        },
    } },
    .{ .text = .{ .pos = .{ .x = 60, .y = 24 }, .text = "scene" } },
};
var sc: mermaid.scene.Scene = .init(box);
sc.items = &items;
sc.background = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF, .a = 1.0 };
sc.title = "Example";
```

## Write SVG

`svg.write(scene, writer)` serializes a `Scene` to any `std.Io.Writer` with no allocator. It returns `Io.Writer.Error` or `error.InvalidGeometry`. It rejects a non-finite view box, a negative view box width or height, and any non-finite coordinate or size with `error.InvalidGeometry`.

The root `<svg>` carries `viewBox`, `width`, `height`, and `role="graphics-document document"`. `title` and `desc` become `<title>` and `<desc>`. A background color becomes a full-size `<rect>`. Items sit inside one `<g>` with `font-family` and `font-size="16"`. Labels are `<text>` elements. The writer emits no `<style>` block and no CSS classes.

Numbers have at most three decimal places, trailing zeros are trimmed, and `-0` never appears. Text and attribute values escape `&`, `<`, `>`, `"`, and `'`. `svg.writeNumber` and `svg.writeEscaped` expose the two primitives. Attribute order is fixed, so identical scenes produce identical bytes.

```zig
var buffer: [2048]u8 = undefined;
var writer: std.Io.Writer = .fixed(&buffer);
try mermaid.svg.write(&sc, &writer);
const bytes = writer.buffered();
```

# Diagram types

## Supported types

All 33 diagram kinds have a parser and a layout. The corpus test preprocesses, detects, and renders all 522 code blocks from the Mermaid 12.1.0 syntax docs, and checks that a second render produces identical bytes.

- Graph: `flowchart`, `swimlane`, `agentflow`, `block`, `class`, `state`, `er`, `usecase`, `requirement`, `c4`, `architecture`.
- Sequence and time: `sequence`, `gantt`, `git`, `timeline`, `journey`, `eventmodeling`.
- Charts, maps, and grids: `pie`, `quadrant`, `xychart`, `radar`, `sankey`, `treemap`, `wardley`, `venn`, `packet`.
- Trees, boards, and syntax: `mindmap`, `treeview`, `kanban`, `cynefin`, `railroad`, `ishikawa`, `info`.

The syntax authority is `mermaid@12.1.0` at commit `21f72f07ea22c0af48a3149c550654e80d8e40cb`. Layouts, theme, and pixels are this project's own. Some labels, fallback shapes, and edge routes differ from Mermaid 12.1.0. The project does not claim pixel or complete label parity across the 33 types. The shared layered layout engine is used by class, state, er, usecase, requirement, and agentflow. Flowchart has its own layered layout, and the other types have type-specific layouts.

## Use a diagram module

`render` and `renderTo` are the public path. `mermaid.diagrams` exposes the 33 per-diagram modules for in-repository tests and benchmarks. Each module has `parse`, `layout`, and `renderScene`. The model types and the `parse` and `layout` signatures differ per diagram. The entry points in `mermaid.diagrams` are not a stability promise.

# Developer CLI

## Run the developer CLI

The `mermaid` CLI is a developer example, not a shipped program. It links the lazy `cli` dependency and calls the public `mermaid.render` function with default options. `zig build cli` installs it at `zig-out/bin/mermaid`. `zig build run -- args` or `just render args` runs it.

```sh
zig build cli
zig-out/bin/mermaid diagram.mmd -o out.svg
zig-out/bin/mermaid < diagram.mmd > out.svg
```

`mermaid [-o PATH] [input]` reads `input`, or stdin when the argument is omitted or `-`, and writes SVG to stdout unless `-o` is given. `-o` and `--output` take a path, and `-h` and `--help` print usage. Exit status is 0 on success, 1 on a render or I/O error, and 2 on a usage error. Errors go to stderr.

## Rasterize with resvg

The SVG uses `<text>` with the font stack `"trebuchet ms", verdana, arial, sans-serif` and emits no `<style>` block. resvg 0.51.0 in the dev shell warns `No match for '"trebuchet ms", "verdana", "arial", sans-serif' font-family` and drops glyphs unless it gets a font file. The flake sets `MERMAID_TEST_FONT` to the pinned DejaVu Sans face. The test suite runs this command:

```sh
resvg \
  --use-font-file "$MERMAID_TEST_FONT" \
  --skip-system-fonts \
  --sans-serif-family 'DejaVu Sans' \
  --font-family 'DejaVu Sans' \
  diagram.svg diagram.png
```

Plain `resvg diagram.svg diagram.png` exits 0 with that warning and writes a PNG without text. `--use-font-file` supplies the face, `--skip-system-fonts` ignores installed fonts, and the two family flags map Mermaid's generic stack to the pinned face. The library never reads font files or looks up fonts. This step is only the raster check.

# Limits

## Source and output bounds

`renderTo` rejects a source longer than `Options.limits.max_source_bytes` (default 50,000) with `error.SourceTooLong`. It passes that limit to `preprocess.runWithLimit`, so raising the limit admits larger input. `preprocess.run` keeps a 50,000-byte cap. Use `preprocess.runWithLimit` for a different cap. `preprocess.run` and `preprocess.runWithLimit` return `error.InvalidFrontMatter` on malformed YAML frontmatter, and `renderTo` propagates it.

`renderTo` counts output bytes and returns `error.OutputTooLong` above `Options.limits.max_output_bytes` (default 4,000,000). `svg.write` returns `error.InvalidGeometry` for non-finite geometry or a negative view box width or height.

Relationship diagrams check `Options.limits.max_edges` (default 5,000). Flowchart and swimlane return `error.EdgeLimitExceeded`. Agentflow, architecture, block, c4, class, cynefin, er, eventmodeling, requirement, sankey, sequence, state, usecase, and wardley return `error.TooManyEdges`.

## Mermaid configuration

`preprocess.run` strips YAML frontmatter config, `themeVariables`, and `%%{...}%%` directives. It extracts `title`, `wrap`, `html_labels`, `show_sequence_numbers`, and `mirror_actors`. `renderTo` draws `title` above the diagram and widens the view box to fit it. It sets `<title>` when the diagram has no accessibility title. The four flag fields do not reach layout, so sequence wrapping, numbering, and actor mirroring use the fixed defaults.

Every diagram uses `Options.theme`. Frontmatter config and `themeVariables` are not read. `Options.theme.show_background = false` omits the root background rectangle.

## Layout and text

Layouts and geometry are this project's own. Some labels, edge routes, arrowheads, fallback shapes, and text widths differ from Mermaid 12.1.0. The project does not claim pixel or complete label parity across the 33 types. `Theme` is a value struct with the default Mermaid palette and spacing. There is no CSS-variable theming. `Theme.sceneBackground()` returns null when `show_background` is false.

Text is measured by `Options.measurer` and nothing else. The default uses Arial advance tables for printable ASCII and fixed widths for other code points. It does not load font files, shape text, or apply kerning, and it differs from Mermaid's Trebuchet MS widths.

## What is not emitted

The SVG contains `<text>` labels, not HTML in `foreignObject`. Links (`<a>`), tooltips, click callbacks, and animation metadata are not emitted. `click` statements parse into models and carry no geometry. `accTitle` and `accDescr` become the scene `title` and `desc` where a diagram supports them.

## Per-type bounds

- `flowchart`: per-subgraph direction is stored and not applied. `click` links, callbacks, and tooltips parse and are not emitted. Several shapes fall back to rectangles.
- `pie`: charts are full pies. `donutHole`, `textPosition`, and `highlightSlice` are ignored. Empty input returns `error.NoSlices`, a zero total returns `error.ZeroTotal`, and a negative value returns `error.NegativeValue`.
- `packet`: rows are fixed at 32 bits ascending. `bitsPerRow`, `bitOrder`, and `showBits` are ignored. More than 4,096 bits or 128 rows returns `error.TooManyBits`.
- `wardley`: more than 32 evolution stages returns `error.TooManyStages`. Frontmatter config such as `showGrid` is ignored.
- `gantt`: dates are UTC only. Missing dates default to the Unix epoch. `todayMarker` is never drawn. The scheduler allows 200,000 day checks for exclusions per task and 1,000,000 per chart. Each visit to a date counts, even if another task checked it. If a task needs a check beyond either limit, the scheduler returns `error.ExcludeLimit`.
- `radar`: curves render as straight closed polygons. A missing axis returns `error.MissingAxis`. Frontmatter config is ignored.
- `mindmap`: layout is a left-to-right tree. Multiple roots return `error.MultipleRoots`. `::icon(...)` and `:::class` are stored and not drawn.
- `ishikawa`: a bare header or missing effect returns `error.MissingEffect`.
- `eventmodeling`: duplicate frame ids return `error.DuplicateFrameId`.
