# Performance

Baseline measured 2026-12-26 in Wave 2, after all 33 diagram modules landed,
plus methodology, budgets, hotspots, and how to run or extend the benchmark
suite. Numbers are a baseline to compare against, not a guarantee: rerun the
same command on a quiet host before using them for a regression gate.

## Host and method

- Host: NixOS 27.05, Linux `7.3.7` aarch64, 8 vCPUs (Neoverse-V3), 1 thread
  per core. `perf_event_paranoid=1`; testingx `--cycles` works directly.
- Toolchain: Zig 0.17.1, dev shell via `direnv exec .`.
- Suite: `zig build bench` compiles `bench/` and the mermaid module in
  ReleaseFast (`.fast`), output binary `bench-mermaid`.
- Baseline command:
  `zig build bench -- --benchtime=200ms --count=3 --benchmem --no-env`
  (3m01s wall, 167 rows, exit 0, no SKIP/FAIL rows). Each value below is the
  median of the 3 counts; B/op and allocs/op are constant across counts.
- Setup is outside the timed window: fixtures are read from the repository
  root, and docs/official rows are probed once in setup. A row whose fixture
  returns `error.UnsupportedDiagram` skips cleanly; any other setup error
  fails with the fixture label and path. Every module is implemented now, so
  the baseline contains no skips.
- Every render operation uses a fresh `std.heap.ArenaAllocator` over
  testingx's counting allocator and a reused 1 MiB fixed writer buffer
  (`bench/fixtures.zig`). `--benchmem` therefore reports the arena's requested
  bytes and allocation calls, including its 1.5x chunk-growth overshoot, not
  live bytes. `Render/*` and `Parse/*` rows call `b.setBytes(source bytes)`
  for MB/s; Layout and Write rows do not.
- Phase rows preprocess inputs in setup and then time only `parse`, only
  `layout`, or only `svg.write` over a prebuilt scene. The docs rows are
  sweeps over every example of a type in one benchmark op (`ns/example` is
  sweep time divided by the example count); their B/op is per sweep, with one
  fresh arena per example, so allocs/op is roughly the example count.
- One-off phase probes quoted under Hotspots used a temporary harness with
  `--benchtime=200ms --count=1` and were removed; they are attribution notes,
  not rows in the suite.
- Concurrent-worker noise: the baseline ran while other agents could edit or
  build in the same checkout. Official rows varied by about 0.1% across the 3
  counts; treat smaller deltas as noise and re-measure on a quiet host.
- References for context (from `docs/slop/references.md`, not re-measured):
  mermaid-rs-renderer reports ~1.3 ms for a small flowchart and ~0.07 ms for a
  sequence; mermaid-cli is ~2 s. This baseline is 15.4 µs for
  `flowchart_basic` and 3.9 µs for `sequence_basic`.

## Budgets

