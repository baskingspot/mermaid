# mermaid: Mermaid diagrams to SVG in Zig, with no browser and no Node. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

[private]
default:
    @just --list

[doc("Unit tests")]
[group("test")]
test:
    zig build test --summary all

[doc("Run the separate pinned baskingspot/svg + DejaVu consumer check; not part of ci while svg and font are incubating")]
[group("test")]
svg-consumer:
    zig build svg-consumer -Dsvg-consumer=true --summary all

[doc("Run benchmarks in ReleaseFast; arguments pass to the suite: just bench --benchtime=250ms --filter=Text")]
[group("bench")]
bench *ARGS:
    zig build bench -- {{ ARGS }}

[doc("Run every benchmark once: proves the suite builds and runs, without measuring")]
[group("bench")]
bench-smoke:
    zig build bench -- --benchtime=8x --count=1 --no-env

[doc("Build and install the mermaid CLI into zig-out/bin/mermaid")]
[group("cli")]
cli:
    zig build cli

[doc("Run the mermaid CLI: just render -o out.svg diagram.mmd, or pipe a diagram on stdin")]
[group("cli")]
render *ARGS:
    zig build run -- {{ ARGS }}

[doc("Lint Zig, Nix, Markdown, the workflows, and this justfile: ziglint (rules and fmt), baskingspot-lint, nix fmt, oxfmt, actionlint, zizmor, and just --fmt")]
[group("lint")]
lint:
    ziglint
    baskingspot-lint src
    ziglint fmt --check src bench tests build.zig build.zig.zon
    nix fmt -- --ci
    oxfmt --check README.md AGENTS.md CHANGELOG.md THIRD_PARTY.md corpus/README.md corpus/manifest.json docs/slop .github
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src bench tests build.zig build.zig.zon
    nix fmt
    oxfmt README.md AGENTS.md CHANGELOG.md THIRD_PARTY.md corpus/README.md corpus/manifest.json docs/slop .github
    just --fmt

[doc("Everything CI runs")]
[group("ci")]
ci: test bench-smoke lint
