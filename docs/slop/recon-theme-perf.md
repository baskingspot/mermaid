# Theme, text metrics, and performance tooling reconnaissance

Reconnaissance for baskingspot/mermaid, 2026-12-26. Theme variables, text-measurement references, and benchmark tooling for the renderer.

Repo: `/Users/matt/code/baskingspot/mermaid` (scaffold: `src/root.zig` only; `build.zig` has no testingx dep yet).
Inputs read: `AGENTS.md`, `docs/slop/design.md`, `docs/slop/references.md`, `THIRD_PARTY.md`, all `corpus/official/*`, `../testingx`, `../stdx`.
Fetched references were recon scratch files, not kept in the repo (see §2, §3); nothing in the repo was modified.

---

## 1. Theme & visual spec

### 1.1 Fonts and root SVG

All `corpus/official/*_official.svg` root CSS:

- `font-family: "trebuchet ms", verdana, arial, sans-serif;` (exact string in CSS: `"trebuchet ms",verdana,arial,sans-serif`; `theme-default.js` has spaces: `'"trebuchet ms", verdana, arial, sans-serif'`).
- `font-size: 16px;` `fill: #333;`
- Root attrs: `width="100%"`, `style="max-width: <viewBox width>px; background-color: white;"`, `role="graphics-document document"`. `background-color: white` is added by renderer, not theme `background` (`#f4f4f4`).
- HTML labels (all node/edge labels in classic look): `foreignObject` with `height="24"` for one line at 16px => line-height `1.5` (24px/line); `style="display: table-cell; white-space: nowrap; line-height: 1.5; max-width: 200px; text-align: center;"`, `text-anchor: middle`. Two-line/markdown wraps at 200px in the SVG (schema `wrappingWidth` default is 120; SVG evidence is `max-width: 200px`).
- Root `<style>` is per-file and includes all theme rules. `#my-svg :root{--mermaid-font-family:"trebuchet ms",verdana,arial,sans-serif;}` only in sequence files.

ViewBoxes (all files):

| file               | viewBox                                        | max-width |
| ------------------ | ---------------------------------------------- | --------- |
| class_basic        | `0 0 160.0625 318`                             | 160.062px |
| flowchart_basic    | `-0.0000019073486328125 0 537.85498046875 144` | 537.855px |
| flowchart_edges    | `0 0 338.953125 694`                           | 338.953px |
| flowchart_labels   | `0 0 1064.453125 84`                           | 1064.45px |
| flowchart_shapes   | `0 0 192.796875 1083.7371826171875`            | 192.797px |
| flowchart_styles   | `0 0 280.265625 174`                           | 280.266px |
| flowchart_subgraph | `0 0 640.296875 140`                           | 640.297px |
| sequence_basic     | `-50 -10 450 259`                              | 450px     |
| sequence_frames    | `-50 -10 650 495`                              | 650px     |
| state_basic        | `0 0 176.5625 234`                             | 176.562px |

### 1.2 Mermaid default theme variables (theme-default.js, fetched at pinned mermaid commit)

Source: mermaid@12.1.0 `21f72f07ea22c0af48a3149c550654e80d8e40cb`, `packages/mermaid/src/themes/theme-default.js` and `theme-base.js` (base variable names; default theme overrides), read from the recon scratch files (not kept in the repo). Concrete defaults:

- `background = 'white'` (base starts `#f4f4f4`, default sets white), `primaryColor = '#ECECFF'`, `secondaryColor = '#ffffde'`, `tertiaryColor = adjust(primaryColor,{h:-160})` (used only where a chart uses tertiary).
- `mainBkg = '#ECECFF'`, `border1 = '#9370DB'`, `border2 = '#aaaa33'`, `lineColor = '#333333'`, `arrowheadColor = '#333333'`, `textColor = '#333'`, `primaryTextColor = invert(primaryColor) = '#131300'`, `secondaryTextColor = invert('#ffffde') = '#000021'`, `secondaryBorderColor = mkBorder(secondaryColor, darkMode)`, `labelBackground = 'rgba(232,232,232, 0.8)'`.
- `fontFamily = '"trebuchet ms", verdana, arial, sans-serif'`, `fontSize = '16px'`, `radius = 5`, `strokeWidth = 1`.
- Flowchart aliases: `nodeBkg = mainBkg (#ECECFF)`, `nodeBorder = border1 (#9370DB)`, `clusterBkg = secondBkg (#ffffde)`, `clusterBorder = border2 (#aaaa33)`, `defaultLinkColor = lineColor (#333333)`, `titleColor = textColor (#333)`, `edgeLabelBackground = labelBackground (rgba(232,232,232, 0.8))`.
- Sequence aliases: `actorBorder = border1 (#9370DB)`, `actorBkg = mainBkg (#ECECFF)`, `actorTextColor = 'black'`, `actorLineColor = actorBorder`, `signalColor = signalTextColor = textColor (#333)`, `labelBoxBkgColor = actorBkg`, `labelBoxBorderColor = actorBorder`, `labelTextColor = loopTextColor = actorTextColor (black)`, `noteBorderColor = border2 (#aaaa33)`, `noteBkgColor = '#fff5ad'`, `noteTextColor = actorTextColor (black)`, `activationBorderColor = '#666'`, `activationBkgColor = '#f4f4f4'`, `sequenceNumberColor = 'white'`, `rectBkgColor = tertiaryColor`.
- Misc: `labelColor = 'black'`, `errorBkgColor = '#552222'`, `errorTextColor = '#552222'`, `noteFontWeight/fontWeight = 'normal'`, `clusterBkg` later overwritten to `'#FBFBFF'` in constructor (note: SVG uses `#ffffde` from alias path). `stateBkg = mainBkg`, `altBackground = '#f0f0f0'` (base uses tertiary), `compositeBackground = background`, `specialStateColor = lineColor`, `transitionColor = lineColor`.

### 1.3 Values actually present in SVG style blocks (concrete)

Flowchart (identical boilerplate in `flowchart_basic/edges/labels/shapes/styles/subgraph_official.svg`):

- `.error-icon { fill:#552222 }`, `.error-text { fill:#552222; stroke:#552222 }`.
- `.edge-thickness-normal { stroke-width:1px }`, `.edge-thickness-thick { stroke-width:3.5px }`, `.edge-thickness-invisible { stroke-width:0; fill:none }`.
- `.edge-pattern-solid { stroke-dasharray:0 }`, `.edge-pattern-dashed { stroke-dasharray:3 }`, `.edge-pattern-dotted { stroke-dasharray:2 }`.
- `.marker { fill:#333333; stroke:#333333 }`, `.marker.cross { stroke:#333333 }`, `.arrowheadPath { fill:#333333 }`.
- `.edgePath .path { stroke:#333333; stroke-width:2.0px }` (legacy selector; actual g is `edgePaths`), `.flowchart-link { stroke:#333333; fill:none }`.
- `.label { font-family:...; color:#333 }`, `.label text, span { fill:#333; color:#333 }`, `.nodeLabel/.edgeLabel` inherit 16px.
- `.node rect, circle, ellipse, polygon, path { fill:#ECECFF; stroke:#9370DB; stroke-width:1px }`.
- `.cluster rect { fill:#ffffde; stroke:#aaaa33; stroke-width:1px }`; cluster label `fill:#333`.
- `.edgeLabel { background-color:rgba(232,232,232, 0.8); text-align:center }`; `.edgeLabel rect { opacity:0.5; background-color:rgba(232,232,232, 0.8); fill:rgba(232,232,232, 0.8) }`; `.labelBkg { background-color:rgba(232, 232, 232, 0.5) }` (actual label div uses class `labelBkg`, so 50% grey bg dominates; edge-label foreignObject has zero padding around text).
- `.flowchartTitleText { font-size:18px; fill:#333 }`.
- Tooltip (CSS only): `font-size:12px; background:hsl(80, 100%, 96.2745098039%); border:1px solid #aaaa33; border-radius:2px; padding:2px; max-width:200px`.
- Animation-only: `.edge-animation-slow/fast { stroke-dasharray:9,5!important; stroke-dashoffset:900; ... }` (ignore for static render).