| Row / budget                       |                 Budget |                        Measured | Result                 |
| ---------------------------------- | ---------------------: | ------------------------------: | ---------------------- |
| `Render/official/flowchart_basic`  |               ≤ 150 µs |                        15.36 µs | pass (10x margin)      |
| `Render/official/flowchart_shapes` |               ≤ 250 µs |                        37.05 µs | pass                   |
| `Render/official/flowchart_labels` |               ≤ 200 µs |                        18.47 µs | pass                   |
| `Render/official/sequence_basic`   |                ≤ 30 µs |                         3.91 µs | pass                   |
| `Render/official/sequence_frames`  |                ≤ 60 µs |                         9.30 µs | pass                   |
| `Render/official/class_basic`      |               ≤ 100 µs |                         5.98 µs | pass                   |
| `Render/official/state_basic`      |               ≤ 100 µs |                         7.56 µs | pass                   |
| `Render/scaling/flowchart/N100`    |                 ≤ 3 ms |                        1.094 ms | pass                   |
| `Render/scaling/flowchart/N500`    |                ≤ 25 ms |                        27.49 ms | **fail** (1.10x over)  |
| `Text/width/short`                 |                ≤ 20 ns |                            7 ns | pass                   |
| `Text/width/60ascii`               |                ≤ 60 ns |                           36 ns | pass                   |
| `Text/width/utf8`                  |               ≤ 100 ns |                           24 ns | pass                   |
| `Text/*` allocations               |            0 allocs/op |                               0 | pass                   |
| `Scene/*`, `Svg/*` allocations     |            0 allocs/op | 0 on all Write/* and Svg/* rows | pass                   |
| Render allocs/op                   | ≤ 4 tiny, ≤ 16 at N500 |            1 on all render rows | pass                   |
| Render B/op tiny                   |               ≤ 16 KiB |  fails on 8 of 10 official rows | **fail** (see text)    |
| Render B/op N500                   |              ≤ 128 KiB |                        46.85 MB | **fail** (arena bytes) |
| Docs throughput                    |                 report |      4.826 ms/sweep, 25.44 MB/s | recorded               |

All performance-function budgets pass except `flowchart/N500` (10% over).
Every render row is 1 alloc/op, so the allocation-count budgets pass. The
byte budgets fail: `sequence_basic` (12.5 KiB) and `class_basic` (15.6 KiB)
are under the 16 KiB tiny target, while the other eight official rows range
from 22.8 KiB (`state_basic`) to 126 KiB (`flowchart_shapes`), and N500 is
46.85 MB versus 128 KiB. Arena chunk sizing and the per-rank `countCrossings`
scratch in Hotspot 1 explain both. The concern thresholds from
`recon-theme-perf.md` (N500 >100 ms, etc.) are not crossed.

## Micro rows

Command: the baseline command above. `Svg/write` is the 4-item scene in
`bench/bench.zig`; `Render/pie/docs1|2` are the two pie docs examples kept
from the original suite.

| Row                  | ns/op |  MB/s | B/op | allocs/op |
| -------------------- | ----: | ----: | ---: | --------: |
| `Text/width/short`   |     7 |     — |    0 |         0 |
| `Text/width/60ascii` |    36 |     — |    0 |         0 |
| `Text/width/utf8`    |    24 |     — |    0 |         0 |
| `Text/width/bold`    |     7 |     — |    0 |         0 |
| `Text/width/mono`    |     6 |     — |    0 |         0 |
| `Svg/write`          |   376 |     — |    0 |         0 |
| `Svg/writeNumber`    |    10 |     — |    0 |         0 |
| `Svg/writeEscaped`   |    52 |     — |    0 |         0 |
| `Render/pie/docs1`   |  2482 | 34.64 | 2944 |         1 |
| `Render/pie/docs2`   |  4530 | 61.36 | 4862 |         1 |

## Official corpus rows

`corpus/official/*.mmd` reads at setup; `Render/all-official` renders every
currently supported official source in one op. All 10 official sources are
included in the baseline (`state_basic` landed before the run).

| Row                                  |  ns/op |  MB/s |   B/op | allocs/op |
| ------------------------------------ | -----: | ----: | -----: | --------: |
| `Render/official/flowchart_basic`    |  15357 |  7.81 |  40552 |         1 |
| `Render/official/flowchart_edges`    |  18134 | 11.69 |  84984 |         1 |
| `Render/official/flowchart_labels`   |  18470 | 12.07 |  48928 |         1 |
| `Render/official/flowchart_shapes`   |  37045 |  7.02 | 126072 |         1 |
| `Render/official/flowchart_styles`   |  11139 | 29.17 |  23888 |         1 |
| `Render/official/flowchart_subgraph` |  12563 | 12.18 |  34160 |         1 |
| `Render/official/sequence_basic`     |   3910 | 26.60 |  12496 |         1 |
| `Render/official/sequence_frames`    |   9298 | 30.65 |  38192 |         1 |
| `Render/official/class_basic`        |   5980 | 14.55 |  15640 |         1 |
| `Render/official/state_basic`        |   7555 | 12.31 |  22832 |         1 |
| `Render/all-official`                | 142255 | 13.09 | 447744 |        10 |

## Scaling rows

Generated inputs in `bench/scaling_bench.zig`. `flowchart/N<n>` is N labelled
nodes and N edges: a chain over the first half, a fan from `n0` to the second
half, and a back edge from the last node to `n0` (cycle breaking).
`sequence/N<n>` is N alternating messages. The other rows are one larger
chart/tree/git input each (`pie/N50`, `mindmap/N100`, `treeview/N100`,
`git/N100`, `timeline/N50`, `xychart/N60`).

| Row                             |    ns/op |  MB/s |     B/op | allocs/op |
| ------------------------------- | -------: | ----: | -------: | --------: |
| `Render/scaling/flowchart/N10`  |    29143 |  9.71 |    87224 |         1 |
| `Render/scaling/flowchart/N50`  |   515128 |  2.91 |   879784 |         1 |
| `Render/scaling/flowchart/N100` |  1093533 |  2.76 |  2547280 |         1 |
| `Render/scaling/flowchart/N500` | 27485650 |  0.60 | 46848264 |         1 |
| `Render/scaling/sequence/N10`   |     9329 | 25.51 |    36784 |         1 |
| `Render/scaling/sequence/N50`   |    36107 | 28.75 |   187512 |         1 |
| `Render/scaling/sequence/N100`  |    69535 | 29.31 |   359248 |         1 |
| `Render/scaling/pie/N50`        |    26439 | 37.86 |    44056 |         1 |
| `Render/scaling/mindmap/N100`   |    55495 | 27.34 |   120528 |         1 |
| `Render/scaling/treeview/N100`  |    46129 | 58.01 |   118864 |         1 |
| `Render/scaling/git/N100`       |    37456 | 29.13 |   173600 |         1 |
| `Render/scaling/timeline/N50`   |    49052 | 20.37 |    96424 |         1 |
| `Render/scaling/xychart/N60`    |    15539 | 38.93 |    46672 |         1 |

## Docs rows

Every example of each `corpus/mermaid-12.1.0/docs/<type>-docs.json` is
rendered in one sweep; `ns/example` normalizes by the example count. The
aggregate `Render/docs-all` row renders all 522 examples in one op:
4.826 ms/op, 25.44 MB/s, 11.37 MB/op, 521 allocs/op (about one arena
chunk per example on average; see the per-type rows).

| Type          | Examples | ns/op (sweep) | ns/example |  MB/s | B/op (sweep) | allocs/op |
| ------------- | -------: | ------------: | ---------: | ----: | -----------: | --------: |
| agentflow     |       12 |        164698 |    13724.8 | 25.19 |       512864 |        12 |
| architecture  |        6 |         51918 |     8653.0 | 49.56 |       154384 |         6 |
| block         |       30 |         86334 |     2877.8 | 31.68 |       326600 |        30 |
| c4            |        6 |        165500 |    27583.3 | 76.14 |       545344 |         6 |
| class         |       38 |        270203 |     7110.6 | 25.84 |       728784 |        38 |
| cynefin       |        3 |         15972 |     5324.0 | 47.39 |        42112 |         3 |
| er            |       25 |        248127 |     9925.1 | 23.49 |       920552 |        25 |
| eventmodeling |       12 |         60120 |     5010.0 | 35.68 |       104720 |        12 |
| flowchart     |      114 |        617191 |     5414.0 | 15.17 |      1420688 |       114 |
| gantt         |       11 |         73169 |     6651.7 | 63.21 |       115280 |        10 |
| git           |       35 |        297481 |     8499.5 | 51.79 |       776600 |        35 |
| info          |        2 |          2682 |     1341.0 |  7.08 |         1860 |         2 |
| ishikawa      |        1 |          8119 |     8119.0 | 53.94 |        12200 |         1 |
| journey       |        1 |          7005 |     7005.0 | 28.26 |        13624 |         1 |
| kanban        |        3 |         16899 |     5633.0 | 63.85 |        34510 |         3 |
| mindmap       |       13 |         33162 |     2550.9 | 32.08 |        45208 |        13 |
| packet        |        4 |         79869 |    19967.2 | 10.45 |       110152 |         4 |
| pie           |        2 |          7135 |     3567.5 | 51.01 |         7806 |         2 |
| quadrant      |        3 |         17305 |     5768.3 | 85.81 |        30240 |         3 |
| radar         |        3 |         24821 |     8273.7 | 34.24 |        36904 |         3 |
| railroad      |       14 |        167583 |    11970.2 | 15.75 |       843784 |        14 |
| requirement   |        9 |         70480 |     7831.1 | 51.57 |       187800 |         9 |
| sankey        |        8 |         99031 |    12378.9 | 35.17 |       130264 |         8 |
| sequence      |       38 |        254052 |     6685.6 | 30.52 |       887496 |        38 |
| state         |       22 |        272179 |    12371.8 | 17.18 |      1116872 |        22 |
| swimlane      |       13 |        232552 |    17888.6 | 16.60 |       613384 |        13 |
| timeline      |       14 |        112714 |     8051.0 | 40.82 |       174488 |        14 |
| treemap       |        8 |         41510 |     5188.8 | 33.22 |        86320 |         8 |
| treeview      |       13 |         51253 |     3942.5 | 43.84 |        65216 |        13 |
| usecase       |       24 |        210689 |     8778.7 | 30.84 |       545344 |        24 |
| venn          |        8 |        110322 |    13790.2 | 11.15 |        50344 |         8 |
| wardley       |       19 |        176763 |     9303.3 | 27.52 |       565512 |        19 |
| xychart       |        8 |         67136 |     8392.0 | 36.06 |       165072 |         8 |

## Phase rows

Per-type attribution over all docs examples of that type; timings are sweeps
(compare with the per-type docs row, where the remainder is preprocess,
detect, arena setup, and writer glue). `Write/*` uses a prebuilt scene and a
fresh fixed writer per example, so its 0 B/op / 0 allocs/op is the expected
invariant for allocator-free `scene`/`svg`. Parse and Layout use one fresh
arena per example: their allocs/op is about the example count in the Docs
table (for example `Parse/flowchart` is 114 allocs/op for 114 examples;
`Parse/gantt` is 10 for 11 examples), and Write is 0 allocs/op for all 33
types.

| Type          | Parse ns/op | Layout ns/op | Write ns/op | Parse B/op | Layout B/op | Write B/op |
| ------------- | ----------: | -----------: | ----------: | ---------: | ----------: | ---------: |
| agentflow     |       42935 |        73464 |       18773 |     199826 |      308520 |          0 |
| architecture  |        8134 |        14315 |       14066 |      22532 |      132936 |          0 |
| block         |       19528 |        15080 |       21190 |     163992 |      124544 |          0 |
| c4            |       26784 |        48682 |       38394 |     129376 |      398600 |          0 |
| class         |       62998 |        93242 |       44091 |     136504 |      576184 |          0 |
| cynefin       |        1900 |         2643 |        5424 |       2640 |       39008 |          0 |
| er            |       26813 |        99461 |       52746 |     140408 |      771152 |          0 |
| eventmodeling |        5745 |         6976 |       22356 |      32496 |       76536 |          0 |
| flowchart     |      114890 |       309347 |       79716 |     435036 |      954952 |          0 |
| gantt         |        9627 |        17244 |       18825 |      19518 |       85752 |          0 |
| git           |       59539 |        34695 |       82037 |     212784 |      557432 |          0 |
| info          |          38 |          260 |        1184 |          0 |        1860 |          0 |
| ishikawa      |         575 |         1943 |        2562 |       2568 |        9896 |          0 |
| journey       |         659 |         1261 |        2596 |       2344 |       11088 |          0 |
| kanban        |        2933 |         4025 |        4659 |      11720 |       21582 |          0 |
| mindmap       |        3531 |         6585 |       10405 |      15112 |       31048 |          0 |
| packet        |        1429 |        12133 |       27869 |       3144 |       74868 |          0 |
| pie           |         523 |         1240 |        2247 |        576 |        7278 |          0 |
| quadrant      |        2978 |         1080 |        5612 |       5504 |       13680 |          0 |
| radar         |        3383 |         1213 |        9011 |      11272 |       24632 |          0 |
| railroad      |       17235 |        17680 |       61911 |      81992 |      751880 |          0 |
| requirement   |        7061 |        24638 |       16800 |      15616 |      164560 |          0 |
| sankey        |        7563 |        28860 |       26865 |      19558 |      107272 |          0 |
| sequence      |       25639 |        72156 |       72346 |     123232 |      755736 |          0 |
| state         |       24047 |       152604 |       41188 |     150192 |      952328 |          0 |
| swimlane      |       45545 |       117573 |       26143 |     184632 |      422184 |          0 |
| timeline      |        4383 |        22424 |       39966 |      14320 |      157872 |          0 |
| treemap       |        5907 |        10952 |       10474 |      44320 |       40016 |          0 |
| treeview      |       19103 |         3370 |       12947 |      29552 |       36456 |          0 |
| usecase       |       30148 |        78189 |       42122 |     114134 |      401352 |          0 |
| venn          |        4662 |        94324 |        5069 |      15488 |       33960 |          0 |
| wardley       |       19853 |        39717 |       55832 |      42960 |      523824 |          0 |
| xychart       |        6254 |         6847 |       23729 |      10344 |      150800 |          0 |

## Hotspots

1. **Flowchart `optimizeOrder` allocates per rank and re-sorts crossings.**
   `src/diagrams/flowchart/layout.zig` (`optimizeOrder`, `countCrossings`)
   calls `countCrossings` after every `sweepLayer` for every rank, in both
   directions, over up to `sweep_limit = 6` sweeps. Each call allocates a
   fresh `PairRec` array (`w.pairs.len` entries) and BIT array from the arena
   and sorts all pairs again; arena memory is never reclaimed, so a chain-like
   graph pays O(sweeps × ranks × pairs log pairs) time and O(sweeps × ranks ×
   pairs) arena bytes. This is the whole N500 budget miss and its 46.85 MB
   B/op:
   - baseline: N50 0.515 ms / 0.88 MB, N100 1.094 ms / 2.55 MB, N500 27.49 ms
     / 46.85 MB (5x nodes -> 25x bytes).
   - one-off probe of N500: parse 290 µs / 1.75 MB, layout 27.44 ms /
     48.02 MB (98% of total), write 179 µs / 0 allocs.
   - one-off probe of generated chain-only 500 nodes (max_rank 499): layout
     17.3 ms / 75 MB; fan-only 500 nodes (max_rank 1): layout 260 µs /
     3.3 MB. Rank count, not node or edge count, drives the blow-up.
   - follow-up for the flowchart layout worker: hoist `recs`/`bit` allocation
     out of `countCrossings`/rank loops, reuse scratch, and avoid recounting
     all pairs after every rank (incremental delta or once per sweep).
2. **Flowchart N500 geometry is huge even though it is finite.**
   The generated N500 graph puts 250 fan-out targets at rank 1, producing a
   viewBox of about 44,972 × 25,966 px (chain-only probe: 145 × 51,966 px).
   `svg.write` still takes only 179 µs (1 MiB buffer fit, 0 allocs), so this
   is layout geometry rather than writer cost; rank spacing is ~104 px. The
   N500 output fit the 1 MiB bench buffer.
3. **Tiny official flowcharts are layout-dominated and arena-heavy.**
   One-off phase probe: `flowchart_basic` parse 2.23 µs / 7.4 KB, layout
   7.95 µs / 32.6 KB, write 2.28 µs / 0 allocs; full render 15.36 µs leaves
   ~2.9 µs glue (preprocess/detect/LimitWriter/arena). `flowchart_shapes`:
   parse 4.45 µs / 29 KB, layout 22.3 µs / 95.7 KB, write 4.41 µs; full
   render 37.0 µs. `countCrossings` per-rank allocations plus 1.5x arena
   chunk growth explain the >16 KiB B/op on 8 of 10 official rows even though
   every official row is only 1 alloc/op. The `Svg/write` micro row is 376 ns
   and `Write/*` is 0 allocs/op across all types, so the writer is not the
   problem.
4. **Docs per-example heavies.** Highest `ns/example`: `c4` 27.6 µs,
   `packet` 20.0 µs, `swimlane` 17.9 µs, `venn` 13.8 µs, `agentflow`
   13.7 µs, `state` 12.4 µs, `sankey` 12.4 µs, `railroad` 12.0 µs. Layout
   B/op per docs sweep is largest for `state` (952 KB / 22), `er` (771 KB /
   25), `sequence` (756 KB / 38), `railroad` (752 KB / 14), `class` (576 KB /
   38), `wardley` (524 KB / 19), and `swimlane` (422 KB / 13) — arena scratch
   per example of roughly 15–54 KB, worth a follow-up allocation audit.
   Writer time dominates several smaller docs types: `git` write is 82 µs of
   a 297 µs sweep (35 examples, many scene items), `sequence` write is 72 µs
   of 254 µs, `timeline` 40 µs of 113 µs, and `packet` 28 µs of 80 µs.
5. **Micro rows are healthy.** Text measurement is 7 ns short, 36 ns for 60
   ASCII (about 1.7 ns/byte), 24 ns for the 16-byte UTF-8 mix, and 0 allocs;
   `svg.writeNumber` 10 ns and `svg.writeEscaped` 52 ns are 0 allocs.
6. **Cycles.** `--cycles` worked on this host (`perf_event_paranoid=1`):
   `flowchart_basic` 50,361 cycles/op, 210,981 instructions/op, IPC 4.19;
   `sequence_basic` 12,837 cycles/op, 62,356 instructions/op, IPC 4.86;
   `all-official` 465,173 cycles/op, 1,953,693 instructions/op, IPC 4.20;
   `flowchart_shapes` 121,497 cycles/op, IPC 4.44. Full row values are in
   the `--cycles` command under How to run.

## How to run, profile, and gate

Run from the repository root inside the dev shell (`direnv exec . sh -c
'...'` or export its PATH). Use isolated caches when other workers build:
`ZIG_GLOBAL_CACHE_DIR=/tmp/zig-global-perf
ZIG_LOCAL_CACHE_DIR=/tmp/zig-local-perf`.

- Full baseline:
  `just bench -- --benchtime=200ms --count=3 --benchmem --no-env` (3m01s).
- Smoke (proves every row builds and runs; not a measurement — at 8x the
  fixed timer read inflates Text rows to ~70 ns):
  `just bench-smoke` or
  `zig build bench -- --benchtime=8x --count=1 --benchmem`.
- Machine-readable: add `--jsonl`; one JSON object per result, e.g.
  `zig build bench -- --benchtime=1x --count=1 --benchmem --jsonl
  --filter=flowchart_basic` emits
  `{"name":"Render/official/flowchart_basic","status":"ok","iters":1,"values":[{"value":43909,"unit":"ns/op"}, ...]}`.
- Hardware counters: `zig build bench -- --benchtime=200ms --count=1
  --no-env --benchmem --cycles --filter=official` (reports cycles/op,
  instructions/op, branches/op, branch-misses/op, cache-references/op,
  cache-misses/op, ipc). `perf` is not installed in this dev shell; when
  available, profile `zig build bench-bin` (`zig-out/bin/bench-mermaid`) with
  `perf record ./zig-out/bin/bench-mermaid --benchtime=200ms --count=1
  --filter=flowchart_basic` and `perf report`.
- Filtering: testingx filters are comma-separated contains/glob patterns;
  use a slashless substring or group prefix (`--filter=flowchart_basic`,
  `--filter=mono`, `--filter=^Render`, `--filter=official`, `--filter=Parse`)
  for single rows. Because testingx also applies `mayMatchChild`, a pattern
  containing `/` also selects every job sharing the text before the first
  `/` (for example `--filter=^Render/docs/pie$` runs all `Render/*` rows);
  avoid slashes when targeting one row.
- Fixtures: the suite reads `corpus/official/*.mmd` and
  `corpus/mermaid-12.1.0/docs/*-docs.json` at setup from the repository root.
  A missing or malformed fixture prints `bench: ...` with the path and fails
  that row. Adding a diagram kind is one entry in `bench/diagram_table.zig`:
  `Render/docs/<type>`, `Parse/<type>`, `Layout/<type>`, and `Write/<type>`
  rows are generated automatically (phase rows only when the module exposes
  `parse` and `layout`); `Render/official` names live in
  `bench/render_bench.zig` and scaling specs in `bench/scaling_bench.zig`.
- Regression gate suggestion (do not put timing gates in `just ci`): archive
  `--jsonl --benchmem` output on a quiet runner; hard-gate only deterministic
  signals (no FAIL rows, no unexpected SKIPs, allocs/op not above baseline)
  and compare ns/op against this baseline with a generous tolerance (for
  example flag >20–25% regressions and re-run before failing). Budget rows
  worth gating whenever quiet runners are available: official rows, N100,
  and allocation bytes; N500 is already a known fail to fix first.
