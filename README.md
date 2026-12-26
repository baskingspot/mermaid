# mermaid

Mermaid diagrams to SVG in Zig, with no browser and no Node.

This project is incubating. It is unstable, its API will change, and it is not
ready to depend on.

The repository is a scaffold. It holds the pinned Mermaid 12.1.0 corpus and
the design notes. No renderer is implemented.

## What is here

- `corpus/` holds the source of truth: the Mermaid 12.1.0 Jison grammars,
  parser specs, official syntax examples, and mermaid.js reference renders.
  `corpus/README.md` lists the pins and the refresh procedure.
- `docs/slop/design.md` describes the proposed pipeline and the open decisions.
- `docs/slop/references.md` records what was checked in Pele and
  mermaid-rs-renderer.

## Install

```sh
zig fetch --save git+https://github.com/baskingspot/mermaid
```

## Work on it

Direnv loads the dev shell, and `just ci` runs what CI runs.

## License

MIT. See `LICENSE`. `THIRD_PARTY.md` lists the corpus sources and their terms.

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