Flowchart geometry (`flowchart_basic`, `flowchart_edges`, `flowchart_labels`, `flowchart_shapes`, `flowchart_styles`, `flowchart_subgraph`):

- Rect node: e.g. `flowchart_edges` A label width 35.578125, rect `x=-47.789 y=-27 width=95.578125 height=54` -> width = label + 60 (30 px each side), height = 24 + 30 (15 px each side). Confirmed by `flowchart_styles` Beta label 32.921875 -> rect 92.921875 x 54, Delta 37.359375 -> 97.359375 x 54. `flowchart_labels` A 40.90625 -> 100.90625 x 54.
- Polygon/special shapes (`flowchart_basic`, `flowchart_shapes`): height 39 (= 24 + 15). Examples from `flowchart_shapes`: subroutine polygon w=100.390625 h=39 for label 77.390625 (+23); parallelogram w=133.21875 h=39 for label 98.71875 (+34.5), other parallelogram 155.453125 for 120.953125; trapezoid 105.0625 for 70.5625; trapezoid-alt 149.796875 h=54 for 92.796875; hexagon/diamond `flowchart_basic` B diamond points span 115.359375 for label 61.359375; cylinder width label+15 (73.6875 for 58.6875), ellipse caps ry 9.2718, total height ~67; circle diameter label+15 (r=27.945 for label 40.89); stadium height 39 (±19.5).
- Node border stroke: CSS 1px; class/state rough paths use explicit `stroke-width="1.3"`; state start/end circles etc. below.
- Spacing config (Mermaid schema `config.schema.yaml`, read from the recon scratch files): flowchart `diagramPadding=8`, `nodeSpacing=50`, `rankSpacing=50`, `curve='basis'`, `padding=15` (new experimental renderer only), `wrappingWidth=120`, `minNodeWidth=120`. Observed:
  - `flowchart_subgraph`: cluster GroupA rect x=8 y=8 w=279.59375 h=124, GroupB x=337.59375 y=8 w=294.703125 h=124; viewBox 640.296875x140 -> 8 px diagram padding on all sides; gap between clusters = 50 (287.59375 -> 337.59375); node gap within cluster = 50 (A1 right 123.25 -> A2 left 173.25); cluster padding around nodes = 25 left/right and 35 top/bottom (nodes y 43..97 inside cluster 8..132; title label at y=8, height 24); cluster rect has no `rx` (classic look sharp corners).
  - `flowchart_edges`: rect nodes h=54, centers y=35,139,243,... => rank center spacing 104 = 54 + 50 gap (rankSpacing 50).
  - `flowchart_basic` edge paths are cubic Bezier: `M67.027,72.5 L71.11,72.417 C75.194,72.333,83.36,72.167,90.944,72.083 C... L112.527,72` — d3 `curveBasis` output (`M` + `L` + `C` segments), matching `curve: 'basis'`.
- Arrow markers (flowchart, `flowchart_edges_official.svg`):
  - `pointEnd`: viewBox `0 0 10 10`, refX 5 refY 5, markerWidth/Height 8, `markerUnits="userSpaceOnUse"`, `orient="auto"`, path `M 0 0 L 10 5 L 0 10 z`, style `stroke-width: 1; stroke-dasharray: 1, 0`.
  - `pointStart`: refX 4.5, 8x8, path `M 0 5 L 10 10 L 10 0 z`.
  - `circleEnd/Start`: 11x11, refX 11 / -1, circle cx5 cy5 r5.
  - `crossEnd/Start`: viewBox `0 0 11 11`, refX 12 / -1, refY 5.2, 11x11, path `M 1,1 l 9,9 M 10,1 l -9,9`, stroke-width 2.
  - `marker-end="url(#...pointEnd)"` on paths; bidirectional has `marker-start` + `marker-end`.
  - For our renderer: explicit arrowhead paths (no `<marker>` IDs), sizes above are the target geometry. Edge stroke widths actual CSS 1px normal / 3.5px thick / 1px invisible(0); sequence message lines use 1.5 CSS / 2 inline attrs; class relation 1; state edges 1.
- Dash patterns: solid `0`, dashed `3`, dotted `2`; user `flowchart_styles.mmd` linkStyle `stroke-dasharray:5 5` appears inline twice (`stroke:#ff0;stroke-width:4;stroke-dasharray:5 5;fill:none`).

Sequence (`sequence_basic_official.svg`, `sequence_frames_official.svg`):

