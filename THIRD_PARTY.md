# Third party

The corpus under `corpus/` comes from these projects, and `src/text.zig` adapts
text-measurement tables from Pele. The license texts are in `corpus/LICENSES/`.

## Mermaid

- Repository: https://github.com/mermaid-js/mermaid
- Version: `mermaid@12.1.0`, commit `21f72f07ea22c0af48a3149c550654e80d8e40cb`
- License: MIT, `corpus/LICENSES/mermaid-MIT.txt`
- Files: the Jison grammars and fixtures in `corpus/mermaid-12.1.0/grammar/`,
  the parser specs in `corpus/mermaid-12.1.0/specs/`, and the syntax examples
  in `corpus/mermaid-12.1.0/docs/`. The spec files carry their own copyright
  headers.

## Pele

- Repository: https://github.com/obsidianmd/pele
- Version: 1.13.0, commit `3a2f075ee0c3d914f0fad3545fc0f193693975ac`
- License: MIT, `corpus/LICENSES/pele-MIT.txt` (Copyright (c) 2026 kepano)
- Files: the corpus extraction in `corpus/mermaid-12.1.0/` and the suite map
  in `corpus/mermaid-12.1.0/suites/`. Pele's sync script produces the grammar,
  spec, and docs files from Mermaid.
- Code: the 95-entry Arial regular and bold advance tables and the
  wide/zero-width classification from `src/text/measurer.ts` and
  `src/text/metrics.ts`, adapted into `src/text.zig`. Copyright (c) 2026
  kepano, MIT.

## mermaid-rs-renderer

- Repository: https://github.com/1jehuang/mermaid-rs-renderer
- Commit: `3726ccbffe0e8032361eb9668694b24f77858060`
- License: MIT, `corpus/LICENSES/mermaid-rs-renderer-MIT.txt` (Copyright (c)
  2026 mermaid-rs-renderer contributors)
- Files: the `.mmd` sources and mermaid.js-rendered `_official.svg` files in
  `corpus/official/`.
- Reference reading only: `src/text_metrics.rs`, `src/layout/text.rs`, and
  `src/unicode_width.rs` (font loading, fallback width, and Unicode width
  rules) were read for comparison. No code or data from them has been adapted
  into this repository; add a code bullet if that changes.

Add a section here when code, data, or tests are taken from another project,
with the file, commit, and license.
