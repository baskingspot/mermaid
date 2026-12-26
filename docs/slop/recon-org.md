# Org and ecosystem reconnaissance

Reconnaissance for baskingspot/mermaid, 2026-12-26. Read-only study of the baskingspot repositories, Zig 0.17 build wiring, and house conventions.

Scope: `/Users/matt/code/baskingspot/mermaid` and the local clones of `testingx`, `cli`, `stdx`, `text`, `svg`, `raster`, plus `baskingspot/nix` and `baskingspot/gh-actions`. No files were modified.

## Sync status vs GitHub

Command used per repo:

```sh
git -C <repo> log -1 --format='%H %cI %s'
git -C <repo> status --short
gh api repos/baskingspot/<repo>/commits/main --jq '.sha+" "+.commit.committer.date+" "+.commit.message'
```

| repo     | local HEAD                                              | GitHub main                                                   | match | local tree                                                                                                                                                              |
| -------- | ------------------------------------------------------- | ------------------------------------------------------------- | ----- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| testingx | `7dcee030c0dd7ddfbb20ff7c4f1ac6f433d9325a` (2026-12-25) | same sha, `ci: grant actions read for release CI guard`       | yes   | clean                                                                                                                                                                   |
| cli      | `ee766d524d113040774464d32347d9c55f8cbc9a` (2026-12-25) | same sha, same subject                                        | yes   | clean                                                                                                                                                                   |
| stdx     | `c8cf7f9f05ee3508d70e5dad4abb982bb1691813` (2026-12-26) | same sha, `sync: fix Mutex and Once layout as extern structs` | yes   | **dirty**: `src/base64.zig`, `src/set.zig` modified (alias cleanup: `std.mem`→`mem`, `std.Target`→`Target`; +16/-13). HEAD matches; do not build from the working tree. |
| text     | `616e57ad6d2f0ec52aabcbc3d71462ab69952e88` (2026-12-25) | same sha                                                      | yes   | clean                                                                                                                                                                   |
| svg      | `faffcceddae2106945f3719c95ac79dbd2171a8a` (2026-12-26) | same sha                                                      | yes   | clean                                                                                                                                                                   |
| raster   | `08e8fb35924a19a28820f58067841819cbfdd46f` (2026-12-26) | same sha                                                      | yes   | clean                                                                                                                                                                   |

Tags vs main (important for pinning):

- testingx: `v0.6.0` = `5e9447c6af8dc4c0733430a00c1722d8d8bcd29f`; main is 17 commits ahead (`7dcee03`).
- cli: `v0.4.0` = `63380aafadc6253150aaed83b2caf320b2766bf5`; main is ~19 commits ahead (`ee766d5`).
- stdx: `v0.10.0` = `f0c50a3a298a1a8f202d69185b3f56ac967383af`; main is 9 commits ahead (`c8cf7f9`).
- text, svg, raster, mermaid: **no tags**. Untagged repos must be pinned as `git+https://github.com/baskingspot/<repo>#<commit>` per org rules.

Zig: `zig version` → `0.17.1`. `zig env` reports `std_dir = /nix/store/x1rysr1y39l50p6pbbi3xlix49zdkl8w-zig-0.17.1/lib/std`; PATH zig is `/nix/store/8dhjc3xacn4gwiin5vf8xyyqslsbvnkv-zig-0.17.1-complete/bin/zig` (same release; the `-complete` store path also has ziglint).

---

## 1. Zig 0.17 build.zig wiring for the testingx runner and benchmarks

The canonical pattern is in `stdx/build.zig` (also `cli/build.zig`, `text/build.zig`).

`stdx/build.zig` verbatim excerpt:

```zig
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The only exported module. Everything below is developer-only: returning
    // early for a consumer keeps testingx and the docs steps out of its fetch
    // graph.
    const mod = b.addModule("stdx", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    if (b.pkg_hash.len != 0) return;

    // testingx provides the test runner and the bench engine. It is lazy
    // because only the root build uses it; a consumer never fetches it. On the
    // first configure pass it is not fetched yet, `dependencyLazy` returns
    // null, and the build runner fetches it and reruns this script.
    const testingx_dep = b.dependencyLazy("testingx", .{ .target = target }) catch null;
    const test_runner: ?std.Build.Step.Compile.TestRunner = if (testingx_dep) |dep|
        .{ .path = dep.path("src/runner.zig"), .mode = .simple }
    else
        null;

    const mod_tests = b.addTest(.{
        .root_module = mod,
        .test_runner = test_runner,
        .use_llvm = true,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    run_mod_tests.addPassthruArgs();
    const test_step = b.step("test", "Run stdx tests");
    test_step.dependOn(&run_mod_tests.step);
    ...
    if (b.lazyImport(@This(), "testingx")) |testingx| {
        const testingx_dependency = testingx_dep orelse unreachable;
        // testingx builds the suite in ReleaseFast/`.fast` and keeps each imported
        // module's own optimize mode, so bench gets its own optimized module.
        const bench_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .fast,
        });
        const run_bench = testingx.addBench(b, .{
            .module = testingx_dependency.module("testingx"),
            .root_source_file = b.path("src/bench.zig"),
            .imports = &.{.{ .name = "stdx", .module = bench_mod }},
            .target = target,
        });
        run_bench.addPassthruArgs();

        const bench_step = b.step("bench", "Run stdx benchmarks");
        bench_step.dependOn(&run_bench.step);
    }
}
```

