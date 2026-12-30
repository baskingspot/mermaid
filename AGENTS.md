# AGENTS.md

Working notes for AI coding agents in baskingspot/mermaid.

## What this is

Mermaid diagrams to SVG in Zig, with no browser and no Node. It is incubating: unstable, with no promises about its API.

All 33 Mermaid 12.1.0 docs types are implemented over the layered pipeline in `docs/slop/design.md`. `docs/slop/divergences.md` records every known difference from Mermaid, and `docs/slop/performance.md` records the benchmark baseline. Read those before changing behavior; `docs/slop/references.md` records what was checked in Pele and mermaid-rs-renderer.

## Sources of truth

- Mermaid 12.1.0 (`mermaid@12.1.0`, commit `21f72f07ea22c0af48a3149c550654e80d8e40cb`) is the syntax authority. Its Jison grammars are under `corpus/mermaid-12.1.0/grammar/`.
- `corpus/mermaid-12.1.0/specs/` holds the parser specs ported from that tag, with `SKIPPED.md` per type. `corpus/mermaid-12.1.0/suites/` records the upstream file mapping.
- `corpus/mermaid-12.1.0/docs/` holds the code blocks from the official syntax docs, one JSON array per type.
- `corpus/official/` holds mermaid.js-rendered SVGs and their `.mmd` sources for visual comparison. They are references, not byte-for-byte targets.
- Do not edit files under `corpus/`. Record every divergence from Mermaid in `docs/slop/`, with the input and the behavior.
- If code, data, or tests come from Pele or mermaid-rs-renderer, add it to `THIRD_PARTY.md` with the license. Both are MIT.

## What the org has

`baskingspot/svg` renders SVG to caller-owned pixels, including text when the caller supplies font faces (`baskingspot/font`), at any size. It does not draw `foreignObject` (mermaid emits plain `<text>`), `vector-effect`, scripts, or animation. `baskingspot/raster` fills and strokes paths and glyph outlines, with `Workspace`/`GrowingScratch` for larger canvases; it does not load fonts. `baskingspot/font` parses and shapes OpenType fonts and returns outlines. None of these is a runtime dependency of mermaid: mermaid emits self-contained SVG with `<text>` and a generic `font-family`, which svg can parse and rasterize with a caller font for visual checks. `baskingspot/text` has Unicode data and segmentation, not font metrics. `baskingspot/testingx` runs tests and benchmarks, `baskingspot/cli` parses flags, and `baskingspot/stdx` holds containers and strict parsers.

## Environment

Zig 0.17, the current stable. The flake is the tool contract, from `baskingspot/nix`: direnv loads the dev shell from `.envrc`, which provides Zig, `ziglint`, and the base tools. Nothing comes from the system PATH. The shell is already in it, so run commands directly. For another directory's dev shell, use `direnv exec <dir> <command>`. The justfile is the command interface: `just test`, `just lint`, `just ci`. Run `just fmt` before you commit.

`build.zig.zon`'s `minimum_zig_version` names the release line, and the flake follows it with `zig.fromBuildZon`. A repo that must also build on the previous release imports that version too, gives it its own shell, and runs the suite there. Say which versions this repo supports here, in this paragraph, so there is one place to look.

## Rules

- Commit messages are one line, `area: summary`, and every commit is signed. Do not rewrite pushed history.
- Gate commands on their exit codes, and claim only what you ran.
- Format with `ziglint fmt` and lint with `ziglint`. `just fmt` and `just lint` run both.
- A dependency a user does not need is lazy. Call `b.dependencyLazy`, and put every use that needs a value inside `if (dep) |d| { ... }`. The first configure pass returns null, and the build runner fetches the package after it. An unwrap outside that block panics, and it reads as a broken build script. A warm `zig-pkg` hides this, so check with `rm -rf zig-pkg .zig-cache && zig build test`.
- This repo's GitHub settings come from `baskingspot/.github`, with `just settings`. Do not change them by hand.
- To graduate the project, follow the `baskingspot-new-repo` skill: logos, a real README, and the audit passing.

## Changelog

`CHANGELOG.md` is one file, Keep a Changelog format, newest first. Add a bullet
under `## [Unreleased]` in the same change that alters something a user can
notice: the public API, expected behavior, performance a benchmark row would
show, a supported backend, or the build requirements. Docs, CI, and internal
refactors do not need one unless they change how someone uses the package.

Write from the user's side: what changed, and what they must do about it. Name
the symbol, flag, or error. One line, under Added, Changed, Fixed, or Removed.

To release, run `release-prep.py VERSION` in the repo, with the script from
`baskingspot/.github`, review the diff, commit it signed, push, then
`gh workflow run release.yml -f version=X.Y.Z`. The prep moves the Unreleased
section into a dated heading, sets `.version` in `build.zig.zon`, and points the
install command at the tag. The workflow changes no files and creates no commit,
and it refuses a version the changelog does not carry. Do not tag by hand.
