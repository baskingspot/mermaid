# Corpus

Pinned inputs for parsing, layout, and rendering work. The corpus is not part
of the Zig package. `zig build` does not read it.

`manifest.json` records the upstream repositories, commits, paths, and counts.
`LICENSES/` holds the three license texts. Everything here comes from upstream
under the MIT license.

## Layout

- `mermaid-12.1.0/grammar/<type>/`: Mermaid's Jison grammars and their
  fixtures. This is the syntax authority.
- `mermaid-12.1.0/specs/<type>/`: Mermaid's parser specs, ported by Pele to
  its adapters, plus `SKIPPED.md` for each type. `SKIPPED.md` records every
  Mermaid test Pele skips and why.
- `mermaid-12.1.0/docs/<type>-docs.json`: arrays of Mermaid code blocks from
  the official syntax pages. 522 examples across 33 diagram types. Flowchart
  has 114 and sequence has 38.
- `mermaid-12.1.0/suites/*.mjs`: Pele's map from a diagram type to the
  upstream files it ports, its import rewrites, and its skips.
- `official/*.mmd` and `official/*_official.svg`: 78 diagram sources and SVG
  output rendered by mermaid.js, as published in mermaid-rs-renderer's
  comparison set. Three captures are Mermaid error pages; the visual suite
  skips them and compares the other 75. These are visual references, not
  byte-for-byte targets.

## Rules

- Do not edit files under `corpus/`. Record a divergence from Mermaid, with
  the input and the observed behavior, in the design notes.
- Add a file from a new upstream to `THIRD_PARTY.md` with its commit and
  license.
- Keep the vendored files out of formatter and linter paths. Only
  `corpus/README.md` and `corpus/manifest.json` are ours.

## Refresh

1. Pick a Mermaid release tag and record its commit.
2. Check out Pele at a commit whose `scripts/sync-specs.mjs` and
   `scripts/suites/` cover the tag. Run
   `node scripts/sync-specs.mjs <mermaid checkout>` to rebuild Pele's
   `tests/compat`, `tests/corpus`, and suites.
3. Copy the same paths listed in `manifest.json`. Replace the versioned
   directory name and update `manifest.json` with the new tag, commit, and
   counts.
4. Refresh `official/` from a mermaid-rs-renderer commit. Keep the `.mmd`
   source beside each `_official.svg`.
5. Update the license files if upstream changed them, and run `just ci`.