Variant in `text/build.zig`: `const testingx = b.dependencyLazy("testingx", .{ .target = target }) catch return;` (returns instead of null runner), then `b.lazyImport(@This(), "testingx") |testingx_build|` for the bench step, with `.name = "bench-text"` and `.imports` pointing at a `.fast` copy of the module.

`build.zig.zon` lazy dependency, verbatim from `cli/build.zig.zon` and `stdx/build.zig.zon` (identical block):

```zig
    .dependencies = .{
        .testingx = .{
            .url = "https://baskingspot.dev/testingx/v0.6.0.tar.gz",
            .hash = "testingx-0.6.0-ib95-yaGAwC1_nvSTOk8ktbCgVfBtDAVTCjNKgXRxBeo",
            .lazy = true,
        },
    },
```

Testingx-side API (`testingx/build.zig`, v0.6.0 tag and main both):

```zig
pub const BenchOptions = struct {
    name: []const u8 = "bench",
    module: *std.Build.Module,        // pass dep.module("testingx")
    root_source_file: std.Build.LazyPath,
    imports: []const std.Build.Module.Import = &.{},
    target: ?std.Build.ResolvedTarget = null,
    optimize: std.builtin.OptimizeMode = .fast, // v0.6.0 spells .ReleaseFast, same enum value in 0.17.1
};
pub fn addBenchExe(b: *std.Build, options: BenchOptions) *std.Build.Step.Compile;
pub fn addBench(b: *std.Build, options: BenchOptions) *std.Build.Step.Run;
```

The generated bench main is `testingx/src/bench_main.zig`:

```zig
pub fn main(init: std.process.Init) !u8 {
    return testingx.benchMain(root, init); // root = `bench_root` import, must expose benchmarkMain
}
```

Suite root must expose `pub fn benchmarkMain(b: *testingx.B) !void`; `B` gives `b.add`, `b.addMod`, `b.loop()`, `b.run`, `b.setBytes`, `b.reportMetric`, `b.keepAlive`.

Gotchas:

- Keep `b.pkg_hash.len != 0` early return **after** the exported `b.addModule` and before any `b.dependencyLazy`/`b.lazyImport`. `testingx_dep` is null on the first configure pass; `unreachable` outside `if (testingx_dep) |dep|` panics. Verify with `rm -rf zig-pkg .zig-cache && zig build test`.
- The test suite's `mod` is Debug by default (unless `-Doptimize`); `testingx.addBench` keeps each module's optimize mode, so give bench its own `.fast` module (stdx/text do this). Benchmarks in Debug are noise.
- `.ReleaseFast` is a deprecated alias for `.fast` in 0.17.1 (`std/lang.zig:113-140`); house code now writes `.fast`, `-Doptimize=safe`, etc.
- `run_tests.addPassthruArgs()` forwards flags after `--` to the runner (e.g. `just test -- --filter=foo`).
- `b.addTest(... .test_runner = null)` uses the built-in runner, which is required for `--fuzz` (testingx's runner rejects fuzz mode with `@compileError`).

---

## 2. cli Args API and Zig 0.17 std process args / stdin / stdout / files

`cli/src/root.zig` exports:

```zig
pub const Args = @import("Args.zig");
pub const isOption = Args.isOption;
pub const Option = Args.Option;
pub const Token = Args.Token;
pub const parse = @import("codec.zig").parse; // cli.parse(u16, raw), cli.parse(Enum, raw)
```

`cli/src/Args.zig` public surface (exact):

```zig
pub const InitError = process.Args.Iterator.InitError;
pub const Source = union(enum) { process: process.Args.Iterator, slice: Slice };
pub const Slice = struct { tokens: []const []const u8, index: usize,
    pub fn init(tokens: []const []const u8) Slice; };
pub const Token = union(enum) { positional: []const u8, option: Option };
pub const Option = struct {
    text: []const u8,
    kind: Kind,                // enum { long, short }
    name: []const u8,          // without dashes; short is one byte
    inline_value: ?[]const u8, // after '=' in --name=value
    attached: []const u8,      // rest of a short cluster
    pub fn is(self: *const Option, long: []const u8, short: ?u8) bool;
    pub fn isLong(self: *const Option, long: []const u8) bool;
    pub fn isShort(self: *const Option, char: u8) bool;
    pub fn isSwitch(self: *const Option, long: []const u8, short: ?u8) bool;
    pub fn format(self: *const Option, writer: *Io.Writer) Io.Writer.Error!void;
};

pub fn init(raw: process.Args) Args;                       // allocation-free POSIX; no Windows/WASI
pub fn initAllocator(raw: process.Args, gpa: Allocator) InitError!Args; // portable
pub fn fromSlice(tokens: []const []const u8) Args;         // tests/embedding
pub fn deinit(self: *Args) void;
pub fn next(self: *Args) ?Token;
pub fn takeValue(self: *Args, opt: Option) ?[]const u8;    // inline, attached, or next raw token
pub fn nextRaw(self: *Args) ?[]const u8;
pub fn peekRaw(self: *Args) ?[]const u8;
pub fn isOption(token: []const u8) bool;                   // tok.len > 1 and tok[0] == '-'
```

Fields: `program_name`, `current`, `pending`, `options_done`, `peeked`, `source`.
Grammar: `--name`, `--name=value`, `-abc`, `-ovalue`, `-o value`, `-` positional, `--` ends options. `-x=value` gives `x` the attached value `=value` (getopt behavior). Options are recognized after positionals unless the app switches to `nextRaw`.

Realistic main loop, from `cli/examples/kitchen.zig` (compiles against cli v0.4.0, Zig 0.17):

```zig
pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file: Io.File.Writer = .initStreaming(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_file.interface;
    defer flushQuietly(stdout);

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file: Io.File.Writer = .initStreaming(.stderr(), init.io, &stderr_buffer);
    const stderr = &stderr_file.interface;
    defer flushQuietly(stderr);

    var args = cli.Args.initAllocator(init.minimal.args, arena) catch |err| {
        try stderr.print("kitchen: cannot read arguments: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer args.deinit();

    while (args.next()) |tok| switch (tok) {
        .positional => |path| try paths.append(arena, path),
        .option => |opt| {
            if (opt.is("output", 'o')) {
                const output = args.takeValue(opt) orelse return 2;
                _ = output;
            } else if (opt.isSwitch("verbose", 'v')) {
                verbose = true;
            } else return 2;
        },
    };
    return 0;
}
```

Simpler POSIX form from `cli/examples/codec.zig`: `var args: cli.Args = .init(init.minimal.args); defer args.deinit();` and `if (opt.isLong("port")) { const raw = args.takeValue(opt) orelse ...; port = cli.parse(u16, raw) catch ...; }`.

Zig 0.17 std facts (`std_dir` above):

- Entry point: `pub fn main(init: std.process.Init) !u8` (or `!void`). `std.process.Init` fields (`std/process.zig:31`): `minimal: Minimal` (`environ: Environ`, `args: Args`), `arena: *std.heap.ArenaAllocator`, `gpa: Allocator`, `io: Io`, `environ_map: *Environ.Map`, `preopens: Preopens`.
- Args: `init.minimal.args` is `std.process.Args`; `process.Args.Iterator.init(args)` / `initAllocator(args, gpa)` yields `?[:0]const u8` one at a time (`std/process/Args.zig:29-90`). `init.minimal.args.toSlice(arena)` is used by `testingx/src/runner.zig:428` and std benchmarks; `Args.Iterator` is what `cli.Args` wraps. `cli.Args.initAllocator` is the cross-platform constructor.
- Stdout/stderr: no global buffered `std.io.getStdOut()` in 0.17. Idiom is:
  ```zig
  var buf: [4096]u8 = undefined;
  var fw: Io.File.Writer = .initStreaming(.stdout(), init.io, &buf);
  const stdout = &fw.interface; // *Io.Writer
  defer stdout.flush() catch {};
  ```
  (`cli/examples/*.zig`, `testingx/src/runner.zig:486` uses `Io.File.stdout().writerStreaming(io, &buffer)` then `stdout.interface.print(...)` / `.flush()`). `Io.File.stdout()`/`stderr()`/`stdin()` are `std/Io/File.zig:91,104,117`.
- Stdin: no in-repo example; std provides `Io.File.stdin()` (`std/Io/File.zig:117`) and `file.readerStreaming(io, &buf)` → `Io.File.Reader` whose `.interface` is an `*Io.Reader` (`std/Io/File.zig:589`). Then e.g. `const bytes = try reader.interface.allocRemaining(arena, .limited(16 << 20));` (`std/Io/Reader.zig:296`) or `readSliceShort`.
- Writing a file:
  ```zig
  const file = try Io.Dir.cwd().createFile(io, path, .{});
  defer file.close(io);
  try file.writeStreamingAll(io, bytes);
  ```
  Exact examples: `testingx/src/artifacts.zig:48-50`; one-shot `try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });` (`std/Io/Dir.zig:661`).
- Reading a file: `const bytes = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 << 20));` — exact use in `svg/bench/adapter.zig:12`.
- Directory helpers: `Io.Dir.cwd().createDirPath(io, path)` (`testingx/src/artifacts.zig:32`), `statFile`, `deleteTree`.
- `testing.io` exists inside testingx tests and points at the per-test `testing.io_instance`; `Io.Dir.cwd()` is available. Run steps inherit the build runner's cwd (build root): `testingx/build.zig` asserts artifacts under relative `zig-out/test-artifacts/...`.

---

## 3. stdx modules relevant to mermaid

`stdx` has zero dependencies of its own (only a lazy testingx dev dep) and exports everything from `stdx/src/root.zig` (51 modules). Relevant ones and exact exports/behaviors read:

- `stdx.BoundedWriter` — accumulating `Io.Writer` over an allocated buffer with a hard byte ceiling. `init(allocator, limit)`, `deinit`, `written() []const u8`, public `writer: Io.Writer`. A write/drain/rebase past `limit` returns `error.WriteFailed` (buffer never exceeds limit). This is the direct fit for Mermaid's output-size cap (Pele uses 4,000,000 output chars / 50,000 input chars).
- `stdx.buffer` — fixed-capacity containers, no allocator, no deinit:
  - `buffer.Array(T, capacity)` (embedded `[capacity]T`, `empty`, `slice`, `constSlice`, `append`→`error.NoSpaceLeft`, `appendAssumeCapacity`, `appendSlice`, `remainingCapacity`, `clear`, `unusedCapacitySlice`, ...), `buffer.ArrayAligned`, `buffer.Slice(T)` (borrowed storage), `buffer.Queue(T)` (two-cursor queue with `rebase`).
- `stdx.fmt` — `atoi(T, buf)`, `atoiUnchecked`, `atoiWith(Options)`, `parseBool` (Go spellings), `comptimeHex`. Strict integer grammar (no underscores/bases) for parsing corpus numbers or CLI values.
- `stdx.mem` — `mem.Array(len)` fixed-size byte value, `lastIndexOfNonZero`, `findScalarLast`, `findAny`, `findWord`, `WordIterator`, `tokenizeWords`.
- `stdx.utf8` — `utf8.validUpTo(bytes) usize`, `utf8.validate`, `utf8.State` chunked validator (`init`, `step`, `feed`, `ok`, `partial`, `complete`).
- `stdx.base64` — `standard`, `standard_no_pad`, `url_safe`, `url_safe_no_pad`, each a `Codec` with `encodedLen`, `decodedUpperBound`, `decodedLen`, `encode`, `decode`, `decodeExact`; NEON/AVX2/AVX-512 kernels. Mostly for fixtures, and `testingx.b64` already covers fixture decoding.
- `stdx.base32`, `stdx.bech32`, `stdx.wire` (`Writer(endian)`/`Reader(endian)` binary encoding with reserved length slots), `stdx.sort` (`radix`, `radixAssumeCapacity`, `nth`, `select`), `stdx.set` (`Custom`/`Auto`/`String` bounded, `Growing` over std hash map), `stdx.bounded_array_hash_map`, `stdx.static_map` (comptime maps), `stdx.prefix_map` (compressed radix tree, `getLongestPrefix`), `stdx.enums` (`Open`/`Closed` string-to-enum dispatch), `stdx.swiss`, `stdx.btree`, `stdx.lru`, `stdx.intern`, `stdx.priority_queue`, `stdx.bloom`/`cuckoo`/`count_min`/`ultraloglog`, `stdx.hash` (rapidhash, crc32c), `stdx.stdio` (`stdio.out`/`.err` statically initialized buffered streams, no error returns, must `flush()`), `stdx.term` (`Palette.detect`, `resolve`, ANSI `Style`).

Verdict: **std only for the core; add stdx only if you actually use it.** Mermaid's design rules are determinism, no allocator in `scene`/`svg`, fixed number formatting, finite output. `std` already covers the primitives for that (`std.Io.Writer`, `std.ArrayList`, `std.mem`, `std.fmt`, `std.sort`, `std.StaticStringMap`, `std.unicode`, `std.testing`). stdx's strongest mermaid-fit pieces are `BoundedWriter` (output cap) and `buffer.Array`/`Queue` (allocation-free layout/parse containers), plus `utf8.validate` if you want chunked validation. stdx is one zero-dep package and Zig only analyzes imported decls, so dep-surface/compile cost is small; if you use any of those, depending on stdx (pinned `v0.10.0` URL, or `git+...#f0c50a3...` if you need main) is cheaper and more tested than reimplementing them. If nothing in core imports it, do not add the dependency. (Note the local stdx working tree is dirty; pin a tag/commit, not local state.)

---

## 4. text package: what helps width measurement / Unicode

`text/src/root.zig` exports only: `bidi`, `normalize`, `segment`, `unicode`. Incubating, `version = "0.0.0"`, untagged, `minimum_zig_version = "0.17.0"`, API will change. UCD release `tables.version = "18.0.0"`.

Exact exports:

- `unicode` (`text/src/unicode.zig`): `version`, `max_code_point = 0x10FFFF`, `Block`, `Category`, `Script`, `BlockRange`.
  Functions: `category(cp)`, `isLetter`, `isMark`, `isNumber`, `isPunctuation`, `isSymbol`, `isSeparator`, `isOther`, `isControl`, `isSurrogate`, `isPrivateUse`, `isUnassigned`, `isAssigned`, `script(cp)`, `block(cp)`, `blockRange(block)`, `isCased`, `isCaseIgnorable`, `isWhiteSpace`, `isIdStart`, `isIdContinue`, `isXidStart`, `isXidContinue`, `toUpper`, `toLower`, `toTitle`, `toUpperFull(cp, *[3]u21)`, `toLowerFull`, `toTitleFull`, `upper(allocator, []const u21)`, `lower`, `title`, `foldFull`, `foldSimple`, `fold`. All take/return `u21` code points / `[]const u21`.
- `normalize`: `Form = enum { nfd, nfc, nfkd, nfkc }`, `normalize(allocator, form, input: []const u21) ![]u21`, `isNormalized(allocator, form, input) !bool`, `combiningClass(cp) u8`.
- `segment`: `GraphemeBreak`, `WordBreak`, `SentenceBreak`, `InCb`, `graphemeBreak(cp)`, `wordBreak(cp)`, `sentenceBreak(cp)`, `indicConjunctBreak(cp)`, `isExtendedPictographic(cp)`, `isGraphemeBoundary(input: []const u21, index)`, `isWordBoundary`, `isSentenceBoundary`, `Graphemes`/`Words`/`Sentences` iterators, `graphemes(input: []const u21)`, `words(input)`, `sentences(input)`. **Only `[]const u21`**; no UTF-8 iterators. Convert with `std.unicode.utf8Decode`/`Utf8View`.
- `bidi`: `Class`, `Direction = enum { ltr, rtl, auto }`, `Resolved`, `class(cp)`, `isMirrored`, `mirror(cp) ?u21`, `paragraphLevel(input) u8`, `resolve(allocator, input: []const u21, direction) !Resolved`. One paragraph per call; paragraph splitting is caller's job; no L3/L4 rendering.

**Width tables: none.** `grep -in 'east\|eaw\|width' text/src/tables.zig text/src/unicode.zig text/src/table.zig` matched only `Block.halfwidth_and_fullwidth_forms`; `tools/gen.zig` does not read `EastAsianWidth.txt` (its data list in `text/build.zig` has 15 files, no EAW). There is no advance-width, line-break (UAX #14), shaping, or font-metric data. The `Table(Value)` primitive (`text/src/table.zig`, `get(key)`, `contains(key)`) is reusable if text were to grow an EAW table.

What is usable for Mermaid's `TextMeasurer`:

- `segment.graphemes` for cluster-safe line splitting and for zero-width combining clusters (after decoding UTF-8 to `u21`).
- `unicode.isMark`/`category` (Mn/Me) and `isControl`/`isWhiteSpace` to identify zero-width/space code points; `unicode.category` can gate a built-in fallback table.
- `unicode.isWhiteSpace` for word/line splitting.
- `normalize` if labels should be compared NFKC, or if Mermaid entities/escape sequences need canonical comparison.
- `bidi` only if you ever place glyphs yourself; if SVG emits `<text>` elements, the consumer (browser/resvg) handles bidi/joining.
- East Asian width, Arial advance widths, kerning, and line breaking (UAX #14) are **not** in `text`; the Arial table/wide ranges must live in mermaid per `docs/slop/design.md` (Pele-style table).

---

## 5. svg and raster: reusable pieces vs not applicable

`svg` (consumer, icon renderer, 256 px side max, no text):

- `svg/src/xml.zig`: **reader only**, not a writer. `max_depth = 32`, `max_attributes = 64`, `Error = error{ InvalidXml, TooLarge }`, `Event = union(enum) { start: Tag, end: []const u8 }`, `Tag { name, attributes, source; get(name) ?[]const u8 }`, `Attribute { name, value }`, `Reader { bytes, stack, depth, attributes, seen_root, pending_end, has_prolog; element(source) Reader; next() Error!?Event; text() []const u8 }`. Borrows input; no namespaces except prefix-preserving name compare; no entity expansion. **No XML escaping/writer, no number formatter, no viewBox writer.** Mermaid's svg layer must write its own escaper + compact number formatting (`design.md` says so).
- `svg/src/path.zig`: `Use = enum { fill, stroke }`, `emit(data: []const u8, transform: Transform, use: Use, out: []raster.Command) ![]const raster.Command` — parses SVG `d` into raster commands (inverse of generating; usable only to validate emitted `d` in tests or feed raster for pixel tests).
- `svg/src/Transform.zig`: `parse`, `compose`, `apply`, `invert`, `viewport`, `meet`, `number` — reads transforms/viewBox for the consumer. `svg/src/Input.zig`: `Vec = @Vector(2, f64)`, `space`, `take`, `separator`, `flag`, `number`, `coordinate`, `pair` — a small strict SVG-number parser; potentially reusable in tests for corpus `.mmd`/official SVG parsing, not generation.
- `svg/src/shapes.zig`: `emit(tag, transform, use, out) ![]const Command`, `length(tag, name) !?f64`. `svg/src/Gradient.zig`: gradient parsing/evaluation (`init`, `merge`, `addStop`, `place`, `at`, `bounds`; `stops_max = 64`).
- `svg/src/root.zig`: `side_max = raster.side_max` (256); `render(bytes, scratch, width, height, pixels, current_color) !void` (BGRA8 premultiplied); `mask(bytes, scratch, side, pixels) !void` (A8). `svg.Scratch` ~1.3 MB (rasterizer workspace + arrays for 256×256). Explicitly refuses text: `<text>` → `error.UnsupportedShape`; no filters/masks/images/external resources; 256 KiB input, 327 shapes, 3072 commands, 8192 edges/shape, 262144 edges total.
- **No XML writer and no text.** Not usable to generate Mermaid SVG. It is an SVG _consumer_.

`raster` (path rasterizer, 256 px side max):

- `Point { x: f32, y: f32 }`, `Command = union(enum) { move, line, quad, cubic, close }`, `Rule = enum { nonzero, even_odd }`, `Mask { pixels: []u8, width, height, stride, left, top }`, `Cap`, `Join`, `Pen`, `Edge`, `Edges`, `Scratch = Workspace(512, 2048, 256)`, `Workspace(command_limit, edge_limit, side)`.
- `fill(scratch, commands, rule, mask) !void`, `stroke(scratch, commands, pen, mask) !void` (both no-alloc, errors leave mask unchanged), `Stroker.Pen { width, cap, join, miter_limit, dashes, dash_offset?; reach(pen) f64 }`, `Stroker.outline(edges, commands, pen) !void`.
- `Glyph` / `GlyphScratch`: exact-area nonzero rasterizer for glyph outlines — `Glyph.init(scratch, left, top)`, `appendBounded(Command)` (rejects interleaved subpaths), `finish(scratch, pixels, width, height) !bool`, with growable `GlyphScratch` (`reserve(gpa, edge_count, width, height)`, `deinit`).
- **Cannot rasterize text**: no font loader, no glyph outlines, no shaping, no text API. It can rasterize a glyph _outline_ only if you supply commands. `side_max = 256` means it cannot produce full-diagram PNGs anyway.

Verdict: neither `svg` nor `raster` is a dependency for the Mermaid-to-SVG generator. They can be **dev-only/test-only** tools to (a) parse emitted `<path d=...>` and official corpus SVGs, or (b) rasterize small test assets to pixels for invariants. **No change is needed in either repo** for Mermaid SVG output. A future optional PNG/visual backend would hit `side_max = 256`, `svg`'s no-text policy, and no font source — out of scope per `docs/slop/design.md`.

---

## 6. House conventions (mermaid + org)

Mermaid `justfile` (verbatim recipes): `default` (`just --list`), `test` → `zig build test --summary all`, `lint` → `ziglint`; `ziglint fmt --check src build.zig`; `nix fmt -- --ci`; `oxfmt --check README.md AGENTS.md CHANGELOG.md THIRD_PARTY.md corpus/README.md corpus/manifest.json docs/slop .github`; `actionlint`; `zizmor .`; `just --fmt --check`. `fmt` mirrors with write mode. `ci: test lint`. (No `bench`, `doc`, or `baskingspot-lint` recipe yet.)

Convention differences worth noting (not blockers):

- `stdx`, `cli`, `testingx`, `text` run `baskingspot-lint src ...` in `lint` after `ziglint`; mermaid's `justfile` does not, and `baskingspot-lint` is installed in the base shell. If mermaid adds `.ast-grep/rules` or wants the house rules, add `baskingspot-lint src` to `lint`.
- `ziglint` config: `.ziglint.zon` in mermaid is `{ .paths = .{ "build.zig", "src" }, .rules = .{ .Z024 = .{ .max_length = 100 } } }`, same Z024 100-byte line limit as all repos. When adding `bench/`, `tests/`, `examples/`, extend `.ziglint.zon` `.paths` and the `ziglint fmt` args, as other repos do.
- `oxfmt`: no `.oxfmtrc.jsonc` in mermaid; stdx/text set `printWidth: 100` (stdx also ignores `docs/templates/**`). Add `.oxfmtrc.jsonc` with `printWidth: 100` if desired, and add it to the oxfmt target list as other repos do. Formatter is oxfmt 0.82.0; lint runs `oxfmt --check` on the listed Markdown/JSON/workflow paths only; `corpus/` is excluded except `corpus/README.md` and `corpus/manifest.json` (corpus is vendored and must not be edited).
- Commit rules (`mermaid/AGENTS.md`): one line, `area: summary`, every commit signed, do not rewrite pushed history. Gate commands on exit codes; claim only what you ran. Format with `ziglint fmt` + `ziglint`. `CHANGELOG.md` Keep a Changelog, add under `## [Unreleased]` for user-visible changes; docs/CI/internal refactors exempt. Release via `release-prep.py` (from `baskingspot/.github`), signed commit, push, then `gh workflow run release.yml -f version=X.Y.Z`; never tag by hand.

CI / workflows present in mermaid: `.github/workflows/ci.yml`, `release.yml`, `zizmor.yml` (all pinned to `baskingspot/gh-actions@aaac88c6e515fef8f63e667605da5a8a2e18e9f4 # v0.14.1`).

- There is **no `.github/ci.yaml`** and **no `.github/release.yaml`** in mermaid. The shared `gh-actions/.github/workflows/ci.yml` therefore falls back to defaults: one job running `just ci` on `ubuntu-26.04` (per its header: "Without the file, ... the default is one job that runs `just ci`"). `release.yml` calls `release-library.yml` with `version` input, `contents: write`, `workflow_dispatch` only. `ci.yml` has `push: main`, `pull_request`, `workflow_dispatch`, `permissions: {}`.
- Pin drift: newer repos use gh-actions v0.15.1/v0.16.1; mermaid (like svg/raster) is on v0.14.1. `stdx` and `testingx` have `.github/ci.yaml` adding macOS non-blocking jobs / memcheck; mermaid does not. House default is fine for a scaffold.

Dev shell / flake:

- `flake.nix` imports `baskingspot.flakeModules.base` and `(zig.fromBuildZon { file = ./build.zig.zon; fallback = "0.17"; })`; `devShells.default` `inputsFrom` `config.devShells.base` + `config.devShells.zig`, `packages = with pkgs; [ ]`. `.envrc` is `use flake` + optional `.envrc.local`. `flake.lock` pins baskingspot/nix `895f2053...`; Zig 0.17.1 from `minimum_zig_version = "0.17.1"`.
- Base shell packages (`nix/modules/base.nix`): `actionlint`, `ast-grep`, `baskingspot-lint`, `fd`, `gh`, `just`, `oxfmt`, `pinact`, `ripgrep`, `zizmor`, `treefmt` (nixfmt+statix+deadnix). Zig shell (`nix/modules/zig.nix`): `toolchain.complete` (Zig 0.17.1 plus zls/ziglint/zigdoc per nix README) and `ziglint-0-17` wrapper. Docs shell (not imported by mermaid): `zola`, `wrangler`, `baskingspot-docs`, `docgen`. Shell module: `shellcheck`, `shfmt`.

PATH check run in this devshell (`command -v`; `/usr/bin/time` via `ls -l`):

```
just           /nix/store/90z11v6g1nhrrwipbqznchimsmjjcqkz-just-1.60.0/bin/just
ziglint        /nix/store/8dhjc3xacn4gwiin5vf8xyyqslsbvnkv-zig-0.17.1-complete/bin/ziglint
oxfmt          /nix/store/nvqpk2w2gnh0w273y7bxnzi6q9hxb85z-oxfmt-0.82.0/bin/oxfmt
resvg          MISSING
rsvg-convert   MISSING
hyperfine      /etc/profiles/per-user/matt/bin/hyperfine   (user profile, NOT the flake shell)
perf           MISSING
samply         MISSING
valgrind       MISSING
nix            /run/current-system/sw/bin/nix
/usr/bin/time  MISSING (ls: cannot access '/usr/bin/time': No such file or directory)
```

So base+zig shells do **not** include `resvg`, `rsvg-convert`, `hyperfine`, `perf`, `samply`, `valgrind`, or GNU time. `docs/slop/references.md` says resvg is "in the nix base shell or a bench devshell"; the base shell part is inaccurate. `resvg` belongs in mermaid's own `devShells.default.packages` (the flake has the `# Project-specific tools. packages = with pkgs; [ ];` slot) or a separate `devShells.bench` in mermaid. `perf`/`samply`/`valgrind` are Linux/`perf`-only; macOS host here has none. `hyperfine` happens to be on PATH from `/etc/profiles`, which violates "nothing comes from system PATH" if relied on.

---

## 7. Gaps requiring a `mermaid` branch in another baskingspot repo

**Nothing found that requires a cross-repo branch.** Checked each candidate:

- `testingx` v0.6.0 (released) already has the runner (`src/runner.zig`), `.mode = .simple`, `addBench`/`addBenchExe` with `.imports`, `.optimize`, `.name`, passthru args, `B`/`benchMain`, fixtures/txtar, artifacts, `--filter`/`--jsonl`. No change needed to adopt it.
- `cli` v0.4.0 already has `Args` with `init`, `initAllocator`, `fromSlice`, `takeValue`, `is`/`isSwitch`, `parse`; no change needed for a future `mermaid` CLI.
- `stdx` v0.10.0 has `BoundedWriter`, `buffer`, `fmt`, `utf8`, etc. No gap. Local clone has uncommitted edits in `src/base64.zig` and `src/set.zig`; if mermaid depends on stdx, pin the released `v0.10.0` URL in `build.zig.zon` (do not depend on the dirty working tree, and do not push those edits on a `mermaid` branch unless they are separately validated).
- `svg`/`raster`: no text and 256 px limits are documented design limits, not bugs. Mermaid does not need a dependency on them; no change required.
- `text`: lacks East Asian Width and any width tables, and takes `[]const u21` only. This is **not required** for the design, which puts width measurement in mermaid's own `text` layer with an Arial table. Optional future enhancement if Matt wants CJK wide/zero-width classification shared: add `EastAsianWidth.txt` to `text/tools/gen.zig` data list + `tables.east_asian_width` + `unicode.eastAsianWidth(cp)`/`isWide(cp)` — that would be a `text` change and would warrant a `mermaid` branch there, but there is no blocker now.
- `nix`: base shell lacks `resvg` (and hyperfine/perf/valgrind/time). Resolved inside mermaid's own `flake.nix` `packages` list (project-specific tools slot); no `nix` repo change needed unless the org wants resvg house-wide. `nix`/`gh-actions` otherwise suffice.
- `.github`: mermaid has no `.github/ci.yaml`/`.github/release.yaml`; default `just ci` is what runs. No shared-workflow change needed.

---

## Recommended dependencies and build wiring

1. **Dependencies for the scaffold / Mermaid library: none** in the exported module. Core layers (`scene`, `svg`, `text` measurer, parsers) use `std` only: no C, no fonts, no allocator in `scene`/`svg`, deterministic.
2. **Dev-only lazily: `testingx` v0.6.0**, pinned exactly as other repos:
   ```zig
   .testingx = .{
       .url = "https://baskingspot.dev/testingx/v0.6.0.tar.gz",
       .hash = "testingx-0.6.0-ib95-yaGAwC1_nvSTOk8ktbCgVfBtDAVTCjNKgXRxBeo",
       .lazy = true,
   },
   ```
   Keep `if (b.pkg_hash.len != 0) return;` before any dependency use; use the stdx/text pattern (`dependencyLazy` + optional runner + `b.lazyImport` for `addBench`). Give the benchmark module its own `.optimize = .fast` copy of `mermaid`, and pass it via `.imports = &.{ .{ .name = "mermaid", .module = bench_mod } }`.
3. **`stdx` v0.10.0: optional, not required.** Add it (pinned `https://baskingspot.dev/stdx/v0.10.0.tar.gz`, hash from the tag's `build.zig.zon` — verify with `zig fetch --save`) if using `BoundedWriter` for the output cap or `buffer.Array`/`Queue` for allocation-free layout containers; otherwise stay on `std` only. If you need main instead of the tag, pin `git+https://github.com/baskingspot/stdx#c8cf7f9f05ee3508d70e5dad4abb982bb1691813` (main is 9 commits ahead of v0.10.0).
4. **`text`, `svg`, `raster`: do not add as build dependencies of the generator.** `text` is untagged/incubating (pin by commit if ever used: `git+https://github.com/baskingspot/text#616e57ad6d2f0ec52aabcbc3d71462ab69952e88`). If adopting `text` for grapheme/mark data, import it only in the mermaid `text` layer; it has no EAW/width data, so the Arial advance table and wide ranges still live in mermaid. `svg`/`raster` may appear only in developer test helpers/tools (not in `build.zig` module imports), pinned by commit (`svg#faffcce...`, `raster#08e8fb3...`) if used.
5. **Declare no `cli` dependency until a CLI exists**; then `cli` v0.4.0 (`https://baskingspot.dev/cli/v0.4.0.tar.gz`, tag `63380aa...`).
6. **Tooling shell:** add `resvg` (and optionally `hyperfine` on Linux) to mermaid's `flake.nix` `devShells.default.packages` for visual comparison against `corpus/official/`; do not rely on `/etc/profiles`. There is no `perf`, `valgrind`, or GNU `/usr/bin/time` here.
7. **Housekeeping for a real implementation:** add `bench/`, `tests/`, `tools/` paths to `.ziglint.zon` and the `ziglint fmt` recipe, add `baskingspot-lint src` to `just lint`, add a `bench` recipe (`zig build bench -- {{ ARGS }}`) like stdx/text, and keep `just fmt` before commits. Add `CHANGELOG.md` `## [Unreleased]` bullets for user-visible changes. Do not touch files under `corpus/`.
8. **Build sketch (to be adapted when code lands):**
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

       if (b.pkg_hash.len != 0) return;

       const testingx_dep = b.dependencyLazy("testingx", .{ .target = target }) catch null;
       const test_runner: ?std.Build.Step.Compile.TestRunner = if (testingx_dep) |dep|
           .{ .path = dep.path("src/runner.zig"), .mode = .simple }
       else
           null;

       const tests = b.addTest(.{ .root_module = mod, .test_runner = test_runner });
       const run_tests = b.addRunArtifact(tests);
       run_tests.addPassthruArgs();
       const test_step = b.step("test", "Run the unit tests");
       test_step.dependOn(&run_tests.step);

       if (b.lazyImport(@This(), "testingx")) |testingx| {
           const dep = testingx_dep orelse unreachable;
           const bench_mod = b.createModule(.{
               .root_source_file = b.path("src/root.zig"),
               .target = target,
               .optimize = .fast,
           });
           const run_bench = testingx.addBench(b, .{
               .name = "bench-mermaid",
               .module = dep.module("testingx"),
               .root_source_file = b.path("bench/bench.zig"),
               .imports = &.{.{ .name = "mermaid", .module = bench_mod }},
               .target = target,
           });
           run_bench.addPassthruArgs();
           const bench_step = b.step("bench", "Run mermaid benchmarks");
           bench_step.dependOn(&run_bench.step);
       }
   }
   ```
   Verify a cold configure with `rm -rf zig-pkg .zig-cache && zig build test` (the AGENTS.md rule: a warm `zig-pkg` hides a missing lazy null check).