- Actor box: `rect width=150 height=65 rx=3 ry=3`, inline `fill="#eaeaea" stroke="#666"` (template attrs). CSS `.actor { stroke:hsl(259.6261682243, 59.7765363128%, 87.9019607843%); fill:#ECECFF }` — CSS class overrides presentation attrs in browsers; report both. Actor text: `fill:black`, `font-size:16px; font-weight:400`, `dominant-baseline:central; alignment-baseline:central`, `text-anchor:middle`; actor centers 200 apart (x=75,275,475), gap between boxes 50 (actorMargin 50).
- Lifeline: `<line class="actor-line 200" stroke-width="0.5px" stroke="#999">`, CSS `.actor-line { stroke:hsl(259.6261682243, 59.7765363128%, 87.9019607843%) }`; runs from y=65 (top box bottom) to y=173 (bottom box top).
- Messages: `messageLine0` solid `stroke:#333; stroke-width:1.5` (class) with inline `stroke-width="2"`, path line x from actor center+~1 to other center-~4 (e.g. x1=76 x2=271 for centers 75/275); `messageLine1` dashed `stroke-dasharray:2,2` CSS but inline `style="stroke-dasharray: 3, 3; fill: none;"` (3,3 rendered). Message text 16px weight 400, `dy="1em"`, centered; vertical message spacing 44px between baselines (y=109,153 in basic; frames 111,157,201,...).
- Arrowhead marker: `id="arrowhead"` `refX=7.9 refY=5`, `markerUnits=userSpaceOnUse`, `markerWidth=12 markerHeight=12`, `orient=auto-start-reverse`, path `M -1 0 L 10 5 L 0 10 z` (no fill attr -> marker inherits `.marker` fill #333333? sequence CSS has `.marker{fill:#333333}` in common block; line stroke #333).
- Frames/loops: four `loopLine` lines forming rect (e.g. x 64,290 / y 211,389), CSS `.loopLine { stroke-width:2px; stroke-dasharray:2,2; stroke:hsl(259.6261682243, 59.7765363128%, 87.9019607843%) }`; section divider line `style="stroke-dasharray: 3, 3;"`; label tab polygon `points="64,211 114,211 114,224 105.6,231 64,231"` class `labelBox` (CSS fill #ECECFF, stroke hsl lavender); `labelText` 16px weight 400 fill black; `loopText` fill black 16px (`[success]` at x=202 y=229). Frame label tab size 50x20 with 6.4px chamfer.
- Notes (CSS only, no note in official mmd): `.note { stroke:#aaaa33; fill:#fff5ad }`, `.noteText { fill:black }`.
- Activation: `<rect class="activation0" width=10 fill="#EDF2AE" stroke="#666">` inline, CSS `.activation0 { fill:#f4f4f4; stroke:#666 }` (CSS wins).
- Config defaults (schema): `activationWidth=10`, `diagramMarginX=50`, `diagramMarginY=10`, `actorMargin=50`, `width=150`, `height=65`, `boxMargin=10`, `boxTextMargin=5`, `noteMargin=10`, `messageMargin=35`, `mirrorActors=true`, `bottomMarginAdj=1`, `rightAngles=false`, `showSequenceNumbers=false`, `actorFontSize=14`, `messageFontSize` (defaults in schema 14/12 etc.) — but rendered SVG uses 16px actor/message text and 44px message baseline gap; viewBox `-50 -10` confirms 50/10 margins and 11 bottom pad (content bottom 238 vs viewBox bottom 249 in basic).
- Frames spacing: frame x1 = min actor center - 11, x2 = max actor center + 15 (e.g. centers 75..275 -> 64..290); label box 50x20.

State (`state_basic_official.svg`):

- Common error/marker/edge CSS as flowchart. `.edge-thickness-normal` etc. same.
- `g.stateGroup text { fill:#9370DB; stroke:none; font-size:10px }`, `g.stateGroup rect { fill:#ECECFF; stroke:#9370DB }`, `.stateGroup .composit { fill:white }`, `.alt-composit { fill:#e0e0e0 }`, `.state-title { font-weight:bolder; fill:#131300 }`, `.stateGroup line { stroke:#333333; stroke-width:1 }`.
- State nodes: `.node rect { fill:#ECECFF; stroke:#9370DB; stroke-width:1px }`, `.statediagram-state rect.basic { rx:5px; ry:5px }`, `.statediagram-state .divider { stroke:#9370DB }`, `.statediagram-state rect.divider { stroke-dasharray:10,10; fill:#f0f0f0 }`.
- Labels: `.nodeLabel, .cluster-label { color:#131300 }`, `.stateLabel .box { stroke:none; stroke-width:0; fill:#ECECFF; opacity:0.5 }`, `.stateLabel text { fill:#131300; font-size:10px; font-weight:bold }`. Observed node label foreignObject h=24 (16px), node rect path h=40 (±20) e.g. Idle label width 25.796875, Active 43.578125, Waiting 52.765625; rect width = label + 60? Idle state path spans ±15.898 -> 31.7969, which is label 25.7969 + 6 (not 60) — state node uses padding ~3px horizontal? Actually path x ±15.898 for label 25.8 => +6 total; Active ±24.789 (49.578) for 43.578 => +6; Waiting ±29.383 (58.766) for 52.766 => +6. Height 40 = label 24 + 16. State node padding = 3 px horizontal, 8 px vertical (exact observed for state rects; rounded rx 5).
- Start/end: `.node circle.state-start { fill:#333333; stroke:#333333 }` r=7 (`state-root_start-0` circle r=7 width/height 14); `.node circle.state-end { fill:#9370DB; stroke:white; stroke-width:1.5 }`.
- Notes: `.state-note { stroke:#aaaa33; fill:#fff5ad }`, `.state-note text { fill:black; stroke:none; font-size:10px }`, `.statediagram-note rect { fill:#fff5ad; stroke:#aaaa33; stroke-width:1px; rx:0; ry:0 }`, `.note-edge { stroke-dasharray:5 }`.
- Clusters: `.statediagram-cluster rect { fill:#ECECFF; stroke:#9370DB; stroke-width:1px }`, `.statediagram-cluster rect.outer { rx:5px; ry:5px }`, `.inner { fill:white }`, alt `.inner { fill:#f0f0f0 }`.
- Special: `.statediagram .edgeLabel { color:red }`; marker `stateDiagram-barbEnd`: refX=19 refY=7 markerWidth=20 markerHeight=14 `markerUnits=userSpaceOnUse`, path `M 19,7 L9,13 L14,7 L9,1 Z` (concave barb). State edges are `curveBasis` cubic paths (`M28.898,22 L... C...`), class `edge-thickness-normal edge-pattern-solid transition`, stroke inherited #333333, marker-end barbEnd; label `start` foreignObject width 31.125 h=24.
- `.stateGroup .composit fill:white`, `.statediagram-state rect.basic rx 5`; `.statediagramTitleText { font-size:18px; fill:#333 }`.

Class (`class_basic_official.svg`):

- Node box: two paths; fill `#ECECFF`, outline path `stroke="#9370DB" stroke-width="1.3" stroke-dasharray="0 0"`; no rounding (sharp corners). Box `label-container` has `stroke="none" stroke-width="0" fill="#ECECFF"`.
- Labels: `.nodeLabel, .edgeLabel { color:#131300 }`, `.label text { fill:#131300 }`, `.classTitle { font-weight:bolder }`, `.label-group .label { font-weight: bolder }` for title, `g.classGroup text { fill:#9370DB; stroke:none; font-family:...; font-size:10px }`, `.classTitleText { text-anchor:middle; font-size:18px; fill:#333 }`, `.classLabel .box { stroke:none; stroke-width:0; fill:#ECECFF; opacity:0.5 }`, `.classLabel .label { fill:#9370DB; font-size:10px }`.
- Dividers/relations: `.divider { stroke:#9370DB; stroke-width:1 }`, `g.classGroup line { stroke:#9370DB; stroke-width:1 }`, `.relation { stroke:#333333; stroke-width:1; fill:none }`, edges are cubic basis paths.
- Observed sizes: Animal node w=144.0625 h=144 (x±72.03125, y±72); Dog w=53.359375 h=84 (x±26.6796875, y±42); title foreignObject widths 48.90625 / 29.359375; attr `+String name` fO width 95.609375 h=24; method `+eat()` 42.25 h=24. Edge label `inherits` fO width 51.578125 h=24, `.labelBkg` background `#ECECFF` (class override), `edgeLabel` transform. Class labels height 24 implies 16px for foreignObject rows; horizontal padding: Animal max line 95.609375, box 144.0625 => +48.45; Dog title 29.359375, box 53.359 => +24 (padding 12 each side for empty class?) — boxes are computed per class row structure, not a fixed formula; record as observed.
- Class markers: `aggregationStart/End`, `compositionStart/End` path `M 18,7 L9,13 L1,7 L9,1 Z` with refX 18 (start) / 1 (end), markerWidth 190/240 (start) and 20/28 (end), refY 7; `extensionStart` path `M 1,7 L18,13 V 1 Z` (hollow triangle), `extensionEnd` `M 1,1 V 13 L18,7 Z`; `dependencyStart` path `M 5,7 L9,13 L1,7 L9,1 Z` refX 6, `dependencyEnd` `M 18,7 L9,13 L14,7 L9,1 Z` refX 13; `lollipopStart/End` circle stroke black fill transparent cx7 cy7 r6 refX 13/1. `markerUnits` omitted => strokeWidth units by default (class markers scale with stroke width).
- `.error` etc common; `.edgeLabel .label rect { fill:#ECECFF }`, `.labelBkg { background:#ECECFF }`.

Opacity/corner summary:

- Only explicit `rx/ry` in corpus SVGs: sequence actor `3` (4 in basic, 6 in frames). All other corner rounding is in paths (`statediagram-cluster outer`, `rect.basic rx=5` CSS only; class/flowchart sharp paths; no flow cluster rx).
- Opacity: edgeLabel rect 0.5; labelBkg bg alpha 0.5; edgeLabel bg alpha 0.8; classLabel .box 0.5; stateLabel .box 0.5; state `.edgeLabel .label rect { fill:#ECECFF; opacity:0.5 }`; `pieOpacity 0.7` (not in corpus).

---

## 2. Text metrics

### 2.1 Files fetched

Recon scratch copies, not kept in the repo:

- `measurer.ts` — Pele `src/text/measurer.ts` @ `3a2f075ee0c3d914f0fad3545fc0f193693975ac` (159 lines)
- `metrics.ts` — Pele `src/text/metrics.ts` (6 lines; tables)
- `text_metrics.rs` — mermaid-rs-renderer `src/text_metrics.rs` @ `3726ccbffe0e8032361eb9668694b24f77858060` (343 lines, real-font path)
- `mmdr_text.rs` — mermaid-rs-renderer `src/layout/text.rs` (662 lines, contains `char_width_factor` calibrated fallback and `fallback_text_width`)
- `mmdr_unicode_width.rs` — `src/unicode_width.rs` (187 lines, CJK/emoji cluster classification)
- `mmdr_readme.md`, `tree.json`

### 2.2 Pele `metricsMeasurer` behavior (exact)

- Tables: two 95-entry arrays of Arial advance widths for printable ASCII 32..126, in thousandths of an em, packed as 2 base-36 digits per entry (190 chars). Unpack: `units[c-32] = parseInt(packed.substr(i*2, 2), 36)`. `B` (bold) or `R` (regular) selected by `Style.Bold`; italic ignored; no kerning/shaping.
- Style flags: `Bold=1, Italic=2, Mono=4, Sub=8, Sup=16, Underline=32`.
- Effective size: `eff = (style & (Sub|Sup)) ? size / 1.2 : size`.
- Per JS UTF-16 code unit `c`:
  - `c < 32` => skip (0) — note `\n`, `\r`, `\t` all zero width; callers split lines first.
  - `c < 127` => `mono ? 600 : table[c - 32]` (so DEL 0x7f falls through below, 580).
  - `isZeroWidth(c)` => 0: `0xAD`, `0x300..0x36F`, `0x200B..0x200F`, `0xDC00..0xDFFF` (low surrogate), `0xFE00..0xFE0F`, `0xFEFF`.
  - `isWide(c)` => `mono ? 1200 : 1000`: `0x1100..0x115F`, `0x2E80..0xA4CF`, `0xAC00..0xD7A3`, `0xF900..0xFAFF`, `0xFE30..0xFE4F`, `0xFF00..0xFF60`, `0xFFE0..0xFFE6`, `0xD800..0xDBFF` (high surrogate: pair contributes 1000 + 0 = 1em).
  - else => `mono ? 600 : 580`.
- Width = `(units * eff) / 1000` (linear in font size; no line-height inside measurer). Mono mode ignores the ASCII table (all 600/1200/600).
- No allocator needed after table unpack; Pele lazily unpacks to `Uint16Array` once.

Zig-ready tables (derived from Pele's `src/text/metrics.ts`; index 0 = ASCII 32 `' '`, index 94 = `'~'`):

```zig
pub const regular = [_]u16{
    278, 278, 355, 556, 556, 889, 667, 191, 333, 333,
    389, 584, 278, 333, 278, 278, 556, 556, 556, 556,
    556, 556, 556, 556, 556, 556, 278, 278, 584, 584,
    584, 556, 1015, 667, 667, 722, 722, 667, 611, 778,
    722, 278, 500, 667, 556, 833, 722, 778, 667, 778,
    722, 667, 611, 722, 667, 944, 667, 667, 611, 278,
    278, 278, 469, 556, 333, 556, 556, 500, 556, 556,
    278, 556, 556, 222, 222, 500, 222, 833, 556, 556,
    556, 556, 333, 500, 278, 556, 500, 722, 500, 500,
    500, 334, 260, 334, 584,
};
pub const bold = [_]u16{
    278, 333, 474, 556, 556, 889, 722, 238, 333, 333,
    389, 584, 278, 333, 278, 278, 556, 556, 556, 556,
    556, 556, 556, 556, 556, 556, 333, 333, 584, 584,
    584, 611, 975, 722, 722, 722, 722, 667, 611, 778,
    722, 278, 556, 722, 611, 833, 722, 778, 667, 778,
    722, 667, 611, 722, 667, 944, 667, 667, 611, 333,
    278, 333, 584, 556, 333, 556, 611, 556, 611, 556,
    333, 611, 611, 278, 278, 556, 278, 889, 611, 611,
    611, 611, 389, 556, 333, 611, 556, 778, 556, 556,
    500, 389, 280, 389, 584,
};
```

Notable values: space 278; digits all 556; `A` 667 `I` 278 `M` 833 `W` 944; lowercase `i/l` 222, `m` 833, `w` 722; `~` 584. Bold: space 278, digits 556, `A` 722, `M` 833, `W` 944, `i/l` 278.

### 2.3 mermaid-rs-renderer fallback (compare)

Two paths in mmdr:

1. Real font path `src/text_metrics.rs`: `fontdb` + `ttf-parser`, loads system fonts, caches face under `$XDG_CACHE_HOME|$HOME/.cache/mmdr/font-cache/<hash>.font|.meta`. ASCII fast path: `ascii_advances: [u16;128]` per face; `scale = font_size / units_per_em`; per byte: `'\n'` skipped, advance 0 -> `font_size * 0.56`, else `advance * scale`. Non-ASCII: skip `'\n'`; `consume_cluster` => Wide 1.0em / ZeroWidth 0; glyph advance if present; else CJK 1.0em; else `font_size * 0.56`; uses `HashMap<char, Option<u16>>` glyph cache and `advance_cache`. `measure_text_width` returns `Some(0.0)` for empty or `font_size<=0`.
2. `--fastText` / fallback path `src/layout/text.rs::fallback_text_width`: `char_width_factor(ch) * font_size`, calibrated against mermaid-cli default Trebuchet MS at 16px baseline. This is a _per-character factor table_, not a 95-entry packed table, and it has no bold variant:

```rust
' ' => 0.306,
'\\' | '.' | ',' | ':' | ';' | '|' | '!' | '(' | ')' | '[' | ']' | '{' | '}' => 0.321,
'A' 0.652, 'B' 0.648, 'C' 0.734, 'D' 0.723, 'E' 0.594, 'F' 0.575, 'G'|'H' 0.742,
'I' 0.272, 'J' 0.557, 'K' 0.648, 'L' 0.559, 'M' 0.903, 'N' 0.763, 'O' 0.754, 'P' 0.623,
'Q' 0.755, 'R' 0.637, 'S' 0.633, 'T' 0.599, 'U' 0.746, 'V' 0.661, 'W' 0.958, 'X' 0.655,
'Y' 0.646, 'Z' 0.621,
'a' 0.550, 'b' 0.603, 'c' 0.547, 'd' 0.609, 'e' 0.570, 'f' 0.340, 'g'|'h' 0.600,
'i' 0.235, 'j' 0.227, 'k' 0.522, 'l' 0.239, 'm' 0.867, 'n' 0.585, 'o' 0.574, 'p' 0.595,
'q' 0.585, 'r' 0.364, 's' 0.523, 't' 0.305, 'u' 0.585, 'v' 0.545, 'w' 0.811, 'x' 0.538,
'y' 0.556, 'z' 0.550,
'0' 0.613, '1' 0.396, '2' 0.609, '3' 0.597, '4' 0.614, '5' 0.586, '6' 0.608, '7' 0.559,
'8' 0.611, '9' 0.595,
'@' | '#' | '%' | '&' => 0.946,
_ if is_cjk_wide_char(ch) => 1.0,
_ => 0.568,
```

All other ASCII punctuation not listed (`"`, `'`, `*`, `+`, `-`, `/`, `<`, `=`, `>`, `?`, `^`, `_`, `` ` ``, `$`, `~`) falls to 0.568. CJK wide ranges in `unicode_width.rs` (note differs from Pele): `1100..11FF, 2E80..A4CF, A960..A97F, AC00..D7FF, F900..FAFF, FE10..FE1F, FE30..FE4F, FF01..FF60, FFE0..FFE6, 20000..2FA1F, 30000..323AF`; emoji-wide `2600..27BF | 1F000..1FAFF`; modifiers ZWJ U+200D, U+20E3, U+FE00..FE0F, U+1F3FB..1F3FF; regional-indicator pairs flags; keycap sequences; ZWJ/skin-tone clusters consumed as one `Wide` (1em); standalone modifiers `ZeroWidth`.

- `fallback_text_width` uses `consume_cluster` first (Wide 1.0, ZeroWidth 0), else `char_width_factor * font_size`; `average_char_width` in fast mode = `font_size * 0.56`; `measure_label_with_max_width` width = `max(longest_line_fallback_width, max_char_count * avg_char_width)` (guard), height = `lines.len * font_size * config.label_line_height` (`label_line_height` likely 1.5).
- `measure_label` clamps measuring size to `max(theme.font_size, 16.0)` (Mermaid baseline parity).
- Line splitting in mmdr: `split_lines` normalizes `$$...$$` math to plain text, replaces `<br/>` and `<br>` with `\n`, replaces literal `\\n` with `\n`, splits on `\n`, trims each line; wrapping `wrap_line` greedy by words, splits oversized word by chars, max width default from `max_label_width_chars * avg_char_width`.

Comparison Pele vs mmdr (units/em at 16px):

| char                | Arial regular (Pele)                 | mmdr fallback       | note                                            |
| ------------------- | ------------------------------------ | ------------------- | ----------------------------------------------- |
| space               | 0.278                                | 0.306               | Trebuchet space wider                           |
| A                   | 0.667                                | 0.652               |                                                 |
| I                   | 0.278                                | 0.272               |                                                 |
| M                   | 0.833                                | 0.903               | mmdr calibrated wider                           |
| W                   | 0.944                                | 0.958               |                                                 |
| a                   | 0.556                                | 0.550               |                                                 |
| i                   | 0.222                                | 0.235               |                                                 |
| m                   | 0.833                                | 0.867               |                                                 |
| digits 0-9          | 0.556 each                           | 0.396–0.614 each    | Pele/Arial tabular digits                       |
| `+` `-` `/` `?` `=` | Arial-specific (584/333/278/556/584) | 0.568 all (default) | mmdr table only calibrated selected punctuation |
| bold                | separate BOLD table                  | none                | mmdr fastText has no bold distinction           |

Recommendation for default: Pele table is the deterministic Arial fallback (matches `design.md` proposal), but Mermaid's default theme font is Trebuchet MS, so exact layout parity with `corpus/official` is better approximated by an mmdr-style calibrated table (or optionally compile both: `Arial` default, `TrebuchetCalibrated` alternate). Either way keep the seam so callers can inject real font metrics. Note Pele's `metrics.ts` is derived from Arial metrics (likely generated by `scripts/gen-metrics.mjs`; attribution required, see below).

### 2.4 License attribution to add to `THIRD_PARTY.md`

`corpus/LICENSES/pele-MIT.txt`: MIT, `Copyright (c) 2026 kepano`.
`corpus/LICENSES/mermaid-rs-renderer-MIT.txt`: MIT, `Copyright (c) 2026 mermaid-rs-renderer contributors`.
Add sections like:

```md
## Pele (text metrics)

- Repository: https://github.com/obsidianmd/pele
- Commit: 3a2f075ee0c3d914f0fad3545fc0f193693975ac (v1.13.0)
- License: MIT, `corpus/LICENSES/pele-MIT.txt` (Copyright (c) 2026 kepano)
- Files: `src/text/measurer.ts` and `src/text/metrics.ts` (Arial advance tables and width classification) adapted to `src/text/...` in this repo.

## mermaid-rs-renderer (fallback widths / Unicode classes)

- Repository: https://github.com/1jehuang/mermaid-rs-renderer
- Commit: 3726ccbffe0e8032361eb9668694b24f77858060
- License: MIT, `corpus/LICENSES/mermaid-rs-renderer-MIT.txt` (Copyright (c) 2026 mermaid-rs-renderer contributors)
- Files: `src/layout/text.rs` (`char_width_factor` calibrated table, line splitting/wrapping rules) and `src/unicode_width.rs` (wide/zero-width cluster rules) adapted to `src/text/...`.
```

The existing `Pele` section in THIRD_PARTY.md currently credits only corpus extraction; extend its "Files" line or add the second section. `mermaid-rs-renderer` section currently only credits `.mmd`/SVG files; extend it.

### 2.5 Proposed Zig `TextMeasurer` seam

Design goals: zero allocation default, byte-oriented ASCII fast path, UTF-8 fallback, optional caller-supplied exact metrics, no font files/C/deps. Use a small value struct with function pointer + context (one indirect call per label, not per char); if profiling shows overhead, layout can be generic over a comptime measurer type.

```zig
// src/text/metrics.zig
pub const Style = packed struct(u8) {
    bold: bool = false,
    italic: bool = false,
    mono: bool = false,
    sub: bool = false,
    sup: bool = false,
    underline: bool = false,
    _pad: u2 = 0,

    pub const bold_flag: u8 = 1; // matches Pele: Bold=1 Italic=2 Mono=4 Sub=8 Sup=16 Underline=32
};

pub const TextMeasurer = struct {
    ctx: ?*const anyopaque = null,
    measureFn: *const fn (ctx: ?*const anyopaque, text: []const u8, size: f32, style: Style) f32 = defaultMeasure,

    pub fn width(self: TextMeasurer, text: []const u8, size: f32, style: Style) f32 {
        return self.measureFn(self.ctx, text, size, style);
    }
    pub const default: TextMeasurer = .{};
};

// Built-in deterministic Arial table. No allocator; no global mutable state.
pub fn defaultMeasure(_: ?*const anyopaque, text: []const u8, size: f32, style: Style) f32 {
    const table = if (style.bold) &bold else &regular;
    const eff = if (style.sub or style.sup) size / 1.2 else size; // Pele SMALLER = 1.2
    var units: u32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b < 0x80) {
            i += 1;
            if (b < 32) continue;
            if (b == 127) { units += if (style.mono) 600 else 580; continue; }
            units += if (style.mono) 600 else table[b - 32];
        } else {
            const n = std.unicode.utf8ByteSequenceLength(b) catch { i += 1; continue; };
            const cp: u21 = std.unicode.utf8Decode(text[i .. i + n]) catch { i += 1; units += 580; continue; };
            i += n;
            if (isZeroWidth(cp)) continue;
            if (isWide(cp)) { units += if (style.mono) 1200 else 1000; continue; }
            // Pele counts UTF-16 surrogates: astral pair = high(wide 1000) + low(zero) = 1000.
            if (cp >= 0x10000) { units += if (style.mono) 1200 else 1000; continue; }
            units += if (style.mono) 600 else 580;
        }
    }
    return @as(f32, @floatFromInt(units)) * (eff / 1000.0);
}

fn isZeroWidth(c: u21) bool {
    return c == 0xAD or (c >= 0x300 and c <= 0x36F) or (c >= 0x200B and c <= 0x200F) or
        (c >= 0xFE00 and c <= 0xFE0F) or c == 0xFEFF;
}
fn isWide(c: u21) bool {
    return (c >= 0x1100 and c <= 0x115F) or (c >= 0x2E80 and c <= 0xA4CF) or
        (c >= 0xAC00 and c <= 0xD7A3) or (c >= 0xF900 and c <= 0xFAFF) or
        (c >= 0xFE30 and c <= 0xFE4F) or (c >= 0xFF00 and c <= 0xFF60) or
        (c >= 0xFFE0 and c <= 0xFFE6);
}
```

Notes:

- Pele's table only covers ASCII 32..126; keep the exact Pele behavior above (DEL 127 -> 580) if parity matters; alternatively treat 127 as 0 (Mermaid labels won't contain DEL).
- For faster hot loop, specialize `bold/mono` branches outside the loop (four comptime variants via `inline fn`) and keep `u32 units` accumulation; final multiply once. ASCII-only `text.len` check can pick a pure byte loop (no UTF-8 branch). No allocator, no lazy init.
- Line split seam: keep `text`/`metrics` free functions plus a measurer:

```zig
pub const Line = struct { text: []const u8, width: f32 }; // borrowed slices; caller owns storage
pub fn splitLines(text: []const u8, out: []Line, m: TextMeasurer, size: f32, style: Style) usize;
// or iterator: while (it.next()) |line| ...; splitting on '\n' only at this layer.
```

Preprocessing (`<br>`, literal `\n`, trim, markdown) belongs above `text` (parser/model), not in the measurer. Wrapping takes `max_width` (default 120 per schema / 200 per SVG HTML label), greedy word wrap with byte fast path; return count into caller slice or use a caller-provided buffer. Layout computes `line_height = size * 1.5` (24 at 16px) and block height = `lines * line_height`.

- Caller-supplied exact metrics: construct `.{ .ctx = @ptrCast(&my_font), .measureFn = myFontMeasure }` where `myFontMeasure` can call a font engine and cache widths; layout functions take `measurer: TextMeasurer` (default `TextMeasurer.default`). For deterministic output tests, pin the default measurer; if runtime measurer, document bytes depend on it.
- Keep the tables in `src/text/metrics.zig` (or `arial_metrics.zig`) with a header noting derivation and MIT attribution.

---

## 3. Performance tooling & plan

### 3.1 Environment / tools (checked)

- OS: Linux (NixOS) `7.3.7` aarch64; `zig version` = `0.17.1` (`/nix/store/...-zig-0.17.1.../bin/zig`).
- On PATH: `hyperfine` present, `zig` 0.17.1, `nix`, `curl` present.
- Missing on PATH: `perf`, `samply`, `valgrind`, `resvg`.
- `timeout 90 nix run nixpkgs#resvg -- --version` => **works**, prints `0.51.0`, exit 0 (cached). Use for visual rasterization/comparison; `nix run nixpkgs#valgrind`/`perf` can similarly be pulled if needed (valgrind exists in stdx's memcheck step via nix shell; not base PATH).
- `testingx` 0.6.0 has `--cycles` using `perf_event_open` syscalls directly (no `perf` binary); subject to `perf_event_paranoid`.
- `perfcounter.zig` metrics: cycles, instructions, and whatever PMU grants (reports `cycles/op`, `instructions/op`, `ipc`).

### 3.2 testingx benchmark API (exact, from `../testingx`)

`../testingx/build.zig`:

```zig
pub const BenchOptions = struct {
    name: []const u8 = "bench",
    module: *std.Build.Module,            // tx.module("testingx")
    root_source_file: std.Build.LazyPath, // bench/bench.zig with pub fn benchmarkMain
    imports: []const std.Build.Module.Import = &.{},
    target: ?std.Build.ResolvedTarget = null,
    optimize: std.builtin.OptimizeMode = .fast,
};
pub fn addBenchExe(b: *std.Build, options: BenchOptions) *std.Build.Step.Compile
pub fn addBench(b: *std.Build, options: BenchOptions) *std.Build.Step.Run
```

`addBench` = `b.addRunArtifact(addBenchExe(...))`; `addBenchExe` generates a main from `src/bench_main.zig` that calls `testingx.benchMain(root, init)`; root must expose `pub fn benchmarkMain(b: *testingx.B) !void`. `run.addPassthruArgs()` forwards `-- --benchtime=...`.
Suite API (from `src/bench.zig`):

- `b.add("Name", fn)` registers one; `b.addMod(mod)` discovers top-level `pub fn benchmark*(b: *testingx.B) !void` (names drop `benchmark` prefix).
- In a benchmark: `while (try b.loop()) { ... }`; `defer b.keepAlive(sink);`; `b.blackBox(value)`; `b.setBytes(n)`; `b.reportMetric(value, "unit")`; `b.run("sub", fn)` for sub-benchmarks; `b.reportAllocs()`.
- Flags: `--benchtime D` (default 1s) or `Nx`, `--count N`, `--filter P`, `--benchmem` (B/op, allocs/op), `--parallelism N`, `--jsonl`, `--cycles`, `--disasm=PATTERN`, `--config K=V`.
- **Allocation counting is built in**: `B.allocator` is `CountingAllocator` (counts `rawAlloc` calls and bytes cumulatively; frees do not decrement; `b.io` allocations also counted). The timed window records `allocs`/`bytes` deltas; `--benchmem` prints `B/op` and `allocs/op`. So write benchmarks that allocate through `b.allocator` (e.g. `var arena = std.heap.ArenaAllocator.init(b.allocator); defer arena.deinit();`) and `--benchmem` works automatically. Pre-create everything not measured (sink buffers, input) outside the loop; avoid I/O through `b.io` inside the timed loop unless intended.
- Output is Go benchfmt; `benchstat` can compare runs (`go install golang.org/x/perf/cmd/benchstat@latest`, not checked on PATH; `benchstat` absent likely — check `command -v benchstat`; can parse jsonl otherwise).

### 3.3 Proposed `build.zig` / `build.zig.zon` wiring (mirror stdx)

`build.zig.zon` dependency (same as stdx, lazy):

```zig
.dependencies = .{
    .testingx = .{
        .url = "https://baskingspot.dev/testingx/v0.6.0.tar.gz",
        .hash = "testingx-0.6.0-ib95-yaGAwC1_nvSTOk8ktbCgVfBtDAVTCjNKgXRxBeo",
        .lazy = true,
    },
},
```

`build.zig` (after existing test step and _before_ nothing else; keep `if (b.pkg_hash.len != 0) return;` guard):

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("mermaid", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    if (b.pkg_hash.len != 0) return; // consumer guard

    // test runner via testingx (optional now; stdx does this)
    const testingx_dep = b.dependencyLazy("testingx", .{ .target = target }) catch null;
    const test_runner: ?std.Build.Step.Compile.TestRunner = if (testingx_dep) |dep|
        .{ .path = dep.path("src/runner.zig"), .mode = .simple }
    else null;
    const tests = b.addTest(.{ .root_module = mod, .test_runner = test_runner });
    const run_tests = b.addRunArtifact(tests);
    run_tests.addPassthruArgs();
    b.step("test", "Run the unit tests").dependOn(&run_tests.step);

    // Bench hub: testingx is lazy and only fetched for the root build.
    if (b.lazyImport(@This(), "testingx")) |testingx| {
        const tx = testingx_dep orelse unreachable;
        // Bench suite needs a fast copy of our module. Sharing `mod` (Debug by
        // default) would measure safety-checked code against ReleaseFast baselines.
        const bench_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .fast,
        });
        const run_bench = testingx.addBench(b, .{
            .module = tx.module("testingx"),
            .root_source_file = b.path("bench/bench.zig"),
            .imports = &.{.{ .name = "mermaid", .module = bench_mod }},
            .target = target,
        });
        run_bench.addPassthruArgs();
        b.step("bench", "Run mermaid benchmarks").dependOn(&run_bench.step);

        // Stable profiling binary: zig build bench-bin -> zig-out/bin/bench
        const bench_bin = b.addInstallArtifact(testingx.addBenchExe(b, .{
            .module = tx.module("testingx"),
            .root_source_file = b.path("bench/bench.zig"),
            .imports = &.{.{ .name = "mermaid", .module = bench_mod }},
            .target = target,
        }), .{});
        b.step("bench-bin", "Install bench binary for profiling").dependOn(&bench_bin.step);
    }
}
```

`bench/bench.zig`:

```zig
const testingx = @import("testingx");
const mermaid = @import("mermaid");

