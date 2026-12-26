# Flowchart parser and model reconnaissance

Reconnaissance for baskingspot/mermaid, 2026-12-26. Flowchart parser and model inventory for Mermaid 12.1.0.

Read-only study. No repository files modified. Sources: `corpus/mermaid-12.1.0/grammar/flowchart/flow.jison` (635 lines), `corpus/mermaid-12.1.0/specs/flowchart/*`, `corpus/mermaid-12.1.0/docs/flowchart-docs.json`, `corpus/official/flowchart_*.mmd`, `corpus/mermaid-12.1.0/suites/flowchart.mjs`, `docs/slop/design.md`, `docs/slop/references.md`, `AGENTS.md`. For behavior not fully visible in the corpus I read the pinned upstream `flowDb.ts` (mermaid `21f72f07ea…`) and Pele's `src/diagrams/flowchart/{parser,lexer}.ts` (`3a2f075…`) from a recon scratch checkout (not kept in the repo); no code copied into the repo.

---

## 1. Grammar shape and pipeline

Mermaid runs preprocessing **before** the Jison grammar. The grammar never sees frontmatter, directives, or `%%` comment lines. From `preprocess.ts` / `comments.ts` (upstream, read from a recon scratch checkout, not kept in the repo):

- Normalize `\r\n`/`\r` to `\n`.
- Rewrite double quotes inside HTML tags to single quotes: `/<(\w+)([^>]*)>/` (`preprocess.ts:11-23`). Relevant to `<div style="...">` labels.
- Extract YAML frontmatter (`--- ... ---`) and `%%{...}%%` directives; merge config; strip both from the text.
- `cleanupComments` = `text.replace(/^\s*%%(?!{)[^\n]+\n?/gm, '').trimStart()` (`diagram-api/comments.ts`). So only lines whose **first non-whitespace** chars are `%%` (and not `%%{`) are comments. A comment may be indented. A trailing `%% comment` after a statement is **not** stripped — it stays in the line and generally breaks the parse. `%%` inside a label is kept. A bare `%%` line (no trailing char) is not matched because of `[^\n]+`.
- `graphConfig` grammar expects the graph keyword then direction; `flow.jison:327-342`.

`start : graphConfig document` (`flow.jison:302-304`). `document` is a flat list of `line`s (`307-316`); `line : statement | SEMI | NEWLINE | SPACE | EOF` (`318-325`). Subgraphs recurse as `document … end` (see §7).

---

## 2. Header, direction, layout of source

### Keywords and first-graph rule

- `flowchart-elk`, `swimlane-beta`, `graph`, `flowchart` all lex to `GRAPH` **only when `yy.lex.firstGraph()` is true**; otherwise the rule returns no token (`flow.jison:116-119`). `firstGraph` flips false on the first match. `flowchart-elk` is accepted like `flowchart`.
- `swimlane-beta` is tested at `flow.spec.js:33-45` (`swimlane-beta LR;A-->B;` → direction LR, A→B).
- `graph` is only valid at the start. Node ids containing or bordered by keywords parse only when they are part of a longer `NODE_STRING` (e.g. `endpoint`, `sender`, `blend`, `monograph`, `default` at `flow.spec.js:47-81`) or after `_`/`.`/`-` (`flow-singlenode.spec.js:217-301`). Exact single-token keyword ids throw. `default`, `href`, `click`, `call` are the documented exceptions that may start an id (`flow-singlenode.spec.js:303-310`).

### Directions

- Lexer `dir` start-condition: `LR`, `RL`, `TB`, `BT`, `TD`, `BR`, `<`, `>`, `^`, `v` (`flow.jison:128-138`). If no direction, `<dir>(\r?\n)*\s*\n` emits `NODIR` (`128`), and the grammar sets `TB` (`flow.jison:330-331`).
- `graph >;` → LR, `graph <;` → RL, `graph ^;` → BT, `graph v;` → TB (`flow-arrows.spec.js:34-112`; mapping in `setDirection`, upstream `flowDb.ts:445-469`, which also maps `TD` → `TB`).
- `BR` exists in the lexer but is not remapped by `setDirection` (quirk; not exercised).
- Top-level syntax: `GRAPH DIR FirstStmtSeparator` where `FirstStmtSeparator : SEMI | NEWLINE | spaceList NEWLINE` (`flow.jison:332-333, 350-351`). Thus `flowchart TD`, `flowchart TD;`, `flowchart TD   \n` are valid. `graph` with no direction accepts `NODIR` (consumes blank line(s)); `flowchart\nA-->B` works (`flow-md-string.spec.js:18`).
- Leading spaces/newlines before the header are allowed: `graphConfig : SPACE graphConfig | NEWLINE graphConfig` (`flow.jison:327-329`). **Docs example 95 starts with 4 spaces** (`    flowchart LR`), so preprocessing/detection must not assume column 0.
- A `direction X` statement inside a subgraph (or anywhere) is lexed by whole-line rules `.*direction\s+(TB|BT|RL|LR|TD)[^\n]*` (`flow.jison:140-144`) and produces `{stmt:'dir', value:…}` (`622-633`). Because of the leading `.*`, any line containing `direction TB` anywhere is consumed as a direction token — a known lexer quirk. Last direction wins (`flow-direction.spec.js:49-65`).

### Semicolons and blank lines

- `separator : NEWLINE | SEMI | EOF` (`flow.jison:394`). Every statement consumes exactly one separator. Standalone `;` lines are `line : SEMI`; blank lines are `line : NEWLINE`; whitespace-only lines are `line : SPACE` (`318-324`). Multiple `;` after a statement are tolerated because the extra `;` becomes a line.
- Statements may end at EOF with no newline (`flow-comments.spec.js:93-106`).
- Trailing spaces after a statement/vertex are accepted (`flow.spec.js:18-31`; `flow-arrows.spec.js:115-131`; `flow-singlenode.spec.js:50-60`). Pele preprocesses `}\s*\n` → `}\n` because Mermaid trims whitespace after a closing brace before parsing (`pele parser.ts:81-82`); relevant to `@{...}`/diamond lines with trailing spaces after `}`.

### Header examples in the 114 docs blocks

All 114 use `flowchart` (none use `graph`, `flowchart-elk`, or `swimlane-beta`). Directions: TD 59, LR 49, TB 5, RL 1; no BT. Five have frontmatter: blocks 0, 1, 3, 7, 102. Blocks 3 and 102 also carry `config: htmlLabels: false`.

---

## 3. Lexer states and token classes

Start conditions (`flow.jison:11-28`): `string`, `md_string`, `acc_title`, `acc_descr`, `acc_descr_multiline`, `dir`, `vertex` (unused), `text`, `ellipseText`, `trapText`, `edgeText`, `thickEdgeText`, `dottedEdgeText`, `click`, `href` (unused), `callbackname`, `callbackargs`, `shapeData`, `shapeDataStr`, `shapeDataEndBracket` (unused).

Key lexer rules:

