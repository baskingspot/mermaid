# mermaid: Mermaid diagrams to SVG in Zig, with no browser and no Node. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

markdown := "README.md AGENTS.md CHANGELOG.md THIRD_PARTY.md corpus/README.md corpus/manifest.json docs/slop docs/content docs/config.toml .github"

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
    baskingspot-lint src docs/examples
    ziglint fmt --check src docs/examples bench tests build.zig build.zig.zon
    nix fmt -- --ci
    oxfmt --check {{ markdown }}
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src docs/examples bench tests build.zig build.zig.zon
    nix fmt
    oxfmt {{ markdown }}
    just --fmt

[doc("Compile and run the guide examples as a separate consumer of the package")]
[group("docs")]
doc-examples:
    cd docs/examples && zig build test --summary all

[doc("Build the site into zig-out/site/mermaid/: the guide (Zola, from docs/) and the API reference (docgen JSON, rendered by the theme's api.html) under api/. The router in baskingspot/site serves /mermaid/... from it")]
[group("docs")]
doc: api
    baskingspot-docs build mermaid

[doc("Edit the guide with live reload (http://127.0.0.1:1111), API reference included")]
[group("docs")]
guide: api
    baskingspot-docs serve mermaid

# The API reference data. docgen comes from the baskingspot flake's docs shell,
# so this is not a Zig build dependency.
[private]
api:
    docgen --root src/root.zig --title mermaid --repo-url https://github.com/baskingspot/mermaid --rev main --format json --out docs/data

[doc("Deploy the rendered docs to Cloudflare as an assets-only Worker (config in wrangler.jsonc). Needs CLOUDFLARE_API_TOKEN in the environment, plus CLOUDFLARE_ACCOUNT_ID if the token can see more than one account")]
[group("docs")]
doc-deploy: doc
    wrangler deploy

[doc("Everything CI runs: the unit tests, benchmark smoke, lint, the guide examples, and the site build")]
[group("ci")]
ci: test bench-smoke lint doc-examples doc