const text_bench = @import("text_bench.zig");
const render_bench = @import("render_bench.zig");

pub fn benchmarkMain(b: *testingx.B) !void {
    try b.addMod(text_bench);
    try b.addMod(render_bench);
    try b.add("Render/flowchart_basic", benchmarkFlowchartBasic);
}

fn benchmarkFlowchartBasic(b: *testingx.B) !void {
    const src = @embedFile("../corpus/official/flowchart_basic.mmd");
    var out: [64 * 1024]u8 = undefined;
    var sink: usize = 0;
    defer b.keepAlive(sink);
    while (try b.loop()) {
        var arena = std.heap.ArenaAllocator.init(b.allocator);
        defer arena.deinit();
        var w: std.Io.Writer = .fixed(&out);
        try mermaid.renderTo(&w, b.blackBox(src), .{ .arena = arena.allocator() });
        sink +%= w.end;
    }
}
```

(Adjust to the actual render API; `@embedFile` needs the corpus paths included in `build.zig.zon` or use `b.path`/fixture; corpus currently not in `.paths`, so either copy small fixtures under `bench/fixtures/` or add `corpus/official/*.mmd` to package paths — do not modify corpus.) Each benchmark file follows stdx style: `const testingx = @import("testingx");` at top, `pub fn benchmarkX(b: *testingx.B) !void`, `defer b.keepAlive(sink)`.

`.bench-doc`/CI note: `zig build bench -- --benchtime=1s --count=5 --benchmem --filter='^Render/'`; `--cycles` for PMU; `--jsonl` for machine parsing. `benchstat old.txt new.txt` if installed; otherwise write a small parser or use testingx's benchfmt.

### 3.4 Proposed benchmark matrix and budgets

Micro (isolated seams, `--benchtime=1s`, `--benchmem`):

1. `Text/width/short` ("Decision", 16, regular), `Text/width/long` (~60 chars ASCII), `Text/width/utf8` (CJK + emoji + accented), `Text/width/bold`, `Text/width/mono`, `Text/width/minus` (control/dash handling); `Text/splitLines`; `Text/wrap/200px`; verify allocations/op = 0 for all text microbenchmarks.
2. `Scene/pushRect`, `Scene/pushPath`, `Scene/pushText`; `Svg/writeEscaped`, `Svg/writeNumber` (fixed buffer; 0 allocs).
3. `Parser/<type>` on each corpus doc example (flowchart 114, sequence 38, class/state from specs/docs); `Layout/<type>`; `Svg/<type>` writing a prebuilt scene.
   Macro (end-to-end, separate `Render/*` rows):

- `Render/official/<name>` for all 10 `corpus/official/*.mmd` (flowchart_basic, flowchart_edges, flowchart_labels, flowchart_shapes, flowchart_styles, flowchart_subgraph, sequence_basic, sequence_frames, class_basic, state_basic).
- `Render/docs/<type>` over all code blocks per type (throughput = rows/sec or bytes/s with `b.setBytes(len(src))`), plus synthetic scaling: `Render/flowchart/N10|N50|N100|N500` nodes/edges, `Render/sequence/N10|N50|N100` messages; cold vs warm (table is static, no cache to warm; wrap-level warm good).
- Allocation macro: `--benchmem` gives `B/op`, `allocs/op`; use arena in loop.
- Hardware: `--cycles` optional; `hyperfine` only for external CLI comparison (e.g. `hyperfine --warmup 5 './zig-out/bin/bench --benchtime=1000x --filter=...'`); resvg only for correctness rasterization, not perf.

Performance budget proposal (targets on this aarch64/ReleaseFast; calibrate after first run, record in CHANGELOG/bench docs; references are mmdr README claims from `references.md`: flowchart 1.49 ms, class 2.51 ms, state 2.04 ms, sequence 0.07 ms; `--fastText` tiny 1.32/1.23/1.09/1.16 ms; mermaid-cli ~2 s):

| row                                                          | budget (target)                                                  | concern threshold | rationale                                             |
| ------------------------------------------------------------ | ---------------------------------------------------------------- | ----------------- | ----------------------------------------------------- |
| `Render/official/flowchart_basic` (5 nodes/5 edges)          | ≤ 150 µs                                                         | > 1.0 ms          | beat mmdr fastText claim by ~8x; diagram is tiny      |
| `Render/official/flowchart_shapes` (11 nodes)                | ≤ 250 µs                                                         | > 1.5 ms          | shape path math + label measure                       |
| `Render/official/flowchart_labels` (6 nodes/6 edges, labels) | ≤ 200 µs                                                         | > 1.2 ms          | text + label placement                                |
| `Render/official/sequence_basic` (2 actors/2 msgs)           | ≤ 30 µs                                                          | > 0.2 ms          | beat mmdr 0.07 ms is stretch; parse+layout+write tiny |
| `Render/official/sequence_frames` (3 actors/frames)          | ≤ 60 µs                                                          | > 0.3 ms          | more text/frames                                      |
| `Render/official/class_basic`                                | ≤ 100 µs                                                         | > 0.5 ms          | 2 boxes + 1 edge                                      |
| `Render/official/state_basic`                                | ≤ 100 µs                                                         | > 0.5 ms          | 3 states + edges                                      |
| `Render/flowchart/N100`                                      | ≤ 3 ms                                                           | > 10 ms           | linear-ish layout; catch O(n²)                        |
| `Render/flowchart/N500`                                      | ≤ 25 ms                                                          | > 100 ms          | stress                                                |
| `Text/width` ASCII 1 label                                   | ≤ 20 ns                                                          | > 100 ns          | 95-entry table, no alloc                              |
| `Text/width` 60 ASCII                                        | ≤ 60 ns                                                          | > 200 ns          | ~1 ns/byte target                                     |
| `Text/width` 16-byte UTF-8                                   | ≤ 100 ns                                                         | > 500 ns          | fallback                                              |
| allocations `Text/*`                                         | 0 allocs/op                                                      | any > 0           | no allocator in text                                  |
| allocations `Scene/*`, `Svg/*`                               | 0 allocs/op                                                      | any > 0           | design: no allocator in scene/svg                     |
| allocations `Render/*`                                       | ≤ 4 allocs/op, ≤ 16 KiB for tiny; ≤ 16 allocs, ≤ 128 KiB at N500 | > 2x              | arena chunks only; no per-node alloc                  |
| throughput docs suite                                        | report rows/s and B/s from `setBytes`                            | regress >10%      | track trend                                           |

Phase breakdown targets (for tiny diagrams where fixed overhead dominates; measure by separate parse/layout/write benchmarks and subtract):

- parse: ~25–35% of total; layout: ~40–55%; svg write: ~15–25% (write is constant-heavy for tiny). For N500 layout should dominate (>70%) and be near-linear; parser should be O(bytes). Record `parse-ns`, `layout-ns`, `write-ns` via separate benchmarks or `reportMetric` and fail CI if layout scaling is superlinear (>1.5x per 2x nodes).

### 3.5 Allocation counting and phase measurement in Zig 0.17

- Built-in: use `b.allocator` in benchmarks (testingx wraps it in `CountingAllocator`; counts `rawAlloc` calls and requested bytes; frees don't decrement; `--benchmem` prints `allocs/op` and `B/op`). Build arena on `b.allocator` inside the loop; `defer arena.deinit()`. Caveat: arena growth allocations are counted (that is desirable: it measures chunks), and any `b.io` writes in the loop add allocations — use `std.Io.Writer.fixed(&buf)` to avoid.
- Custom counting allocator (for per-phase allocation breakdown or assigning to `b.reportMetric`): copy the pattern from `../testingx/src/bench.zig:412` (`CountingAllocator` with `alloc: Allocator.VTable`, `rawAlloc` increments `allocs` + `bytes`, `rawResize/rawRemap` add growth, `rawFree` no-op for counting). Or use `std.heap.DebugAllocator(.{ .enable_memory_limit = true })` (Zig 0.17.1) for leak/UAF checking in tests and `total_requested_bytes` (with `deinit` leak report), and `std.heap.SafeAllocator` (`std/heap/SafeAllocator.zig`; guarantees leak report at `deinit`, double-free/UAF detection, canary) for debug/CI memory-safety tests — neither is a fast per-op counter, so keep them out of ReleaseFast benchmark runs.
- Zero-allocation enforcement test: call render with an allocator that fails (`std.testing.failing_allocator`) for text/scene/svg functions, or assert `CountingAllocator.allocs() == 0` around scene/svg/text calls.
- Phase timing without distorting release builds: don't instrument library code with timers. Expose the layers publicly (as design specifies: `text`, `scene`, `svg`, parser, layout, `render`) and benchmark layers separately:
  - `Parse/<type>`: parser only into preallocated arena, no layout/write.
  - `Layout/<type>`: pre-parsed model/time layout only into scene.
  - `Write/<type>`: pre-built scene -> fixed writer.
  - Full `Render` = sum + glue; cross-check full ≈ parse+layout+write within noise.
  - If per-phase metrics needed in one run, call `testingx.Timer` (`Timer.start(b.io)`, `.read()`) or `std.Io.Timer` around each phase and accumulate into locals, calling `b.reportMetric(total_ns / n, "parse-ns")` after the loop (keep timer reads outside the hot loop only if you measure whole-loop per phase; inside-loop reads add clock overhead, so prefer separate benchmarks). For the few probes needed, compile a benchmark-only harness (`bench/` module, ReleaseFast) that links the public library; no timers/feature flags in library code. `--cycles` gives cycles/instructions/ipc without source changes.
- Comparing runs: `testingx` emits Go benchfmt; if `benchstat` is unavailable, `--jsonl` gives one JSON object per record; store baseline and compare with a tiny script. Set thresholds in CI (e.g., fail >10% regression on ns/op or any allocs/op increase).

### 3.6 Other gotchas

- `corpus/` is not in `build.zig.zon` `.paths`; `@embedFile("../corpus/...")` from `bench/` will fail for consumers unless paths are included or benchmark fixtures are copied into `bench/fixtures/` (allowed; do not edit `corpus/`). For the library package, keep benchmarks root-only behind the consumer guard.
- `testingx.addBench` defaults to `.fast`; if the suite imports `mod` built with default Debug, benchmarks measure Debug code. Create a `.fast` copy for benchmarks (stdx does exactly this; see `../stdx/build.zig:164-183`).
- The build runner's first configure pass with a lazy dependency returns null; keep all `testingx` uses inside `if (b.lazyImport(...))` / `if (testingx_dep) |dep|`, and verify with `rm -rf zig-pkg .zig-cache && zig build test`.
- `resvg` via `nix run nixpkgs#resvg` works here (`0.51.0`) but is not on PATH; visual diff scripts should invoke `nix run nixpkgs#resvg -- input.svg -o out.png` (or add to shell), not assume `resvg`.
- `perf`/`samply`/`valgrind` missing on PATH; use `testingx --cycles` and Timer first; add tools via nix shell only if needed. `hyperfine` is available for macro CLI timing.
- Mermaid CSS cascade note: presentation attributes (`fill="#eaeaea"`, `stroke="#666"`, `stroke-width="2"` on sequence lines/activation) lose to class rules in browsers; decide per layer whether to match _rendered_ values (CSS) or template attributes. The official SVGs include both; theme table above lists both.
- The corpus official SVGs were generated by mermaid.js with HTML labels (`foreignObject`); our renderer emits pure SVG `<text>` (no foreignObject), so exact glyph widths will differ; use the default text measurer consistently and test invariants (labels present/in viewBox), not pixel equality (`design.md` says structure/semantics, not pixels).

---