| Construct                 | Rule / lines                                                                                                                                                      |
| ------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `accTitle: …`             | `accTitle\s*":"\s*`, value to EOL (`31-32`)                                                                                                                       |
| `accDescr: …`             | value to EOL (`33-34`)                                                                                                                                            |
| `accDescr { … }`          | multiline until `}` (`35-37`)                                                                                                                                     |
| `@{`                      | emits `SHAPE_DATA`, pushes `shapeData`; empty text (`41-43`)                                                                                                      |
| shapeData string          | `"` enters `shapeDataStr`; inside, newlines replaced by `<br/>`; `"` exits (`44-56`)                                                                              |
| shapeData raw             | everything except `}`, `"` emitted as `SHAPE_DATA` (`57-60`); `}` exits (`61-64`)                                                                                 |
| `call name(args)`         | `callbackname`/`callbackargs` states (`74-79`)                                                                                                                    |
| Markdown string ``"`…`"`` | ``["][`]`` pushes `md_string`, ``[^`"]+`` → `MD_STR`, ``[`]["]`` closes (`82-84`)                                                                                 |
| Quoted string `"…"`       | pushes `string`, `[^"]+` → `STR` (`85-87`)                                                                                                                        |
| Keywords                  | `style`, `default`, `linkStyle`, `interpolate`, `classDef`, `class`, `href`, `subgraph`, `end\b\s*`, link targets `_self/_blank/_parent/_top`, `click` (`88-126`) |
| `click <id>`              | `"click"[\s]+` enters `click`, id emitted as `CLICK` (`112-114`)                                                                                                  |
| Link id `x@`              | `[^\s"]+@(?=[^{"])` → `LINK_ID` (`146`) (note lookahead excludes `{`; so `A@{` is shape data, `A e1@-->` is edge id)                                              |
| Small tokens              | `NUM`, `#`→`BRKT`, `:::`→`STYLE_SEPARATOR`, `:`, `&`, `;`, `,`, `*` (`147-154`)                                                                                   |
| Normal links              | `\s*[xo<]?--+[-xo>]\s*` → `LINK`; `\s*[xo<]?--\s*` → `START_LINK` + `edgeText` state (`156-158`)                                                                  |
| Thick links               | same with `==` (`160-162`)                                                                                                                                        |
| Dotted links              | `\s*[xo<]?-?\.+-[xo>]?\s*`; start `\s*[xo<]?-\.\s*` (`164-166`)                                                                                                   |
| Invisible link            | `\s*~~~+\s*` → `LINK` in any state (`169`)                                                                                                                        |
| Ellipse                   | `(-` pushes `ellipseText`; `[-/\)][\)]` closes as `-)` (`171-173`)                                                                                                |
| Stadium                   | `([` / `])` (`175-176`)                                                                                                                                           |
| Subroutine                | `[[` / `]]` (`178-179`)                                                                                                                                           |
| Rect props                | `[\|` → `VERTEX_WITH_PROPS_START` (`181`)                                                                                                                         |
| Odd / asymmetric          | `>` pushes `text` and returns `TAGEND` (`183, 199-200`)                                                                                                           |
| Cylinder                  | `[(` / `)]` (`185-186`)                                                                                                                                           |
| Double circle             | `((( ` / `)))` (`188-189`)                                                                                                                                        |
| Traps                     | `[/`→`TRAPSTART`, `[\`→`INVTRAPSTART`; close `\]`→`TRAPEND`, `/]`→`INVTRAPEND`; interior excludes `\ [ ] ( ) { } /` (`191-196`)                                   |
| Tags / punctuation        | `<`, `>`, `^`, `\|`→SEP, `v`→DOWN, `*`, `#`, `&` (`199-206`)                                                                                                      |
| Node id chars             | ``[A-Za-z0-9!"#$%&'*+.`?\\_/]``, `-` unless followed by `> - .`, `=` unless `==`; one-or-more → `NODE_STRING` (`207-209`)                                         |
| Unicode id/label          | huge BMP letter ranges → `UNICODE_TEXT` (`211-272`)                                                                                                               |
| `text` state              | `\|`→PIPE, `(`→PS, `)`→PE, `[`→SQS, `]`→SQE, `{`→DIAMOND_START, `}`→DIAMOND_STOP; all push/pop state; other chars → `TEXT` excluding `[](){}\|"` (`274-285`)      |
| End                       | `"`, newline+, horizontal space, EOF (`287-290`)                                                                                                                  |

Notes:

- The lexer has no rule that emits `UNIT`, `PCT`, or `TESTSTR`, though the grammar references them (`flow.jison:472, 594`). They are effectively dead/never-produced tokens. `styleComponent` therefore accepts only tokens actually emitted (`NUM`, `NODE_STRING`, `COLON`, `SPACE`, `BRKT`, `STYLE`). `%` is inside `NODE_STRING`, so `font-size:50%` parses as `NODE_STRING`; `.` is in `NODE_STRING` (`border:1.5px`).
- `text` state excludes `"`, so a quote inside an unquoted label starts `string` state and produces `STR` where `text` expected → parse error (`flow-text.spec.js:514-529`: `got 'STR'`, nested `()` `got 'PS'`, unmatched `)` `got 'PE'`). Escaped `\"` in text also errors (`flow-text.spec.js:522-527`).
- Quoted labels can contain `()[]` and `{}`? Inside `string` state any chars except `"` are consumed as `STR`; nested quotes are a parse error (`flow-text.spec.js:529-533`). Newlines inside `STR` are not allowed because `[^"]+` in JS/Jison can cross newlines? In Jison lex regex, `[^"]` does include newlines; the lexer's string state can swallow newlines until closing quote. That is how multi-line quoted labels work in Mermaid/Pele (Pele `string` state).
- `#` in label text stays literal: docs 95 has `A["A double quote:#quot;"]` and `B["A dec char:#9829;"]` (raw `flowchart-docs.json` block 95); specs also check `#` node ids (`flow-singlenode.spec.js:37`). Don't decode `#…;` in the parser.

---

## 4. Statements

`statement` (`flow.jison:367-392`):

1. `vertexStatement separator`
2. `styleStatement separator`
3. `linkStyleStatement separator`
4. `classDefStatement separator`
5. `classStatement separator`
6. `clickStatement separator`
7. `subgraph … end` (3 forms; see §7)
8. `direction`
9. `acc_title acc_title_value`
10. `acc_descr acc_descr_value`
11. `acc_descr_multiline_value`

`accTitle`/`accDescr` values are `.trim()`ed (`flow.jison:389-391`); multiline `accDescr { … }` returns inner text, trim preserving internal newlines (`flow.spec.js:191-212`: expected `"Flow chart of the decision making process\nwith a second line"`).

### 4.1 Vertices, node ids, `&` groups, chaining

- `styledVertex : vertex | vertex STYLE_SEPARATOR idString` (`flow.jison:426-430`); `:::` applies a class immediately via `setClass`. Multiple classes can be comma-separated? `class a,b exClass` is handled by `setClass` splitting ids on `,`; inline `A:::foo` has a single idString (which can contain commas! `idStringToken` includes `COMMA`, so `A:::foo,bar` yields class string `foo,bar` and `setClass` splits it). Docs 108-110 use inline `:::`.
- `idString` builds from `NUM | NODE_STRING | DOWN | MINUS | DEFAULT | COMMA | COLON | AMP | BRKT | MULT | UNICODE_TEXT` (`flow.jison:597, 607-612`). Note `DOWN` is literal `v`, `MINUS` `-`, `MULT` `*`, `BRKT` `#`; identifiers can include `.`, `_`, `/`, `-`, `:`, `,`, `&`, `#`, `*`, `?`, `'`, `!`, `"`? (the NODE_STRING class includes `!`, `$`, `%`, `&`, `'`, `*`, `+`, `.`, `` ` ``, `?`, `\`, `_`, `/`, `"` is not in the class but `QUOTE` is a separate rule; node names with quotes get string parsing).
- `node : styledVertex | node [shapeData] [SPACE] & [SPACE] styledVertex` (`418-424`). The `&` separator requires optional spaces around it; multiple groups supported. `node` yields an array of ids in left-to-right order.
- `vertexStatement` (`403-416`):
  - `vertexStatement link node [shapeData]` — chains: previous last node → every node in `node`, then `stmt = node` (new last group). Returns `nodes = node.concat(vertexStatement.nodes)` — **reverse source/chain order**. This is why `subgraph.spec.js:17-40` sees `subgraph.nodes == ['a2','a1']` for `a1-->a2`, and `['a3','a2','a1']` for `a1-->a2-->a3`.
  - `node spaceList` / `node` — standalone vertices.
  - `node shapeData` — applies metadata to the last node of the group.
  - `vertexStatement link node shapeData` — applies metadata to the last node of the new group before adding links.
- `addVertex` is called for every node occurrence, including both endpoints of an edge, creating an implicit vertex with label = id (`flow-singlenode.spec.js:40-60` asserts a lone `A` has no styles; `flow-style.spec.js:83-94` asserts an unlabelled `C` has text `C`).
- Label default/merge rules (upstream `flowDb.ts:127-228`):
  - First time a node is seen: `{id, labelType:'text', domId:'flowchart-'+id+'-'+counter, styles:[], classes:[]}`; if no text given, `text = id`.
  - Later occurrences update `text` only if `textObj !== undefined`; type only if supplied; styles/classes append; `props` merge.
  - Text is `sanitizeText(text.trim())`; if the result starts and ends with `"`, one pair of quotes is stripped (`flowDb.ts:212-216`). Same for edge text. The grammar's `STR` state already removes quotes for `A["…"]`; this extra strip covers quoted edge labels and textNoTags.
  - `labelType` values: `'text'`, `'string'`, `'markdown'` (from grammar `text` alternatives `STR`→string, `MD_STR`→markdown, text tokens→text; `flow.jison:506-514`). `sanitizeNodeLabelType` defaults unknown to `'markdown'` (`flowDb.ts:90-99`), but the grammar always passes one of the three. Docs/specs assert `labelType` on nodes, edges, and subgraphs (`flow-md-string.spec.js:17-67`).
  - Node `text`/`label` for `@{label:...}`: metadata may override `text` and `labelType` (`flowDb.ts:243-271`).
- Empty label: `A(( ))` → text `''`, not `A` (`flow-style.spec.js:83-94`).
- `addVertex` ignores empty/whitespace ids (`flowDb.ts:139-141`).

### 4.2 Every vertex shape syntax

Grammar productions (`flow.jison:432-466`). Label is `text` (`TEXT | TAGSTART | TAGEND | UNICODE_TEXT | STR | MD_STR`; concatenation of multiple text tokens; quoted label is `STR`; markdown is `MD_STR`). `type` is the string stored in the vertex and later mapped through `getTypeFromVertex` to layout shape names.

`idString` in the table is the vertex id; the opening/closing tokens delimit the label. `|` inside a shape is punctuation only for `[|...|]`; elsewhere `|` starts `text` and closes on the next `|` (pipe labels are edge labels, not vertex labels).

| Source syntax            | Token sequence                                                        | Stored `type` (grammar)                              | Notes                                                                                                                                                                                                                                              |
| ------------------------ | --------------------------------------------------------------------- | ---------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `A[Label]`               | `SQS text SQE`                                                        | `'square'`                                           | Also the legacy `[\|field:value\|Label]` form (below)                                                                                                                                                                                              |
| `A(Label)`               | `PS text PE`                                                          | `'round'`                                            | Rounded rectangle                                                                                                                                                                                                                                  |
| `A((Label))`             | `PS PS text PE PE`                                                    | `'circle'`                                           |                                                                                                                                                                                                                                                    |
| `A(((Label)))`           | `DOUBLECIRCLESTART text DOUBLECIRCLEEND`                              | `'doublecircle'`                                     |                                                                                                                                                                                                                                                    |
| `A(-Label-)`             | `'(-' text '-)'`                                                      | `'ellipse'`                                          | Note text excludes `()[]{}`; a bare `(` inside errors                                                                                                                                                                                              |
| `A([Label])`             | `STADIUMSTART text STADIUMEND`                                        | `'stadium'`                                          |                                                                                                                                                                                                                                                    |
| `A[[Label]]`             | `SUBROUTINESTART text SUBROUTINEEND`                                  | `'subroutine'`                                       |                                                                                                                                                                                                                                                    |
| `A[(Label)]`             | `CYLINDERSTART text CYLINDEREND`                                      | `'cylinder'`                                         |                                                                                                                                                                                                                                                    |
| `A{Label}`               | `DIAMOND_START text DIAMOND_STOP`                                     | `'diamond'`                                          |                                                                                                                                                                                                                                                    |
| `A{{Label}}`             | `DIAMOND_START DIAMOND_START text DIAMOND_STOP DIAMOND_STOP`          | `'hexagon'`                                          |                                                                                                                                                                                                                                                    |
| `A>Label]`               | `TAGEND text SQE`                                                     | `'odd'`                                              | Asymmetric/odd; `>` after id enters text state                                                                                                                                                                                                     |
| `A[/Label\]`             | `TRAPSTART text TRAPEND`                                              | `'trapezoid'`                                        | Note closing `\]`                                                                                                                                                                                                                                  |
| `A[\Label/]`             | `INVTRAPSTART text INVTRAPEND`                                        | `'inv_trapezoid'`                                    |                                                                                                                                                                                                                                                    |
| `A[/Label/]`             | `TRAPSTART text INVTRAPEND`                                           | `'lean_right'`                                       | Slash inside allowed (`flow-text.spec.js:384-391`)                                                                                                                                                                                                 |
| `A[\Label\]`             | `INVTRAPSTART text TRAPEND`                                           | `'lean_left'`                                        | Backslash inside allowed (`flow-text.spec.js:393-400`)                                                                                                                                                                                             |
| `A`                      | bare `idString`                                                       | (undefined)                                          | Grammar calls `addVertex(idString)` with no type; upstream stores `type = undefined`, and `getTypeFromVertex` maps `undefined`/`square` → `squareRect` (`flowDb.ts:986-1012`). `flow-singlenode.spec.js` only checks `text`/`styles` for bare ids. |
| `A[\|borders:lt\|Label]` | `VERTEX_WITH_PROPS_START NODE_STRING COLON NODE_STRING PIPE text SQE` | `'rect'`                                             | Stores `props = { [field]: value }` (one property per occurrence; `flow.jison:444-445`); e.g. `borders:lt`. Label is text after the second `\|`.                                                                                                   |
| `A@{ … }`                | `idString` then `shapeData` (node-level or vertexStatement-level)     | metadata applied after, may set `shape`/`label` etc. | See §4.3                                                                                                                                                                                                                                           |

Shape tests in `flow-text.spec.js:333-364` enumerate the 14 bracket forms above and assert `type` names `square`, `round`, `diamond`, `ellipse`, `stadium`, `odd`, `cylinder`, `doublecircle`, `trapezoid`, `inv_trapezoid`, `lean_right`, `lean_left`, `subroutine`, `hexagon`. Also `flow-text.spec.js:340-380` puts every keyword inside each shape's label and asserts text is kept verbatim.

Keyword prefix quirks:

- `A-->C` where C is bare and keyword-like: `flow-text.spec.js:150-162` covers `V-->a[v]`.
- `graph TD;A_node-->odd->Vertex Text];` expects node id `odd-` type `odd` (`flow-text.spec.js:381-390`): the `-` immediately before `>` is part of the id (`NODE_STRING` allows `-` unless followed by `>`) and `>` opens the odd label. This is a real edge case in the lexer.
- `graph TD;A(?)-->|?|C;`, unicode, `<br>`, backslashes, commas etc. (`flow-text.spec.js:400-500`).

### 4.3 `@{ … }` shape data / metadata (53 docs examples)

Lexer emits `SHAPE_DATA` for the whole block, preserving newlines and replacing `\n\s*` inside quoted values with `<br/>` (`flow.jison:41-64`). Grammar accumulates adjacent `SHAPE_DATA` into one string (`396-401`). `addVertex` parses it as YAML (`yaml.load(yamlData, {schema: JSON_SCHEMA})`), wrapping non-newline metadata in `{ … }` (`flowDb.ts:143-155`). This means:

- Syntax is YAML-ish `{ key: value, key: "quoted", key: 'quoted', label: | multiline }`; keys/values can be unquoted, single/double quoted; spaces/newlines flexible; multiple properties allowed (`flow-node-data.spec.js:139-166`).
- Newline handling: a double-quoted multi-line value has internal newlines collapsed to `<br/>` by the lexer (`flow.jison:52-56`; spec `flow-node-data.spec.js:233-241` expects `'This is a<br/>multiline string'`). A YAML block scalar `label: |` preserves newlines and trailing newline (`flow-node-data.spec.js:219-231` expects `'This is a\nmultiline string\n'`).
- `}` inside a double-quoted value is included (`flow-node-data.spec.js:189-200, 256-280`: `"This is a }"` and `"This is a string with}"`, `"@..."`); because `shapeDataStr` consumes any non-`"` including `}`.
- A bare `@` inside a quoted value works; `@` in node labels/quoted labels works (`flow-node-data.spec.js:255-292`, `@for@` etc.).
- `@{}` can attach to a node before or after an edge, after `&`, after a bracketed label (`C[Hello]@{...}`), and can use bare id (`D@{...}`), including `label` overriding the bracketed label (`flow-node-data.spec.js:57-166, 167-187`).
- Edge metadata: the same syntax on an edge id (`e1@{ animate: true }`, `e1@{ animation: fast }`, `e1@{ curve: linear }`). `addVertex` first checks `subGraphLookup.get(id)` (merge into subgraph `metadata`), then existing edge id (set `animate`, `animation`, `curve`), then creates/updates a vertex (`flowDb.ts:155-191`). Docs 85-88, 101, 106 exercise all three. Specs assert edge `animate` override and `curve`/interpolate behavior (`flow-node-data.spec.js:308-326`, `flow-lines.spec.js:42-90`, `flowDb.spec.ts:105-170`).
- Node metadata recognized (`flowDb.ts:243-271`): `shape`, `label`, `labelType` (defaults to `markdown` if invalid/missing), `icon`, `form` (`circle|square|rounded` → `iconCircle|iconSquare|iconRounded|icon`), `pos`, `img`, `constraint`, `w`, `h` (→ `assetWidth`,`assetHeight`). Docs 68 (`icon, form, label, pos, h`) and 69 (`img, label, pos, h, constraint`) rely on `icon`/`img` suppressing the default label if no label.
- Shape validation: `doc.shape` must be lowercase and contain no `_`, else error `No such shape: <name>. Shape names should be lowercase.`; unknown names error `No such shape: <name>.` (`flow-node-data.spec.js:202-215`; upstream `flowDb.ts:243-251`). `rect_left_inv_arrow` is internal-only and rejected.
- Valid `@{shape}` IDs come from Mermaid's shape registry (upstream `rendering-util/rendering-elements/shapes.ts`). Docs examples use 50 distinct shape values (51 occurrences; `docs` appears twice): `manual-file`, `manual-input`, `docs`, `procs`, `paper-tape`, `rect`, `rounded`, `stadium`, `subproc`, `cyl`, `circle`, `odd`, `diamond`, `hex`, `lean-r`, `lean-l`, `datastore`, `trap-b`, `trap-t`, `dbl-circ`, `text`, `notch-rect`, `lin-rect`, `sm-circ`, `framed-circle`, `fork`, `hourglass`, `comment`, `brace-r`, `braces`, `bolt`, `doc`, `delay`, `das`, `lin-cyl`, `curv-trap`, `div-rect`, `tri`, `win-pane`, `f-circ`, `lin-doc`, `notch-pent`, `flip-tri`, `sl-rect`, `processes`, `flag`, `bow-rect`, `cross-circ`, `tag-doc`, `tag-rect`. The shape registry has a primary short name plus aliases and internal aliases; e.g. `rect` aliases `proc/process/rectangle`, `diam` aliases `decision/diamond/question`, `diam`↔`diamond`, `hex`↔`hexagon`, `flag` alias `paper-tape`, `fr-circ` alias `framed-circle`, `lean-r` alias `lean-right` internal `lean_right`, `trap-t` internal `inv_trapezoid`, `dbl-circ` internal `doublecircle`, `odd` internal `rect_left_inv_arrow`, etc. Legacy grammar `type` names map to canonical shapes via `getTypeFromVertex`: `square|undefined→squareRect`, `round→roundedRect`, `ellipse→ellipse` (upstream `flowDb.ts:986-1012`). Note there is no `rect_left_inv_arrow` public shape. A Zig parser should probably keep both the grammar legacy type string and metadata shape string (or normalize to a single enum with alias table) to match specs that assert `vert.get('B').type` and `data4Layout.nodes[0].shape`.
- `labelType` of metadata labels: if `label` is provided without `labelType`, upstream defaults to `'markdown'` (`flowDb.ts:90-99, 252-255`); specs with `label: "DD"` don't assert labelType.

### 4.4 Edges and links

`linkStatement` (`flow.jison:495-499`) parses `LINK` or `LINK_ID LINK`. `link` (`470-482`) also handles:

- `linkStatement` alone: no text.
- `linkStatement arrowText` or `linkStatement arrowText SPACE`: `arrowText : PIPE text PIPE` (`501-504`), so `A-->|text|B` (no spaces) or `A --> |text| B` (spaces are whitespace tokens). `text` inside pipes allows `STR`/`MD_STR`/text tokens; the text state closes at the second `PIPE`. `flow-text.spec.js:17-170` verifies spaces, slashes, keyword text, unicode, backticks, `?`, punctuation.
- `START_LINK edgeText LINK`: legacy inline label syntax `A-- text -->B`, `A -. text .-> B`, `A == text ==> B` (`flow.jison:156-166, 478-481`; `flow-text.spec.js:172-270`).
  - The start lexer swatches `[xo<]?` then `--`/`==`/`-.`, enters edgeText state; text runs until the closing link regex. Quirk: `A--x|text|B` is a normal link (not edgeText) because `--x` matches the full `LINK` rule while it scans; `A--xv(my text)` treats `--x` as arrow end and `v` as node id (`flow-text.spec.js:110-148`).
  - `edgeText` can be `STR` (quoted via `"…"`) or `MD_STR`, concatenated text tokens (`flow.jison:484-492`); `flow-text.spec.js:164-170` asserts `V-- "test string()" -->a[v]` text `test string()`.
  - The closing `LINK` can include a start marker (`<`/`o`/`x`) or an end marker (`>`/`o`/`x`), and the start token can include the left marker. `destructLink` combines them.
- `LINK_ID` (`id=...`): syntax `<start-node> <edge-id>@<link> <end-node>`, e.g. `A e1@--> B` (`flow.jison:146, 480-481, 497-498`). Edge ids may be any non-space chars excluding `"` and `{` before `@` (and lookahead not `{` or `"`). Multiple `&` sources/targets: only the **last start node × first end node** gets the user-defined id; all other generated edges get synthetic ids (`flowDb.ts:353-372`; `flow-node-data.spec.js:293-307`). Duplicate user id: first one wins (`edge.id === id` check), subsequent duplicate id edges get synthetic ids (`flowDb.ts:307-322`; `flow-node-data.spec.js:308-326`). Synthetic id format: `L_<start>_<end>_<counter>` where counter is 0 if no prior edge between the same pair, otherwise `existingCount + 1` (`getEdgeId`, upstream `utils.ts:933-951`; `flowDb.ts:311-321`). Example `flow-node-data.spec.js:301-306`: `A & B e1@--> C & D` → edges `L_A_C_0`, `L_A_D_0`, `e1`, `L_B_D_0`; ordering is nested loops over `_start` then `_end`.
- Edge label type and sanitization (`flowDb.ts:266-304`): label is trimmed and quote-stripped; `labelType` from edgeText/text is `text`/`string`/`markdown` (or default via `sanitizeNodeLabelType`, which receives explicit types; assertion `flow-md-string.spec.js:35-40`).
- Edge objects initialised with `start`, `end`, `type`, `text:''`, `labelType:'text'`, `classes:[]`, `isUserDefinedId:false`, `interpolate: this.edges.defaultInterpolate` (`flowDb.ts:267-282`). `type`/`stroke`/`length` come from `destructLink`; `length = type.length > 10 ? 10 : type.length` (`flowDb.ts:302-306`). `style`/`interpolate` may be set later by `linkStyle`; `classes` by `class` or inline `:::`.

#### Edge link lexer forms and derived type/stroke/length

`destructEndLink(str)` (upstream `flowDb.ts:871-925`) uses the **closing token** (`LINK`):

- Trim; `line = str.slice(0, -1)` (drop last character).
- Last char: `x` → `arrow_cross`; `>` → `arrow_point`; `o` → `arrow_circle`; otherwise `arrow_open`. For `x`,`>`,`o`, if the token also starts with `x`/`<`/`o` respectively, prefix type with `double_` and drop that leading char from `line`.
- `stroke`: start from `normal`; if `line.startsWith('=')` → `thick`; if `line.startsWith('~')` → `invisible`; then if `line` contains `.` anywhere → `dotted`. (`dots = countChar('.', line)`; `length = dots` when dotted.)
- `length = line.length - 1` (default), except dotted where `length = number of dots`.
- So `-->`→ `arrow_point, normal, length 1`; `---`→ `arrow_open, normal, length 1`; `--x`→ `arrow_cross, normal, length 1`; `--o`→ `arrow_circle, normal, length 1`; `---->`→ length 3; `==>`→ `arrow_point, thick, length 1`; `===`→ open thick length 1; `.->`→ point dotted length 1; `-.->`→ dotted length 1; `...->`→ dotted length 3 (`flow-edges.spec.js:93-620`, tests lengths 1-3 for normal/thick/dotted, open/point/cross/circle/double, labelled and unlabelled).

`destructStartLink(str)` (`flowDb.ts:830-868`) parses `START_LINK` (the `--`/`==`/`-.` prefix) when an inline edge label is present:

- Trim; first char `<`→`arrow_point`, `x`→`arrow_cross`, `o`→`arrow_circle`, else `arrow_open`.
- Stroke: `=` → thick, `.` → dotted, else normal.
- `destructLink(_str, _startStr)` (`928-965`): get end info; if start present, require same stroke else `{type:'INVALID',stroke:'INVALID'}`; if start type is `arrow_open`, take end's type (the start was just dashes, e.g. `-- text -->`); else require same type else INVALID, then `startType = 'double_' + startType`. If resulting type is `'double_arrow'` (from start `<`/`o`/`x` and open end?) map to `double_arrow_point`. Length always from end info.
- This yields:
  - `--` + end `-->`/`--x`/`--o`/`---` → normal point/cross/circle/open.
  - `-.-` + end `.->` etc → dotted; `==` + end `==>` etc → thick.
  - `A<-->B` start `<--` end `-->` → `double_arrow_point`; `A<==>B` → `double_arrow_point` thick; `A<-.->B` → `double_arrow_point` dotted; `x--...--x` → `double_arrow_cross`; `o--...--o` → `double_arrow_circle`; `flow-edges.spec.js:28-58, 139-160` lists the full matrix including `x--`, `o--`, `<--` starts and `--x`, `--o`, `-->` ends, plus lengths.
  - Open-start with end marker: `A--xB` is `arrow_cross` normal (start is `LINK` because full regex `[xo<]?--+[-xo>]` matches `--x`; no START_LINK). `A---B` is `arrow_open`.
- Invisible `~~~` (`flow.jison:169`) is a `LINK` token; `destructEndLink` sees last char `~`, not x/>/o → `arrow_open`; `line.startsWith('~')` → stroke `invisible`; length `line.length-1`. `getData` sets arrowTypeStart/End to `none` for invisible or `arrow_open`, and edge class empty (`flowDb.ts:1302-1326`). Docs example 80 is `A ~~~ B`.
- Invalid combinations (e.g. `A x-- -> B` with mismatched types/strokes) produce type/stroke `INVALID` upstream; Pele's parser may throw on `destructLink`? No spec for invalid seemingly. Keep error behavior to define.
- The `link` grammar has an extra branch `linkStatement TESTSTR SPACE` (`flow.jison:472-473`) but `TESTSTR` is never emitted; dead branch.

### 4.5 Styles, classes, classDef, linkStyle

- `styleStatement : STYLE SPACE idString SPACE stylesOpt` (`flow.jison:558-560`). Calls `addVertex(id, undefined, undefined, stylesOpt)`. `stylesOpt : style | stylesOpt COMMA style` (`583-587`); `style` concatenates tokens; `styleComponent : NUM | NODE_STRING | COLON | UNIT | SPACE | BRKT | STYLE` (dead UNIT/PCT) (`589-594`). So `style A background:#fff,border:1px solid red` stores `styles = ['background:#fff','border:1px solid red']`; spaces inside a style component are preserved (`background:  #bbb`), dots in `1.5px` are preserved, `%` is in `NODE_STRING` (`flow-style.spec.js:21-80, 125-149, 348-357`).
  - Style can target a non-existent node: Mermaid warns and creates the node with that style for backward compatibility (`flow-style.spec.js:359-372`). In our ported spec the warning call is spied; a Zig port may record a diagnostic but must keep the node.
  - Style does not overwrite an existing node label (`flow-style.spec.js:83-94`).
  - Multiple styles comma-separated; `style` with space after comma? `stylesOpt` requires COMMA immediately followed by style token which can start with SPACE? `styleComponent` includes SPACE, so leading spaces after comma may be included? The spec `background:  #bbb` preserves spaces after colon. Be careful trimming: Mermaid does not trim styles here (`flow-style.spec.js:137-149` expects `'background:  #bbb'`).
- `classDefStatement : CLASSDEF SPACE idString SPACE stylesOpt` (`533-535`). `addClass(ids, styles)` splits ids on commas, so `classDef firstClass,secondClass styles` declares both with the same styles (`flow-style.spec.js:109-123`; `flowDb.spec.ts:51-73`). In `addClass`, styles array is joined with `,` and internal commas syntax: `_style.join()` → `.replace(/\\,/g,'§§§').replace(/,/g,';').replace(/§§§/g,',')` then split `;` (`flowDb.ts:415-443`). Effect: each class style may itself be comma-separated? In grammar, `stylesOpt` splits on COMMA into array elements, so `classDef exClass background:#bbb,border:1px solid red` gives styles `['background:#bbb','border:1px solid red']`; `join()` then joins into `'background:#bbb,border:1px solid red'`, comma→`;`, split→ restored objects. For escaped commas in CSS (e.g. `stroke-dasharray: 9,5`) in a classDef, the `\,` mechanism matters. The spec `flow-style.spec.js:339-357` checks `font-size:50%` and spaces.
  - `addClass` also computes `textStyles`: for any style string containing `color`, it pushes `s.replace('fill','bgFill')` into `textStyles`, and pushes all into `styles` (`flowDb.ts:429-440`).
  - `getClasses()` returns a map of class id → `{id, styles, textStyles}`.
- `classStatement : CLASS SPACE idString SPACE idString` (`537-539`) → `setClass(ids, class)`. `setClass` splits the id list on commas, then looks up vertices, edges, and subgraphs; appends className to their `classes` (`flowDb.ts:471-486`). Specs assert comma-separated lists (`flow-style.spec.js:248-267`), `_` ids, inline `:::` (`181-247`), and classes on an existing node don't replace label (`83-94`). `class a,b exClass` applies to both.
  - Inline `:::` invokes `setClass(vertex, class)` before/while vertex is added; vertex exists from `addVertex` call in `vertex` production, so class attaches. `A & B:::C1 & D:::C1 --> E:::C2` attaches classes to B, D, E only (`flow-style.spec.js:375-387`).
- `linkStyleStatement` (`562-575`):
  - `linkStyle default <styles>` → `updateLink(['default'], styles)` (`defaultStyle`).
  - `linkStyle <numList> <styles>` → indices; `numList` comma-separated `NUM`s (`577-581`).
  - `linkStyle default|numList interpolate <alphaNum> [styles]` → `updateLinkInterpolate` then optionally `updateLink`.
  - `updateLink` throws if index >= edges.length with exact message: `The index N for linkStyle is out of bounds. Valid indices for linkStyle are between 0 and M. (Help: Ensure that the index is within the range of existing edges.)` (`flow-style.spec.js:291-303`; upstream `flowDb.ts:391-413`).
  - `updateLink` on an edge with a style not containing `fill` appends `'fill:none'` (`flowDb.ts:404-411`). For `default`, stores `defaultStyle`; edges in `getData` start with `defaultStyle` then append edge-specific style (`flowDb.ts:1294-1304`).
  - `updateLinkInterpolate` sets `edges.defaultInterpolate` or `edges[pos].interpolate` (`flowDb.ts:377-389`).
  - `alphaNum` includes `NUM | UNICODE_TEXT | NODE_STRING | DIR | DOWN | MINUS | COMMA | COLON | AMP | BRKT | MULT` (`605-618`), so interpolation names like `basis`, `monotoneX`, `stepBefore`, `cardinal`, `linear` parse; can include `-`/`_`? `_` in NODE_STRING; `X` uppercase in NODE_STRING; fine.
  - Edge-level `curve` metadata overrides `interpolate`; `getData` picks `rawEdge.interpolate || edges.defaultInterpolate || config.flowchart.curve` (`flowDb.ts:1330`). Specs in `flow-lines.spec.js:17-145` and `flowDb.spec.ts:105-170` assert default, numbered, multi-numbered, mixed edge-id metadata, and precedence (edge metadata `curve` vs linkStyle interpolate vs default).
- `getStyles()`? `FlowDB` exposes `getClasses()`; no `getStyles` in this version. `getVertices`, `getEdges`, `getSubGraphs`, `getClasses`, `getDirection`, `getData`, `getAccTitle`, `getAccDescription` are the accessors tested.

### 4.6 Click / callback / href / tooltip / interaction

Grammar `clickStatement` (`flow.jison:541-556`); lexer states (`74-79, 103, 112-114, 123-126`):

- `click <id> <callback>` or `click <id> call <callback>(<args>)` → `setClickEvent(id, name[, args])`.
  - `CALLBACKNAME` includes everything until `(` or end of line; `CALLBACKARGS` is everything inside `(...)`. `click A call callback()` → empty args; `click A call callback("test0", test1, test2)` → args string `"test0", test1, test2` (`flow-interactions.spec.js:65-74`).
  - `click A callback` (no `call`/parens) uses `CLICK alphaNum` path → `setClickEvent`.
  - Optional tooltip after callbacks: quoted `STR` after a space (`flow-interactions.spec.js:41-64`).
- `click <id> href "<url>"` / `click <id> "<url>"` → `setLink(id, url[, target])`; optional tooltip and/or `LINK_TARGET` (`_self/_blank/_parent/_top`) in that order (`flow-interactions.spec.js:75-156`; docs 103-104).
- `setClickEvent` in strict security level returns without adding callbacks (upstream `flowDb.ts:511-513`: `if (getConfig().securityLevel !== 'loose') return;`). The parser specs spy on `setClickEvent` and assert call args regardless of security level (set to strict in specs), so the model should still record the event; rendering may suppress callbacks in strict mode.
- `setTooltip` stores tooltip map keyed by id (comma-splitting ids; upstream `flowDb.ts:488-497`).
- `setLink` sets `vertex.link = formatUrl(url, config)`, `vertex.linkTarget = target` (`flowDb.ts:552-561`). Only vertices have link/tooltip; click can also target an edge/subgraph id in `setClass` but `setClickFun` only looks in vertices.
- Docs 103/104 exercise all four click forms with tooltips/targets.

### 4.7 subgraphs

Grammar (`flow.jison:380-387`):

- `subgraph SPACE textNoTags SQS text SQE separator document end` → `addSubGraph(textNoTags, document, text)`
- `subgraph SPACE textNoTags separator document end` → `addSubGraph(textNoTags, document, textNoTags)`
- `subgraph separator document end` → `addSubGraph(undefined, document, undefined)` (likely crashes upstream because `addSubGraph` dereferences `_id.text`; guard this in Zig; no spec covers bare `subgraph` without id/title).
- `textNoTags` (`522-530`) tokens: `NUM | NODE_STRING | SPACE | MINUS | AMP | UNICODE_TEXT | COLON | MULT | BRKT | keywords | START_LINK`; plus `STR` (typed `'text'`) and `MD_STR` (typed `'markdown'`). `text` after `[` supports `STR`/`MD_STR`/text tokens (`TEXT | TAGSTART | TAGEND | UNICODE_TEXT`). Note `START_LINK` is included in `textNoTags` (so titles can include `--`? odd but grammar says so).
- Header id/title derivation (`flowDb.ts:674-760`):
  - `id = _id.text.trim()`, `title = _title.text`.
  - If `_id === _title` (no bracket form) and the title contains whitespace → `id = undefined` (auto id).
  - Otherwise bracket form `subgraph id[Title]` uses `id` and `title` separately; `id` is trimmed (`subgraph one [My Group]` → id `one`).
  - Auto id is `'subGraph' + subCount`, where `subCount` increments for **every** `addSubGraph` call after computing id (`flowDb.ts:728`). So first anonymous `subgraph "Some Title"` → `subGraph0` (`subgraph.spec.js:42-52`), second anonymous in a sequence is `subGraph1`? Note `subCount` is initialized 0 and increments even for named subgraphs, so ids depend on all subgraph declarations in order. In `flowDb.spec.ts` the test with `"Same Title"` twice after A/B expects `subGraph2`/`subGraph3` (line numbers 806-816 in upstream spec file) — because A and B consumed 0 and 1. `flow.spec.js`/`subgraph.spec.js` set `setGen('gen-2')` but that does not affect subCount.
  - `title = (title || '').trim()`; `title` is sanitized (`sanitizeText`, which in strict mode does entity/HTML handling? See notes). Empty title allowed.
  - `labelType = sanitizeNodeLabelType(_title?.type)`; for quoted title `"One"` via textNoTags `STR` → `'text'`; for markdown ``"`**Two**`"`` → `'markdown'`; bracket `[text]` gives `'text'` or `'string'`/`'markdown'` from `text` grammar. `flow-md-string.spec.js:42-67` asserts title `One` labelType `'text'`, and `**Two**` labelType `'markdown'`.
  - `nodes` is the flattened document list passed as `list` to `addSubGraph`; it contains strings (node ids) and arrays (from vertexStatement) and `{stmt:'dir'}` objects and possibly nested subgraph ids. `uniq(list.flat())` (`flowDb.ts:685-709`) filters:
    - `{stmt:'dir', value}` entries out and records last `dir`;
    - empty strings/blank separators out;
    - deduplicates primitives (node ids) and objects;
    - **preserves the order they appear in the document**, which for edge chains is reverse source order because of `vertexStatement` concatenation; this is why `subgraph.spec.js` asserts `['a2','a1']` and `['a3','a2','a1']`.
  - `dir`: if a `direction` statement appears inside the subgraph, last one wins; otherwise, when `flowchart.inheritDir` config is true, falls back to graph direction, else `undefined` (`flowDb.ts:709-715`). Specs use default config and assert `dir` is `undefined` when no direction statement (`flow-direction.spec.js:18-31`), `'BT'` when present, last wins (`49-65`), nested each has own (`67-105`), `TD` inside subgraph preserved as `'TD'` in `getSubGraphs` (`subgraph.spec.js:314-331`).
  - `makeUniq` removes ids already present in **any** other subgraph (including earlier declarations of the same id?), even if it empties the new subgraph (`flowDb.spec.ts:32-49`), then filters out `nodeId === id` to avoid a subgraph containing itself. A redeclared subgraph nested in its own body flattens: `subgraph S { subgraph S { x } y }` → members `['x','y']` (test in `flowDb.spec.ts` repeated ids section). Note `makeUniq` implementation in this version calls `exists(allSgs, id)` over `this.subGraphs` (which for repeated id includes existing S members), so duplicates already in existing S are removed from new list.
  - Repeated subgraph id: if `existing = subGraphs.find(sg.id===id)`, append new nodes to `existing.nodes` and keep existing `title`, `dir`, position; do **not** push a second subgraph (`flowDb.ts:747-757`). `subGraphLookup.set(id, existing ?? subGraph)`.
  - `subGraphs` ordering: nested subgraphs are pushed when they _close_, so a parent is pushed after its children. Example `Outer{InnerOne,InnerTwo}, Sibling` → `[InnerOne, InnerTwo, Outer, Sibling]` (`flowDb.spec.ts` comment lines 334-340). For repeats: first declaration pushed at close; second merges into existing, no new entry.
  - Nested test expectations (`subgraph.spec.js:244-313`): inner subgraph nodes are not members of outer; outer contains the inner subgraph id because closing child pushes its id into parent's list; each subgraph has distinct members. `subgraph.spec.js:189-243` misc nesting/empty lines; `flow-comments` etc.
  - Edge endpoints can reference subgraph ids (`outside --> subgraph1`, `A --> TOP --> B`, `B1 --> B2` in docs 98-100). Mermaid creates vertices for them via `addVertex` (they are in the graph) and `getData` treats them as group nodes in output, but the parser model's `vertices` map still contains them as entries (with text=id, etc). `getData` overwrites/merges when the id matches a subgraph (`nodes.find` path in `addNodeFromVertex`).
- Collapsible subgraphs (`@{ view: collapsed }`) and `@{ algorithm: … }` metadata (`flowDb.ts` getData; `flowDb.spec.ts:172-284`; `subgraph.spec.js:332-364`; docs 101):
  - `subGraph.metadata` receives metadata via `S@{...}` statement after/before declaration; repeated id merges still route to lookup.
  - In `getData`, `view: collapsed` replaces the subgraph node with a single node `{id: sg.id, label: sg.title, shape:'collapsedGroup', isGroup:false, colorIndex: declarationIndex}`; members/descendant subgraphs are hidden (`hiddenIds`); edges crossing into a hidden node are redirected to the outermost collapsed ancestor; edges whose both endpoints redirect to the same collapsed ancestor are dropped; nested collapsed outer wins (`flowDb.spec.ts:265-284`). Other metadata (e.g. `algorithm: elk.box`) is forwarded on group nodes (`flowDb.spec.ts:202-215`).
  - `colorIndex`: in `getData` assigned by declaration/source order of subgraphs, not array order; pre-order walk of containment forest (`flowDb.ts:1110-1147`; tests `246-280` in flowDb.spec.ts? actually lines 286-441 region). Flat subgraphs source order; nested parent gets first slot; collapsed still consumes its slot; plain vertices have `colorIndex` undefined.

---

## 5. What the specs assert about the model

Primary model surface (the `flow.parser.yy` / `FlowDB` object referenced by specs; upstream `flowDb.ts`):

- `getVertices()` → `Map<string, FlowVertex>` keyed by id, insertion order of first occurrence. Vertex fields observed/asserted: `id`, `text`, `labelType`, `type` (grammar shape string), `styles` (array of strings), `classes` (array of class names), `props` (object from `[|field:value|]`), `domId` (upstream only, not asserted in ported specs), plus metadata-derived `icon`, `form`, `pos`, `img`, `constraint`, `assetWidth`, `assetHeight`, `haveCallback`, `link`, `linkTarget`, `dir`. Specs assert `vert.get('A').id/text/type/styles/classes` heavily (`flow-arrows.spec.js:21-31`, `flow-text.spec.js:333-500`, `flow-style.spec.js:21-387`, `flow-singlenode.spec.js`).
- `getEdges()` → array in creation order of edges (not Map). Edge fields asserted: `start` (string), `end`, `type` (`arrow_point|arrow_open|arrow_cross|arrow_circle|double_arrow_point|double_arrow_cross|double_arrow_circle`), `stroke` (`normal|thick|dotted|invisible`), `length` (number, 1..10; mostly 1..3 in specs), `text` (label string, `''` default), `labelType` (`text|string|markdown`), `id` (user or synthetic `L_…_<n>`), `style` (array set by linkStyle), `interpolate` (string from edge metadata/linkStyle), `classes` (array), `animate`, `animation`, `isUserDefinedId` (upstream only), and `getEdges().defaultInterpolate` / `defaultStyle` are custom properties on the array in Mermaid; in our model these should be model-level fields.
  - Assertions: `flow-arrows.spec.js:17-31` (A-->B: type arrow_point, stroke normal, length 1, text ''), `flow-edges.spec.js:28-58` (all double-ended types/strokes), `flow-edges.spec.js:93-160` ids, `flow-edges.spec.js:161-620` all edge forms/lengths, `flow-lines.spec.js:17-171` interpolate and stroke, `flow-text.spec.js:17-270` edge text forms, `flow-md-string.spec.js:30-40` edge labelType, `flow-style.spec.js:291-338` linkStyle.
- `getClasses()` → `Map<string, {id, styles, textStyles}>`; `classes.get('exClass').styles` asserted (`flow-style.spec.js:96-149`), `addClass` splitting (`flowDb.spec.ts:51-73`).
- `getSubGraphs()` → array of `FlowSubGraph` (order = close/creation order, repeated ids merged). Fields asserted: `id`, `nodes` (array of strings incl. nested subgraph ids; reverse chain order), `title`, `dir` (`undefined` or direction string), `classes`, `labelType`, `metadata` (`view`, `algorithm`, …). Tests: `flow-direction.spec.js:18-105`, `subgraph.spec.js:17-364`, `flow-md-string.spec.js:42-67`, `flowDb.spec.ts:286+` repeated ids.
- `getDirection()` → `'TB'|'BT'|'RL'|'LR'|'TD'`? Upstream `setDirection` maps `TD`→`TB` (`flowDb.ts:464-466`), and `flowDb.spec.ts:292-304` asserts `setDirection('TD')` gives `'TB'` and `setDirection(' TD')` gives `'TB'`. But `flow-direction.spec.js` uses `getSubGraphs` `dir` and expects `'TD'` preserved for subgraph direction statement (since subgraph direction is not passed through `setDirection`). Top-level `GRAPH DIR` calls `setDirection($DIR)`, so `graph TD` ends up `getDirection()==='TB'`; `<`,`>`,`^`,`v` remapped by `setDirection` regexes (`flow-arrows.spec.js:34-112`). Header `flowchart BT` stays `'BT'`.
- `getAccTitle()`, `getAccDescription()` (`flow.spec.js:177-212`).
- `getData()` → `{ nodes: Node[], edges: Edge[], other, config }` layout-facing projection (`flowDb.ts:1072-1340`; `flow-node-data.spec.js`, `flowDb.spec.ts:172-284, 441+`). Node fields asserted: `id`, `label` (from `vertex.text` / subgraph title / metadata), `labelType`, `shape` (canonical: `squareRect`, `rounded`, `circle`, `diamond`, `collapsedGroup`, etc.), `isGroup`, `parentId` (for nodes/subgraphs inside a container), `cssClasses`, `cssCompiledStyles`, `cssStyles`, `dir`, `metadata`, `colorIndex`, `link`, `linkTarget`, `tooltip`, `icon`, `img`, `pos`, `assetWidth`, `assetHeight`, `constraint`. Edge fields in `getData`: `id` (regenerated `L_<start>_<end>_<index>` if not user id, with user id preserved), `start`, `end`, `type` (edge type or `'normal'`), `label` (from `text`), `labelType`, `thickness` (`rawEdge.stroke`), `minlen` (`rawEdge.length`), `styles`/`style` (label style array: defaultStyle + edge style), `pattern` (`rawEdge.stroke`), `arrowTypeStart`/`arrowTypeEnd` (`none` for open/invisible; `arrow_point/circle/cross` or same for double; note `destructEdgeType` maps `arrow_open`→`arrowTypeEnd='arrow_point'` default? Upstream `destructEdgeType` initializes `arrowTypeStart='none'`, `arrowTypeEnd='arrow_point'`, switches only point/circle/cross/double; then `getData` overwrites both to `none` when `rawEdge.type==='arrow_open'` or stroke invisible; so open edge has both none), `classes` (empty string for invisible, otherwise `edge-thickness-normal edge-pattern-solid flowchart-link`), `animate`, `animation`, `curve` (`rawEdge.interpolate || defaultInterpolate || config.curve`), `isUserDefinedId`.
- Specs also assert ordering of `getData().nodes`: subgraphs are pushed in **reverse** `subGraphs` order (`for i = subGraphs.length-1; i>=0; i--`), then vertices in `vertices` insertion order, then edges in edge order (`flowDb.ts:1217-1292`). This matters for tests like `flow-node-data.spec.js:18-33` nodes[0] shape/label and chaining tests. In `flowDb.ts` the `nodes` array for `A-->B` likely has subgraph nodes first, then A,B in vertex insertion order (A then B? `addVertex` called when? grammar `vertex` adds start node then end node; yes A then B; edges creation order A→B). `flow-node-data.spec.js:133-165` asserts `data4Layout.nodes[0].shape==='squareRect'`, nodes[1] label D etc.
- `getData()` node member ordering: after subgraph nodes, vertices in Map insertion order; only visible vertices (hidden under collapsed skipped). `parentId` for a vertex is set from `parentDB` built by iterating `subGraphs` in reverse order and assigning `parentDB.set(id, subGraph.id)` for every child in every subgraph; thus outer subgraph processed later? Reverse iteration means if multiple subgraph lists contain same id (shouldn't after makeUniq) last assignment wins. Parent of a nested subgraph comes from outer's `nodes` containing child id.

### SKIPPED / not ported

From `corpus/mermaid-12.1.0/specs/flowchart/SKIPPED.md` and `suites/flowchart.mjs:1-26`:

- `flow.spec.js` test `should be able to parse a '<'`: expects `&lt;` stored (DOMPurify serialization); Pele stores text as written and escapes at SVG write. (Our parser should store literal `<`, not `&lt;`.)
- `flowDb.spec.ts` test `should have functions used in flow JISON as own property`: Jison runtime implementation detail; skip.
- Not ported: `flowChartShapes.spec.js` (legacy dagre-d3 renderer), `flowDiagram.spec.ts` (registration/config), `flowRenderer-elk-default.spec.ts` (layout choice), `flowRenderer-v3-unified.spec.ts` (DOM renderer), `flowDb-elk-duplicate-subgraph.spec.ts` (ELK; parsing half covered by repeated-subgraph test).
- Also `flow-huge.spec.js` has an `it.skip` for 47,917 edges (2 min runtime) (`flow-huge.spec.js:17-29`); `subgraph.spec.js:66-77` skips `subgraph Some Title` without brackets (currently broken behavior).
- `flow-node-data.spec.js` has one skipped test: `@` syntax with trailing spaces after the label (`flow-node-data.spec.js` last test). Note docs block 3 / 102 both have trailing spaces/newlines? These may be sensitive.

---

## 6. Docs corpus: 114 examples, construct coverage, special handling

`corpus/mermaid-12.1.0/docs/flowchart-docs.json` is a JSON array of 114 strings (one per code block; no fences). All are `flowchart` headers. Construct frequencies (computed over the 114 blocks):

- Frontmatter: 5 (blocks 0,1,3,7,102); `config: htmlLabels: false` in 3,102; `config: theme/look/layout` in 7. Must strip frontmatter before parse, even with leading `---`.
- Header directions: `TD` 59, `LR` 49, `TB` 5, `RL` 1; no BT/`graph`/elk/swimlane. Example 95 has leading indentation before the header (`    flowchart LR`).
- Comments: 3 (69,100,105). Block 105 is `%% this is a comment A -- text --> B{node}` inside a line start; block 100 has several comment lines and blank lines; block 69 has a comment line before `A@{...}`. Must handle `%%` lines with leading spaces and comments that contain mermaid syntax.
- Subgraphs: 9 (6,7,96,97,98,99,100,101,102), including nested with `direction` (99,100), subgraph-to-subgraph and node-to-subgraph edges (98-101), collapsed subgraph `one@{ view: collapsed }` (101), markdown titles (102). No `graph` frontmatter-subgraph differences.
- `direction` statements: 2 (99,100), inside subgraphs (`TB`, `RL`, `BT`).
- `@{}` metadata: 53 blocks (21-69, plus 86,87,101,106; note 85 uses `e1@` edge id but no `@{}`). Shapes 51 distinct values in 21-67; 68 `icon/form/label/pos/h`; 69 `img/...` with comment; 86 `e1@{animate:true}`; 87 `e1@{animation:fast}`; 88 `e1@` plus classDef/class; 101 `view: collapsed`; 106 `e1@{curve:linear}` and `e2@{curve:natural}`.
- Markdown strings: 2 (3,102), both with `htmlLabels: false`, both containing real newlines inside `` `…` `` and in 102 markdown labels on subgraph title, nodes, and edge (`-- "`Bold **edge label**`" -->`). Markdown strings must not be split/trimmed at newlines and must preserve labelType `markdown`.
- Quoted labels: 58 blocks (all `@{}` label strings plus docs 2/3/94/95/102 etc.); quoted labels may contain `**`, `()`, `[]`, `#quot;`, `#9829;`, `:` etc. `A dec char:#9829;` must stay literal (no HTML entity decoding).
- Edge forms in docs 70-90, 92-93, 95, 101-106, 113:
  - `-->` (37 blocks), `---` (10), `-.->` (4), `==>`/`==` (4), `~~~` (1, block 80).
  - `--o`, `--x`, `o--o`, `x--x`, `<-->` in 89-91.
  - Pipe labels `|text|` (73,74,92,113); inline labels `-- text -->` (72,75,81,93,102,105); quoted edge label with markdown 102; multiple chained edges `A -- text --> B -- text2 --> C` (81,105); `&` multi-node 82,83,109; branch `B ---->|No| E` (92) (long edge length + pipe label).
  - Edge id `e1@-->`, `e1@==>` (85-88,106); `A e1@--> B` with metadata on `e1` (86-88,106); class on edge id `class e1 animate` (88).
  - `A --o B` / `A --x B` (89,90) — note these are `LINK` without start arrow, text empty, `arrow_circle`/`arrow_cross` normal.
  - `A o--o B`, `B <--> C`, `C x--x D` (91) — double-ended.
- Shape syntax coverage in docs: all 14 bracket forms present except ellipse `(- -)`? Docs 8-20: `(round)`, `([stadium])`, `[[subroutine]]`, `[(cylinder)]`, `((circle))`, `(((doublecircle)))`, `>odd]`, `{diamond}`, `{{hexagon}}`, `[/trap\]`, `[\inv trap/]`, `[/lean right/]`, `[\lean left\]`, `[square]`; no ellipse `-` in docs but specs cover it. `@{shape}` covers 51 canonical values (list in §4.3).
- Other syntax: `style` (block 107: `style id1 fill:#f9f,...` with comma and spaces; `style` only one block in docs), `classDef` (88,108,109,110), `class` (88), inline `:::class` (108,109,110), `click` (103,104: all forms + tooltips + `_blank`), `fa:` icons in plain labels (111,112; these are label text, not metadata), semicolons (76,88,95), comments (69,100,105), entities `#` (95).
- No `linkStyle` in docs examples (but specs assert it; must be implemented for spec completeness).
- No `accTitle`/`accDescr` in docs examples (but specs assert them).
- No `[|field:value|]` in docs examples (specs assert it), no `[|...|]` either.
- No `graph`, `swimlane-beta`, `flowchart-elk`, `BR`, no `direction` top-level token (only subgraph direction).
- Block 3/102 markdown nodes span lines with leading spaces; if label trimming is done, match Mermaid: `addVertex` trims text; markdown newlines inside label are kept, then `<br/>` handling for rendering. In docs block 3, `newLines["`Line1\n Line 2\n Line 3`"]` is a markdown string with literal newlines; label text should preserve them (specs for markdown check `**` and multiline subgraph markdown).
- Blocks 21-67 each declare a single vertex with `@{ shape: X, label: "…" }`; all must parse and map shape names through the registry/alias table. Block 21 uses `manual-file`, `manual-input`, `docs`, `procs`, `paper-tape`, `procs` aliases; block 52 `curv-trap`; block 68 `icon`/`form`; block 69 `img`.
- Block 95 is the only one with leading whitespace before the graph header, and it uses the literal strings `#quot;` and `#9829;` (not `&…;`). It also has a leading tab/4 spaces on the node line.

So to parse all 114: implement header/frontmatter/comment preprocessing, all bracket shapes (including ellipse), `@{}` YAML-ish metadata and shape mapping, quoted labels + markdown strings, subgraphs (incl. nested, direction, subgraph ids as edge endpoints, collapsed view metadata), edge forms listed above, `&` groups, edge ids/metadata, styles/classDef/class/inline class, click forms, semicolons/comments/blank lines/leading whitespace. `linkStyle`, `accTitle`/`accDescr`, `[|props|]`, ellipse, and `direction` emit no docs examples but are asserted in specs.

---

## 7. Tricky edge cases and Mermaid quirks (parser checklist)

1. **`end` prefix / keyword boundaries**: `"end"\b\s*` (`flow.jison:121`) only matches `end` with word boundary; node ids `endpoint`, `sender`, `blend`, `monograph` parse as `NODE_STRING` (`flow.spec.js:47-68`). `end` as exact node id not allowed; errorKeywords test asserts keywords at start of node id throw (`flow-singlenode.spec.js:270-301`).
2. **Direction aliases in node ids**: `node1TB` is a plain id because `NODE_STRING` wins; `A--x|text including URL space|B` works (`flow.spec.js:145-165`); direction tokens `TD`, `TB`, etc. inside labels/text are just text in `NODE_STRING`/`text` state, except whole-line `direction …` rules (`flow.jison:140-144`).
3. **Keyword `graph` after first graph**: the `"graph"` rule is only active when `firstGraph` true; at other positions, a bare token `graph` may be dropped/error rather than id. Prefer a lexer that emulates `firstGraph` and treats `graph`/`flowchart`/etc. as ordinary id characters after the header (Pele does this; its lexer emits `GRAPH` only when `firstGraph`, but its `NODE_STRING` accepts letters and `graph` longer ids; check bare `graph`).
4. **Whitespace sensitivity**:
   - `A-->B` no spaces; `A --> B`; `A-- text -->B`; `A -- text --> B`; spaces around `&` (`flow.jison:418-424` requires `SPACE? AMP SPACE?` after node, but `node` tokens include `SPACE`? In grammar `node spaceList AMP spaceList styledVertex`, spaces required around `&` in `node` rule. Yet docs 82 `a --> b & c--> d` has spaces around `&`. `A & B:::C1` has spaces. If no space `A&B` maybe `&` is part of `NODE_STRING` (`NODE_STRING` includes `&`), so it becomes one id `A&B`, not group. That's a real quirk: `&` without spaces is a legal node-id char; with spaces it is the group operator (or `spaceList` around AMP).
   - `style` requires a space between id and styles (`STYLE SPACE idString SPACE stylesOpt`), `classDef` same; extra spaces after colon inside style are preserved as part of style string.
   - Casing: `%x dir` accepts only uppercase direction words with quotes? In Jison, `<dir>\s*"LR"` means literal `LR` (quotes are regex literal quotes? In Jison lex, `"` in a pattern is just a quote char? Actually Jison/Lex patterns: `"LR"` matches `LR`; Jison lex ignores quotes as regex string delimiters). Direction statements are lowercase `direction` (rules are case-sensitive).
5. **Case / IDs**:
   - Node ids are case-sensitive; keywords lowercase only. `NODE_STRING` includes ``! " # $ % & ' * + . \` ? \ _ /`` and letters/digits; `-` allowed unless next is `>`, `-`, `.`; `=` allowed unless next `=` (so `A=B` id okay but `A==B` is an edge).
   - Leading digit ids allowed (`1`, `1id`, `1test` subgraph) via `NUM`/`NODE_STRING` concatenation (`flow-singlenode.spec.js:225-265`; `subgraph.spec.js:78-91`).
   - `idString` allows `COMMA`, `COLON`, `AMP`, `BRKT(#)`, `MULT(*)`, `DOWN(v)`, `MINUS(-)`; e.g. `a-b-c` subgraph id, `node_v`, `node:foo`, `#`, `*`, `,`.
   - `idString` token list **does not include `STYLE`/`CLASS`/`GRAPH`/`DIR`/`subgraph`/`end`/`CLICK`/`DEFAULT`?** It includes `DEFAULT`, `DOWN`, but not `STYLE` etc. Thus a node id starting with `style`/`classDef`/etc. parses as keyword → error (`flow-singlenode.spec.js:270-301`), while `default` is allowed (`DEFAULT` in idStringToken, `flow.spec.js:71-80`), and `href`/`click`/`call` are accepted because these words are in `NODE_STRING` unless lexer keyword starts them? Careful: lexer has `"href"[\s]` requiring whitespace, so `href.node` doesn't match; `"class"` matches prefix of `class.node`? `"class"` rule has no word boundary and appears before NODE_STRING; Jison longest-match: `NODE_STRING` matches `class.node` (longer) so it wins. For exact `class` followed by space, `"class"` wins. For `classDef`, `"classDef"` longer than `"class"`; both keyword. For `style` exact, `STYLE` wins; `style.node` longer NODE_STRING wins? But `flow-singlenode` expects `style.node` to throw because `style` keyword followed by `.`? Wait test string is `graph TD;style.node;style-node;style/node`; lexer `"style"` rule matches `style` (5 chars) while NODE_STRING matches `style.node` (10 chars) — longest wins should be NODE_STRING, so why throw? Perhaps Jison lex priority uses first match, not longest? Jison's default is longest match with earlier rule tie-break, but in flex lex longest. Hmm test expects throw; maybe because `style.node` has `.` in NODE_STRING yes, so it would be NODE_STRING. Wait test constructs `const str = ...` and `const vert = getVertices()` before parse, then `expect(()=>parse(str)).toThrowError()`. But is `style` keyword matched at start because regex rules include exact `"style"` and Jison lex actually matches first applicable rule if longest? Let me not over-theorize; the spec says keywords at start throw, `default|href|click|call` work. This must be enforced by our lexer. Why `href.node` works? `"href"[\s]` requires space; `"class"` / `"style"` perhaps lexer rule has priority? In any case port the spec behavior: exact keyword prefixes `graph/flowchart/flowchart-elk/style/linkStyle/interpolate/classDef/class/_self/_blank/_parent/_top/end/subgraph` at start of node id throw; `default`, `href`, `click`, `call` work; keywords in middle/after `_`, `.`, `-` work (`flow-singlenode.spec.js:217-319`). A hand-written lexer must decide keyword rules with word-boundary semantics similar to Pele's `kw()` (checks `!isWord(next char)`) — but note Pele's `kw` would treat `.` as non-word, so `style.node` still keyword; yet spec expects throw, matching Pele likely. For `node_style`, first char `n` fails keyword, then NODE_STRING consumes all. Good: key is keyword only at token start; `.` is not a word char so `style.node` throws. And `default` is in `idStringToken` so the parser can accept `DEFAULT` after `graph`? In Pele lexer, `default` probably emitted as `DEFAULT` token but `ID` includes DEFAULT for idString. Hmm how does `default.node` work? `default` is not in keyword-ish rule with boundary; Pele lexer may emit `NODE_STRING` for `default.node` and `DEFAULT` for exact `default`? Not critical; specs define target behavior.
6. **Quoted strings and escaped quotes**:
   - `A["text"]` label is `text` (became `STR` in state); text `'text'`, labelType `'string'`.
   - ``A["`markdown`"]`` → `MD_STR`, labelType `'markdown'`; can include newlines; closing is backtick+quote, so a backtick inside? ``"`The *bat*`"``. `MD_STR` excludes both `` ` `` and `"`.
   - A quote inside unquoted `text` triggers `STR` and errors (`flow-text.spec.js:514-533`); nested quote pairs error (`"This is a "()" in text"` expects `SQE`), escaped quotes in text error.
   - Edge quoted labels via pipe: `A-->|"text"|B` likely `text` returns STR type string; `A-- "text" -->B` edgeText `STR`. Double quotes around text are stripped by `STR` state already (the lexer `[^"]+` returns content without quotes), plus `addSingleLink`/`addVertex` strip one pair if still present.
   - `textNoTags` subgraph title `subgraph "Some Title"` yields labelType `'text'` (not `'string'`) per `textNoTags` (`flow.jison:526-527` returns type `'text'` for `STR`); bracket title `subgraph id["Title"]` uses `text` → type `'string'`. Spec `subgraph.spec.js:101-114` doesn't assert labelType for quoted, `flow-md-string.spec.js:59` asserts `'text'` for `subgraph "One"`.
7. **`%%` and comments**:
   - Only line-start comments removed (with optional leading spaces), `%%{...}%%` directive retained for directive extraction. `%%` mid-line is **not** a comment; e.g. `A --> B %% comment` likely parses weirdly/error.
   - Line with comment containing mermaid code must be fully ignored (`flow-comments.spec.js:138-153`).
   - Comments after final statement with multiple trailing newlines and no trailing newline (`flow-comments.spec.js:63-122`).
8. **Semicolon / trailing tokens**:
   - `A-->B;` separator consumes `;`; `A-->B ;` (space before `;`) may parse? `separator` after vertexStatement: `vertexStatement` can end with `node spaceList` branch, then `;` separator; works. `graph TD;A-->B;` works.
   - Multiple statements on one line separated by `;` (`graph TD;A-->B;B-->C;`) work because after first `;` document sees next statement line.
   - `graph TD;` followed by blank lines and comments.
9. **Subgraph quirks**:
   - `end` must be its own token; `end;` / `end ` accepted due to `"end"\b\s*` (`\s*` consumes trailing spaces); `end` with `;`? The semicolon is separate token; grammar `subgraph ... document end` expects `end` then `statement` returns; outer separator consumes `;`? For `subgraph ... end;` spec works (`subgraph.spec.js:93-99` etc).
   - Subgraph body `document` stops at `end`, which is a token; a line beginning `endpoint` is not `end` due to `\b` (so it is a node, not closing). `end` inside a label is text state/STR; okay.
   - Nested subgraphs: closing child adds its id to parent's document list; parent's `nodes` includes child id; outer `uniq` preserves subgraph id.
   - `subgraph` id starting with number `1test` works (NUM + NODE_STRING → idString for textNoTags? `textNoTags` includes NUM).
   - `subgraph Some Title` (multiple words, no brackets): title becomes text, id auto `subGraphN`; spec is `it.skip` but `subgraph.spec.js:129-142` (dashes) and old style `subgraph old style that is broken` (115-128) expect title exact; single-word `subgraph One` id=One. `subgraph myTitle   ` trailing spaces trimmed? title trimmed; `subgraph myTitle   ` id `textNoTags` includes SPACE so `id.text.trim()` → myTitle; condition `_id === _title && /\s/` true because untrimmed text has spaces? Then id would be auto! Wait spec `subgraph myTitle   \n\n c-->d` (`subgraph.spec.js:189-206`) doesn't assert id, only edge type; but docs 96 uses `subgraph one` no trailing spaces. Need replicate condition exactly: `if (_id === _title && /\s/.exec(_title.text)) id=undefined` uses untrimmed `_title.text`; so trailing spaces after single-word title force auto id. Pele does same? `textNoTags` likely includes trailing SPACE token? `separator` consumes newline after; SPACE before newline may be part of textNoTags (`SPACE` in textNoTagsToken). So yes, trailing spaces in title cause auto id. Trimming title later. Quirk to port.
   - Repeated subgraph ids merge; anonymous subgraphs always get distinct `subGraphN` even if same title (`flowDb.spec.ts` repeated ids section: "keeps distinct and anonymous subgraphs separate" expects 4 subgraphs `A`, `B`, `subGraph2`, `subGraph3`).
   - `subgraph A` with no body / empty subgraph: `nodes=[]`, pushed to subGraphs; in `getData` `subGraphDB` only marks isGroup if `nodes.length > 0`, but the subgraph node is still pushed with `isGroup:true` in the branch (unless collapsed); test "merges an empty first declaration with a later one containing a nested subgraph" covers empty first merging.
   - Direction statement inside subgraph has `{stmt:'dir'}` and is not included in nodes; `dir` last wins.
10. **`&` chaining**:
    - Precedence: `A & B --> C & D` creates 4 edges in order A→C, A→D, B→C, B→D (`flow-vertice-chaining.spec.js:84-145`); `A --> B & B2 & C --> D2` creates 6 edges A→B, A→B2, A→C, B→D2, B2→D2, C→D2 (`flow-vertice-chaining.spec.js:146-185`); `A & B e1@--> C & D` only first/last gets id e1, rest synthetic (`flow-node-data.spec.js:293-307`). Linked node groups `stmt` becomes the new group array; next link uses all nodes in that group as sources.
    - `&` inside `NODE_STRING` no spaces means a literal id char, as noted.
    - Inline classes with `&`: `A & B:::C1 & D:::C1 --> E:::C2` only B/D/E get classes; A none (`flow-style.spec.js:375-387`).
    - `A[ h ] -- hello --> B[" test "]:::exClass & C --> D` (`flow-vertice-chaining.spec.js:186-235`) — class on B, edge label applied to A→B and A→C (both targets from the group), B→D and C→D unlabelled.
11. **`@{}` / edge id lexer ambiguity**:
    - `A@{...}` is shapeData; `A e1@{...}`? `LINK_ID` regex requires `[^\s"]+@` followed by not `{` or `"` — for `A e1@-->`, after `@` is `-`, matches. For `A e1@{...}` after `@` is `{`, lookahead fails; probably lexes as `e1` then `@{...}` shapeData on vertex e1? Not documented; edge metadata uses `e1@{...}` on separate statement (verified in specs). `A@{ shape: ... }` uses no space; `A @{ ... }` with space? `LINK_ID`? `@` after space: `NODE_STRING A`, SPACE, `@{` matches `\@\{` (no rule requiring preceding node) → shapeData as separate statement? `vertexStatement` likely `node shapeData` requires no space in grammar (`node shapeData`) but `node` may include trailing spaceList? `flow.jison:409` `node spaceList` returns on space; then next line? Probably `A @{...}` may be parse error; docs/specs always no space. Pele `node()` checks `types[i] === SHAPE_DATA` directly, so no space.
    - `@{ label: "This is a }" }` — `}` inside quote is okay; `shapeDataStr` pushes/pops on `"`; note when `shapeDataStr` sees `"` it emits `SHAPE_DATA` token (empty-ish) and pops; then `}` pops shapeData. Consecutive `SHAPE_DATA` tokens concatenated. Be careful with `<br/>` conversion of newlines+indent inside quoted values: `yytext.replace(/\n\s*/g,"<br/>")`.
    - `@{ label: "x"}` vs multiline raw YAML: if no newline, FlowDB wraps with `{\n ... \n}`; if metadata includes newline, it does not wrap, so YAML expects root mapping with lines `shape: circle`; this is why `D@{\n shape: circle\n}` works (`flow-node-data.spec.js:149-166`). Implement a small YAML subset: comma/space-separated key:value pairs plus newline-separated; quoted strings; block scalar `|`; booleans true/false, numbers. Avoid full YAML dependency.
    - `shapeData` is grammar-level attached after node/vertexStatement; in `vertexStatement` `node shapeData` applies to last node of group; `node shapeData spaceList AMP…` applies to last node before `&` (`flow.jison:420-421`); `vertexStatement link node shapeData` applies to last endpoint (`403-404`). If metadata appears after a vertex that is a subgraph id, it is routed to subgraph metadata instead of node metadata (`flowDb.ts:155-160`); if it matches an edge id, routed to edge (`162-177`).
    - `edge animate` metadata key is `animate` (boolean), `animation` (string), `curve` (string; docs block 106 `curve: linear/natural`). Note `flow-lines.spec.js` uses `curve: basis` and `curve: stepAfter`; `curve` overrides `interpolate`. `getData` maps `curve` to edge `curve`, and `animate`/`animation` directly.
12. **Style/class parser quirks**:
    - `style A fill:#f9f,stroke:#333` splits styles by commas at `stylesOpt` level; `style A background:  #bbb` preserves double spaces (`flow-style.spec.js:137-149`); do not normalize/trim style strings (except maybe each style? Spec expects exact leading/trailing? `'background:  #bbb'` yes preserve interior; first style from `stylesOpt` includes leading? `stylesOpt` starts at style token; styleComponent includes SPACE so if `style S  background:#aaa` the extra SPACE after required SPACE would be part of style string leading space? specs have one space).
    - `classDef exClass background:#bbb,border:1.5px solid red` dots inside NODE_STRING; `font-size:50%` `%` in NODE_STRING; `stroke-dasharray: 9,5` commas inside a style are split into separate style entries by grammar unless escaped `\,` (NODE_STRING includes `\` and `,`? `NODE_STRING` class lacks comma, so `9,5` in classDef without escaping splits at COMMA token; Mermaid's `addClass` escaped-comma logic handles `\,`). In docs block 88 `classDef animate stroke-dasharray: 9,5,stroke-dashoffset: 900,...` — wait `stroke-dasharray: 9,5` has a comma! Grammar `stylesOpt` splits at every COMMA; so styles become `['stroke-dasharray: 9', '5', 'stroke-dashoffset: 900', 'animation: dash 25s linear infinite']`? In `flow.jison` `styleComponent` doesn't include COMMA, so yes, `9` and `5` split. `addClass` joins with comma then converts commas to semicolons: `stroke-dasharray: 9;5;...` — maybe Mermaid ignores? Docs block 88 only needs to parse, not exact style semantics. Note as a quirk: commas in CSS functions need escaping for classDef.
    - `linkStyle 0,1` numList; `linkStyle default` keyword; `linkStyle` style without `interpolate`; `linkStyle default interpolate basis` with no style; all six productions (`flow.jison:562-575`).
    - `linkStyle` out-of-bounds throws exact message; this is a parser-time validation (edge count known while parsing sequentially).
    - `class`/`classDef` ids can contain `,` as list separator; `class a,b exClass`; `classDef firstClass,secondClass`; `setClass` also matches edges and subgraphs. The `class` statement uses `idString` for vertex list and `idString` for class name; class name could be a number? fine.
    - `click` target can be unsafe JS property names `__proto__`/`constructor` (`flow.spec.js:215-248`) — model must use a map without prototype pollution issues; in Zig an arena hash map/array keyed strings avoids JS property collision. Likewise `classDef __proto__`, subgraph id `__proto__`.
13. **Unicode and HTML**:
    - Unicode ids/labels via `UNICODE_TEXT` (non-ASCII letter ranges); examples `åäö`, `ÅÄÖ`, Cyrillic `Начало`, `éèêàçô`, `This ❤ Unicode`, emoji? Docs block 2 `id["This ❤ Unicode"]` uses quoted string state so emoji works; unquoted emoji would not match `UNICODE_TEXT` range (only letters in listed ranges; `❤` not included) → use quoted labels or extend? Mermaid's `NODE_STRING`/UNICODE_TEXT ranges exclude symbols like ❤ outside quotes; docs block 2 is quoted so okay. Our lexer should ideally accept broader Unicode letters/UTF-8 in labels; but to match Mermaid, non-ASCII in ids/labels needs either quoted or the listed ranges. Note text state `TEXT` excludes `[](){}|"` and includes all Unicode (except state transitions), and `STR` accepts all chars; so quoted/round/square labels can hold emoji.
    - `<br>` and `<br/>` are copied into label text (specs assert `'A <br> end'`, `'Chimpansen hoppar åäö  <br> -  ÅÄÖ'`, edge label `'text space'` etc.). The lexer does not convert `<br>`; rendering/line splitting later handles it. `TAGSTART`/`TAGEND` are part of `text` token list (`flow.jison:599`), so `<` and `>` in labels are preserved as separate tokens and concatenated. Note `<` triggers `TAGSTART` token in INITIAL; inside `text` state `TEXT` includes `<`? `TEXT` excludes only brackets/braces/pipes/quotes, so `<` in `text` state is part of `TEXT`, unless lexer has `"<"` rule active in all states? Jison rules without state prefix apply only to INITIAL (inclusive? Jison default start condition is INITIAL only). In `text` state, the explicit `<text>[^\[\]\(\)\{\}\|\"]+` matches `<` as TEXT. Outside, `A < B` may trigger `TAGSTART`, etc. For shape labels `<` in unquoted may be an issue; quoted marks safe.
    - Backslash in labels: `c:\\windows` is kept (`flow-text.spec.js:448-455`); trap shape uses backslash delimiters; `\` is in NODE_STRING so bare ids can contain backslash? `flow-singlenode.spec.js:37` includes `\\` special char id.
14. **Error recovery / parse errors**:
    - Unmatched brackets/parens; nested brackets in unquoted label (`A[This is a () in text]` throws `got 'PS'`), `)` in square label throws `got 'PE'`, quote inside text throws `got 'STR'`, nested quotes throw `Expecting 'SQE'` (`flow-text.spec.js:510-534`).
    - Ellipse with `(` doesn't hang; throws (`flow-text.spec.js:443-446`).
    - Invalid shape names throw with exact messages (`flow-node-data.spec.js:202-215`).
    - linkStyle out of bounds exact message (`flow-style.spec.js:291-303`).
    - Max edges: upstream `maxEdges` default 500; throws `Edge limit exceeded...` when exceeding (upstream `flowDb.ts:324-334`). This is config-dependent and may be out of scope for parser core, but a model limit/diagnostic should be considered. Design doc mentions limits? Pele has 5,000 edges limit.
15. **Diagram-level metadata:**
    - `accTitle`/`accDescr` are statements anywhere in the document (including before edges). `accDescr { ... }` ends at first `}` even inside text; newlines preserved; `.trim()`.
    - `setDiagramTitle` not set by grammar; frontmatter `title:` is separate config/title (the 5 docs frontmatter examples include title, but flowchart model doesn't need it unless renderer emits `<title>`).
    - `classDef` `textStyles` behavior: any style containing substring `color` produces bgFill variant; specs assert only `styles`, not `textStyles` (except maybe none). Keep for completeness.
16. **`getData` node/edge ordering and IDs**:
    - Synthetic edge ids are generated twice in upstream: once in `addSingleLink` (`L_start_end_counter` with counter based on existing pair count) and then again in `getData` (`getEdgeId(start,end,{counter:index,prefix:'L'},rawEdge.id)`), which can overwrite the synthetic id with a different counter (index-based) when no user id. Example `flow-node-data.spec.js:293-307` asserts `L_A_C_0`, `L_A_D_0`, `L_A1_D1_0` (not index) — wait `getData` uses `getEdgeId(start,end,{counter:index},rawEdge.id)` with `rawEdge.id` passed as `id`; `getEdgeId` returns `id` if truthy, so raw synthetic id survives! The fourth argument `rawEdge.id` preserves the parser-generated id. For user-defined id, rawEdge.id returned. So edge ids stable. Good.
    - Node `domId` `flowchart-<id>-<vertexCounter>`; counter increments every `addVertex` call even for existing vertices (`flowDb.ts:200-203`), so ids depend on call count; not asserted in ported specs except maybe getData snapshot? Not in listed specs. We can omit domId or make deterministic.
    - `vertexCounter` increment on every `addVertex` call (including updates) — upstream quirk; not part of essential model.
    - Edges array ordering: created in nested loop order (`start` outer, `end` inner) from `addLink`; when chaining, each link adds edges in order (`flow-vertice-chaining.spec.js` asserts exact order). Subgraph nodes array order reversed chain order. Vertices Map order is first-add order.

---

## 8. Proposed Zig data model (parser/model layer)

Arena-owned, deterministic, no hash-map iteration in output. Suggested types (all strings `[]const u8` slices into source or arena):

```zig
pub const Direction = enum { TB, TD, BT, LR, RL, BR };

pub const LabelType = enum { text, string, markdown }; // maybe `quoted`/`markdown` names match specs

pub const Shape = enum {
    // legacy grammar types + canonical metadata shapes; or:
    unknown,
    square_rect, rounded_rect, rect, rounded, stadium, subroutine, cylinder,
    circle, double_circle, ellipse, diamond, hexagon, odd, trapezoid,
    inv_trapezoid, lean_right, lean_left,
    // @{} shape registry (aliases normalized): see §4.3 list
    manual_file, manual_input, docs, procs, paper_tape, subproc, cyl,
    datastore, dbl_circ, notch_rect, lin_rect, sm_circ, framed_circle,
    fork, hourglass, comment, brace_r, braces, bolt, doc, delay, das,
    lin_cyl, curv_trap, div_rect, tri, win_pane, f_circ, lin_doc,
    notch_pent, flip_tri, sl_rect, processes, flag, bow_rect, cross_circ,
    tag_doc, tag_rect, collapsed_group, icon, icon_circle, icon_square,
    icon_rounded, image_square,
};

pub const Vertex = struct {
    id: []const u8,
    text: []const u8 = "",        // label text (trimmed, quote-stripped)
    label_type: LabelType = .text,
    shape: Shape = .unknown,       // legacy grammar type or metadata shape
    legacy_type: ?[]const u8 = null, // "square"/"round"/... for spec assertions if kept
    styles: []const []const u8 = &.{},
    classes: []const []const u8 = &.{},
    props: []const Prop = &.{},    // [|field:value|] single prop (maybe map)
    metadata: []const u8 = "",     // raw shapeData? or parsed fields
    icon: ?[]const u8 = null,
    form: ?[]const u8 = null,
    pos: ?[]const u8 = null,
    img: ?[]const u8 = null,
    constraint: ?[]const u8 = null,
    asset_width: ?f64 = null,
    asset_height: ?f64 = null,
    link: ?[]const u8 = null,
    link_target: ?[]const u8 = null,
    tooltip: ?[]const u8 = null,
    have_callback: bool = false,
    dir: ?Direction = null,       // rare
};

pub const Edge = struct {
    id: []const u8,               // user id or generated L_<start>_<end>_<n>
    is_user_defined_id: bool = false,
    start: []const u8,            // node or subgraph id
    end: []const u8,
    kind: ArrowType,              // arrow_open, arrow_point, arrow_cross, arrow_circle,
                                  // double_arrow_point/cross/circle
    stroke: Stroke,               // normal, thick, dotted, invisible
    length: u8,                   // 1..10 (Mermaid clamps >10 to 10)
    text: []const u8 = "",
    label_type: LabelType = .text,
    style: []const []const u8 = &.{},
    interpolate: ?[]const u8 = null,
    curve: ?[]const u8 = null,
    animate: ?bool = null,
    animation: ?[]const u8 = null,
    classes: []const []const u8 = &.{},
};

pub const Subgraph = struct {
    id: []const u8,
    title: []const u8,
    label_type: LabelType = .text,
    nodes: []const []const u8 = &.{}, // strings; includes nested subgraph ids; source order reversed per chain
    dir: ?Direction = null,
    classes: []const []const u8 = &.{},
    metadata: []const u8 = "",        // raw parsed @{ } or structured view/algorithm
    view_collapsed: bool = false,
    algorithm: ?[]const u8 = null,
    declaration_index: u32 = 0,       // source-order slot for colorIndex
};

pub const Class = struct {
    id: []const u8,
    styles: []const []const u8 = &.{},
    text_styles: []const []const u8 = &.{},
};

pub const Click = struct {
    callback: ?[]const u8 = null,   // without args or alphaNum name
    args: ?[]const u8 = null,       // raw? or parsed arg list
    link: ?[]const u8 = null,
    target: ?[]const u8 = null,
};

pub const Model = struct {
    direction: Direction = .TB,     // TD normalized to TB in getDirection? preserve TRaw for subgraph
    vertices: []Vertex or OrderedMap([]const u8, Vertex),
    edges: []Edge,
    subgraphs: []Subgraph,
    classes: OrderedMap([]const u8, Class),
    tooltips: OrderedMap([]const u8, []const u8),
    clicks: OrderedMap([]const u8, Click),
    acc_title: ?[]const u8 = null,
    acc_description: ?[]const u8 = null,
    default_interpolate: ?[]const u8 = null,
    default_link_style: []const []const u8 = &.{},
    // frontmatter/config optionally: title, htmlLabels, theme, look, layout
};
```

Notes on model representation:

- `vertices` needs stable insertion order for deterministic `getData().nodes` and lookups by id; either a dense array plus hash index, or small linear scan (Mermaid maps; diagram sizes usually small but flow-huge has 2 vertices/47k edges). Use an arena-backed array with a separate index map keyed by id; avoid iteration over hash map for output. Vertex update lookup can reuse index.
- `edges` is a dense array; order of creation is semantic (linkStyle indices, `getData` order, tests assert `edges[0]`, `edges[1]`, `edges[3]`). Never sort.
- `subgraphs` is a dense array in **close/creation order**, but repeated ids merge into existing; `getSubGraphs` returns this array. Keep `subgraph_count` for auto ids. Keep `metadata.view` and `metadata.algorithm`.
- For the parser's **document** model, mimic Mermaid's framed recursive document or an explicit stack (Pele uses frames to avoid recursion): maintain a stack of open subgraphs, each with an `id/title/label_type` header, a list of collected doc items (ids/arrays/dir objects), and parent collect flag. When `end` closes a frame, call `addSubGraph(frame.id, list, frame.title)` and push the returned subgraph id into parent list if parent is collecting. This reproduces Mermaid's reverse-chain member order, nested inclusion, direction statements inside subgraphs, and repeated-id merging. Don't collect top-level node lists (not needed; top-level `collect=false`).
- `node` returns a list of ids (left-to-right) and `pendingData` for `@{}` on the last id before `&` etc. Follow grammar's `vertexStatement` order and concatenation `[node, ...previous]` if porting exact `subgraph.nodes` ordering / spec assertions; or keep source order and adapt tests (but expected spec values are reversed; decide consciously).
- `destructLink` should return `{kind, stroke, length}` or `INVALID` matching upstream. Implement `destructStartLink`/`destructEndLink` or equivalent table:
  - parse end token: last char `>`, `x`, `o`, else open; detect leading `<`/`x`/`o` → double; stroke from `=` prefix thick, `~` prefix invisible, `.` anywhere dotted; length = dots if dotted else line.length-1 (clamp 10).
  - parse start token only when inline label path: leading `<`/`x`/`o` → point/cross/circle else open; stroke from `=`/`.`; reconcile types/strokes as above.
  - `~~~+` directly gives stroke invisible, kind open.
- Shape mapping: parse bracket form → legacy type string and canonical shape; parse `@{shape}` via registry/alias table. Keep both if spec exposes `.type` (legacy) and `getData().shape` (canonical). A table of alias→canonical is small (~70 entries). Shape validation: reject uppercase/underscore and unknown names with exact error messages.
- Styles: store raw style strings exactly as grammar concatenates them, split on COMMA at `stylesOpt` level. Do not trim (except maybe metadata values/keys per YAML). For `classDef` and `addClass`, implement Mermaid's comma/escape transform if tests assert styles; otherwise store raw list and resolve at layout. `textStyles` computed for any style containing `color` with `fill`→`bgFill`.
- Metadata parser: implement a small YAML-like parser for `shapeData` (not a full YAML dep):
  - Accumulate `SHAPE_DATA` tokens (concatenate raw chunks; note quoted values already have `\n\s*` → `<br/>` from lexer, and outer braces stripped).
  - If no newline, parse as inline mapping `key: value` separated by commas; if newline present, parse line-oriented `key: value` plus YAML block scalar `label: |` (preserve newlines and trailing newline). Quoted values may contain `}`/`@`/`:`, `\n` (double-quoted multi-line already converted to `<br/>` by lexer). Handle booleans `true/false`, numbers for `w/h`, and strings; keep unknown keys.
  - Recognize `shape`, `label`, `labelType`, `icon`, `form`, `pos`, `img`, `constraint`, `w`, `h`, `animate`, `animation`, `curve`, `view`, `algorithm`; unknown keys should be tolerated/forwarded (e.g. `other: "clock"` in specs) and not error.
  - `shape` validation runs when applying to a vertex; `rect_left_inv_arrow` rejected by underscore check; unknown shape error.
- Interactivity: store `Callback{name, args}` and link/tooltip per node. No DOM callbacks; model just records. For strict mode, either still record (specs spy on DB setter) or have a flag; parser layer should record, renderer decides.
- Error type should carry offset/line/column and token kind for future diagnostics; specs only assert throw/message substrings. Preserve exact messages where asserted (`No such shape`, `The index … for linkStyle is out of bounds…`, `got 'PS'`/`Expecting 'SQE'` style messages from Mermaid are Jison-generated; our ported specs may assert them; check adapter/test harness later).
- Frontmatter/directive handling is a layer above parser: split `---\n...\n---` before parsing, parse simple YAML subset for `title`, `config.htmlLabels`, `theme`, `look`, `layout`; directives `%%{init: ...}%%` maybe. The parser itself can assume preprocessed text (no frontmatter, comments removed, CRLF normalized, HTML attr quotes normalized). But if callers pass raw source, preprocess first; document this boundary.

### Arena / lifetime / zero-copy implications

- Use a caller-owned arena for the `Model` (design doc rule: parse and layout take an arena; no allocator in scene/svg).
- Zero-copy possibilities: ids, labels, style strings, and metadata values can often be slices into the source buffer **if** the source is immutable and lives as long as the model. But several operations mutate/transform text:
  - Frontmatter/directive removal and comment removal can be done by slicing line ranges (no allocation if you parse line ranges); trimming/quote stripping yields sub-slices. Markdown newline preprocessing and `<br/>` replacement in `shapeDataStr` is a rewrite (not a slice); `NODE_STRING` ids built from multiple tokens can be slices if contiguous in source (most are, since lexer tokens are contiguous, except spaces? `idString` can concatenate tokens; usually contiguous, but `A & B` separated by spaces are separate ids). If you need concatenated IDs/labels from multiple tokens, either track spans (`start..end`) when contiguous or allocate in arena. Labels in `text` state can be multiple tokens, often contiguous; unicode/text token boundaries are contiguous too. `idString` tokens like `DEFAULT`, `MINUS` are contiguous. Safe approach: lexer records `text` spans and token kinds; the parser slices `source[start..end]` for contiguous runs and falls back to arena concat only when tokens are separated by skipped whitespace (e.g., `textNoTags` subgraph title includes SPACE tokens, so title is contiguous including spaces; `text` tokens inside shape labels are contiguous including spaces? `[^...]+` consumes spaces as TEXT in text state, so contiguous; edgeText state `EDGE_TEXT` includes spaces? `<edgeText>[^-]|\-(?!\-)+` includes spaces, so contiguous; `STR` content contiguous; `MD_STR` contiguous; pipe `text` may include SPACE tokens only in some paths? `text` state `TEXT` includes spaces; `TEXT` char class allows SPACE as part of TEXT? The lexer has `[^\S\n\r]+ return SPACE` in INITIAL, but in `text` state the rule `<text>[^\[\]\(\)\{\}\|\"]+` matches spaces as part of TEXT? Jison lex rule order: `<text>[^...]+` matches spaces in text state; no `<text>` SPACE rule, so yes spaces inside text are consumed by TEXT. So most labels are contiguous slices.)
  - `shapeData` quoted-value newline replacement definitely needs arena allocation (`\n\s*`→`<br/>`, or if we avoid transform, store raw and handle at render; but specs assert `<br/>` in label after parsing, so allocate normalized label). Also quoted string `STR` strips quotes via slice; metadata `label: "..."` YAML parsing trims/quotes/unescapes (may allocate or slice if simple).
  - Subgraph title: `.trim()`; no allocation if slice. `nodes` lists need arena arrays; `subgraphs` arrays grow as documents close, requiring arena allocation or a fixed/growable buffer; repeated merges append.
  - Edge id generation `L_<start>_<end>_<n>` requires formatting into arena strings.
  - Auto subgraph id `subGraph<N>` requires formatting.
  - Normalization: frontmatter/comment stripping may leave gaps; easier to allocate a cleaned buffer in arena or parse line ranges with offset mapping. CRLF normalization requires a copy if original source is to remain untouched; alternatively lexer treats `\r\n` as newline tokens and slices never include CR? Slicing labels across CRLF could include `\r`; better normalize to arena copy or have lexer skip `\r`. Design doc permits source text plus arena; suggest preprocessing into an arena-owned cleaned source (or require caller to pass preprocessed text) so slices into cleaned source are stable.
  - Source lifetime: every `[]const u8` in the model borrows either the cleaned source buffer (must outlive model; document) or the arena. If using `std.heap.ArenaAllocator` that is reset after rendering, callers must not outlive the arena; model methods can return slices valid until arena deinit. Document that `Vertex.id`/text/style etc. are **not** owned copies; if caller mutates source buffer, model invalidates.
  - Zero-copy blockers summary: (1) preprocessing rewrites CRLF/HTML attr quotes/comments/frontmatter; (2) `<br/>` transform in shapeData quoted strings; (3) trimmed/quote-stripped strings are slices (fine) but quote stripping in `addVertex` after sanitize may produce sub-slice; (4) concatenated tokens separated by whitespace (subgraph titles with spaces? still contiguous; `textNoTags` includes SPACE token contiguous; `text` state contiguous; but `arrowText`? pipe text contiguous; `style` tokens may have whitespace and token concatenation; `idString` adjacent tokens contiguous unless lexer skipped something); (5) generated ids `L_…`, `subGraphN`; (6) metadata parsing/YAML keys/values if unescaped; (7) sorting/dedup arrays. Plan to use arena for any non-contiguous string and for all slices located in a normalized source buffer.

### Layout inputs the renderer needs (beyond parse tests)

From model / `getData` semantics:

- Node visual shape (canonical `Shape`), label text + `labelType`, label metadata (`icon`, `img`, `form`, `pos`, `constraint`, `w/h`, `icon`), plus label inline `<br>`/markdown/newlines (renderer decides text wrapping/line splitting; parser stores raw text as Mermaid, converting only shapeData `\n\s*`→`<br/>`; `<br>` stays text).
- Node styles: per-vertex `styles` strings and resolved class styles (`classes` + classDef definitions + default class), edge styles/default styles, interpolation/curve (`defaultInterpolate`, per-edge `interpolate`/`curve`), stroke thickness/dash from style (`stroke-dasharray`, `stroke-width`) — parser stores raw CSS declarations; layout/svg can parse as needed.
- Edge endpoints (node/subgraph ids), arrow kinds at both ends (from `ArrowType` + `destructEdgeType`: start none/point/circle/cross; end none/point/circle/cross), stroke pattern (`normal/thick/dotted/invisible`), `length` (`minlen` rank span), edge id (for classes/animate), label text/type, animation metadata.
- Subgraph containment: which subgraph each node belongs to (`parentId`), nested subgraph ids in `nodes`, subgraph `dir` (per-subgraph direction; `undefined` → inherit graph direction if `inheritDir` config), subgraph `title`, `labelType`, classes/styles, `metadata.view` (`collapsed` → collapsed node; hides members; edge redirection), `metadata.algorithm`, `colorIndex` (source-order slot for palette). Layout needs to resolve the same collapsed-group projection or a helper that produces `nodes`/`edges` equivalent to `getData`.
- Graph `direction` (TB/TD/BT/LR/RL/BR; normalized TD→TB for layout; preserve subgraph `TD` string maybe normalize at layout boundary), accTitle/accDescription (accessibility SVG `<title>`/`<desc>`), title from frontmatter.
- `&`/chaining edge order and vertex insertion order for deterministic node order and ID generation; classes for subgraphs (e.g. `class S hot`), edges (inline `:::` and `class`), node click/link/tooltip metadata (for SVG `<a>`/`title>`/data attributes if rendered).
- Collapsed subgraph handling and inherited direction are explicitly listed as initial gaps in `docs/slop/design.md` ("Subgraph endpoints, collapsed subgraphs, and per-subgraph direction are known gaps… named skips until implemented"); model must still parse and expose them so layout can later use them (docs examples 99,100,101,102 force at least parsing).

---

## 9. Notable gaps/risks for implementation

- `flowChartShapes.spec.js` (legacy dagre-d3 shape details) is not ported; the canonical shape registry (`shapes.ts`) is not vendored in `corpus/`. The parser only needs to accept/validate names and map aliases; actual shape geometry is a layout/renderer concern. Consider adding the alias table from the pinned `shapes.ts` to `docs/slop/` or tests (with MIT attribution) rather than copying code.
- Mermaid's `sanitizeText`/DOMPurify behavior in strict mode is deliberately not reproduced (`SKIPPED.md`: store text as written, escape in SVG). Be consistent: store literal `<`, `&`, `#…;`, `<br>`, quotes-stripped text; escape at write time.
- `flowDb.spec.ts` tests call `flowDb.addClass`, `addLink`, `addVertex`, `updateLinkInterpolate`, `addSubGraph`, `getData` directly (not through parser) with JS object shapes; our Zig model API doesn't need to mirror JS object shape, but ported spec behavior must be translated (e.g. `addVertex(id, {text,type}, ...)`). Check `corpus/mermaid-12.1.0/specs/flowchart/adapter.js` (referenced in all specs but not listed by `find`? Only spec files listed; adapter may be generated/absent—confirm before porting tests).
- `subgraph.spec.js` nested tests assert `subgraph.nodes` **reversed** chain order; if we choose source order in the model, ported tests will need adaptation or an explicit compatibility note in `docs/slop/`.
- `getData()` node order and collapsed edge redirection have subtle semantics (outermost collapsed ancestor, self-loop drop, declaration-order colorIndex); either implement in model or document as layout helper.
- Some grammar tokens (`UNIT`, `PCT`, `TESTSTR`, `href` state, `vertex` state, `shapeDataEndBracket`) are dead; do not assume they exist in lexer.
- `subgraph` with no id/title (`subgraph separator document end`) calls `addSubGraph(undefined,…)` upstream and likely crashes; guard/reject cleanly in Zig and record divergence if needed.
- `flow-direction.spec.js:18-31` expects `subgraph.dir === undefined` with default config when no explicit `direction`; if `inheritDir` is true in config it falls back to graph direction (`flowDb.ts:709-715`). Check default config of flowchart in pinned Mermaid (`inheritDir` default maybe true? Spec expects undefined so default is false/undefined in test config).
- `flow-style.spec.js:359-372` spies on `log.warn`; a Zig port needs a diagnostic/warning sink or accept divergence documented in `docs/slop/`.
- `flow-huge.spec.js` skipped performance case (47,917 edges) suggests test suite won't force huge edge performance, but our parser should avoid O(n²) edge id lookups (`existingLinks` filtering in upstream is O(E) per edge; a Zig parser can use a map/pair counter for synthetic ids).
