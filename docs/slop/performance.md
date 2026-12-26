# Performance

Baseline re-measured 2026-12-26 on a quiet tree at commit `846a01f`
(flowchart layout rewrite plus slack/label fixes), after all 33 diagram
modules landed. This file records methodology, budgets, hotspots, the
post-fix numbers, and how to run or extend the benchmark suite. Numbers are a
baseline to compare against, not a guarantee: rerun the same command on a
quiet host before using them for a regression gate. The pre-fix numbers are
kept in the Post-fix note for comparison.

## Host and method

- Host: NixOS 27.05, Linux `7.3.7` aarch64, 8 vCPUs (Neoverse-V3), 1 thread
  per core. `perf_event_paranoid=1`; testingx `--cycles` works directly.
- Toolchain: Zig 0.17.1, dev shell via `direnv exec .`.
- Suite: `zig build bench` compiles `bench/` and the mermaid module in
  ReleaseFast (`.fast`), output binary `bench-mermaid`.
- Baseline commands (quiet tree, commit `846a01f`): full sweep
  `zig build bench -- --benchtime=100ms --count=2 --benchmem --no-env`
  (2m47s including build, 167 rows, exit 0, no SKIP/FAIL rows), plus focused
  runs with better precision:
  `--benchtime=300ms --count=3 --benchmem --no-env --filter=official`,
  `--benchtime=200ms --count=3 --filter=scaling`,
  `--benchtime=300ms --count=3 --filter=Text,^Svg`, and
  `--benchtime=150ms --count=2 --filter=docs`. Each table cell uses the
  focused run's median where one exists and the full sweep's median
  otherwise; B/op and allocs/op are constant across counts.
- Delta re-measurement at `9246b9e` (C4 spacing/routing polish): the four
  C4 rows plus `Render/all-official` and `Render/docs-all` were re-measured
  on the quiet HEAD tree with `--benchtime=300ms --count=3 --benchmem
  --no-env` (`--filter=c4`, `all-official`, `docs-all`); those table cells
  and the C4 notes reflect HEAD `9246b9e`. All other rows remain from the
  `846a01f` pass above.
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
- Run conditions: this re-baseline ran on a quiet checkout after the fix
  workers landed; the earlier pre-fix baseline ran alongside concurrent
  worker builds. Official rows varied by about 0.5% across the 3 counts;
  treat smaller deltas as noise.
- Geometry check: the N500 viewBox and SVG size in Hotspot 2 were verified
  with the ReleaseFast CLI (`zig build cli -Doptimize=ReleaseFast`) on the
  same generated source; the bench suite itself only records timing and
  allocation counters.
- References for context (from `docs/slop/references.md`, not re-measured):
  mermaid-rs-renderer reports ~1.3 ms for a small flowchart and ~0.07 ms for a
  sequence; mermaid-cli is ~2 s. This baseline is 11.5 µs for
  `flowchart_basic` and 3.9 µs for `sequence_basic`.

## Budgets

| Row / budget                       |                 Budget |                        Measured | Result                                    |
| ---------------------------------- | ---------------------: | ------------------------------: | ----------------------------------------- |
| `Render/official/flowchart_basic`  |               ≤ 150 µs |                        11.46 µs | pass (13x margin)                         |
| `Render/official/flowchart_shapes` |               ≤ 250 µs |                        21.28 µs | pass (12x margin)                         |
| `Render/official/flowchart_labels` |               ≤ 200 µs |                        13.02 µs | pass (15x margin)                         |
| `Render/official/sequence_basic`   |                ≤ 30 µs |                         3.93 µs | pass                                      |
| `Render/official/sequence_frames`  |                ≤ 60 µs |                         9.27 µs | pass                                      |
| `Render/official/class_basic`      |               ≤ 100 µs |                         6.11 µs | pass                                      |
| `Render/official/state_basic`      |               ≤ 100 µs |                         7.90 µs | pass                                      |
| `Render/scaling/flowchart/N100`    |                 ≤ 3 ms |                        167.5 µs | pass (18x margin)                         |
| `Render/scaling/flowchart/N500`    |                ≤ 25 ms |                        874.8 µs | **pass** (29x margin)                     |
| `Text/width/short`                 |                ≤ 20 ns |                            7 ns | pass                                      |
| `Text/width/60ascii`               |                ≤ 60 ns |                           35 ns | pass                                      |
| `Text/width/utf8`                  |               ≤ 100 ns |                           24 ns | pass                                      |
| `Text/*` allocations               |            0 allocs/op |                               0 | pass                                      |
| `Scene/*`, `Svg/*` allocations     |            0 allocs/op | 0 on all Write/* and Svg/* rows | pass                                      |
| Render allocs/op                   | ≤ 4 tiny, ≤ 16 at N500 |    1 on all single-diagram rows | pass                                      |
| Render B/op tiny                   |               ≤ 16 KiB |  fails on 8 of 10 official rows | **fail** (16.6–59.2 KiB; see text)        |
| Render B/op N500                   |              ≤ 128 KiB |                         3.02 MB | **fail** (down from 46.85 MB; still over) |
| Docs throughput                    |                 report |      5.171 ms/sweep, 23.75 MB/s | recorded                                  |

All **time** budgets pass, including `Render/scaling/flowchart/N500`
(874.8 µs, 29x under the 25 ms cap). Every single-diagram render row is
1 alloc/op, so the allocation-count budgets pass; aggregate rows are one arena
per diagram (`all-official` 10, `docs-all` 521). The byte budgets are the remaining gap:
`sequence_basic` (12.2 KiB) and `class_basic` (15.6 KiB) are under the
16 KiB tiny target, while the other eight official rows are 16.6–59.2 KiB
(`flowchart_styles` 16.6 KiB to `flowchart_shapes` 59.2 KiB), and N500 is
3.02 MB versus 128 KiB. The worry thresholds from `recon-theme-perf.md`
(N500 >100 ms, etc.) are not approached.

## Post-fix note (846a01f, 9246b9e)

Commit `846a01f` rewrote the flowchart layout and added slack/label fixes in
`class`, `er`, `c4`, and `state`. Pre-fix -> post-fix on this host:

- Flowchart layout: N100 1.094 ms -> 167.5 µs (-84.7%), N500 27.49 ms ->
  874.8 µs (-96.8%, ~31x faster), N500 B/op 46.85 MB -> 3.02 MB (-93.6%).
  The old per-rank `countCrossings` allocation/sort hotspot is gone; scaling
  is now near-linear (N50 85.6 µs, N100 167.5 µs, N500 874.8 µs; 5x nodes ->
  5.2x time).
- Official flowcharts: `flowchart_basic` 15.36 -> 11.46 µs (-25%),
  `flowchart_labels` 18.47 -> 13.02 µs (-30%), `flowchart_shapes` 37.05 ->
  21.28 µs (-43%), `flowchart_subgraph` 12.56 -> 8.88 µs (-29%);
  `all-official` 142.3 -> 109.6 µs (-23%) at `846a01f` (109.0 µs at HEAD).
- Tradeoff from the slack/label fixes at `846a01f`: layout phase grew for
  `class` (93.2 -> 104.3 µs/sweep, +11.9%), `er` (99.5 -> 115.3 µs,
  +15.9%), `c4` (48.7 -> 52.5 µs, +7.9%), and `state` (152.6 -> 162.1 µs,
  +6.2%). Render docs sweeps grew correspondingly by 5.2% (`class`), 7.9%
  (`er`), 2.3% (`c4`), and 3.5% (`state`); `Render/docs-all` moved
  4.83 -> 5.17 ms (+7.1%) in that pass. All remain well inside the budgets.
- C4 polish (`9246b9e`, wider C4 spacing and relation routing): at HEAD
  `Render/docs/c4` is 169.4 -> 220.1 µs (+30.0% vs `846a01f`; 165.5 ->
  220.1 µs, +33.0% vs pre-fix), `Layout/c4` 52.5 -> 101.0 µs (+92.2% vs
  `846a01f`; 48.7 -> 101.0 µs, +107.5% vs pre-fix), `Parse/c4` 26.7 ->
  26.8 µs (+0.5%), `Write/c4` 38.7 -> 39.1 µs (+1.1%), and docs `c4` B/op
  545.7 -> 558.1 KB (layout B/op 399.5 -> 412.0 KB). `Render/all-official`
  has no C4 source and is unchanged within noise (109.6 -> 109.0 µs);
  `Render/docs-all` measured 4.79 ms at HEAD (25.63 MB/s, 10.86 MB/op,
  521 allocs/op; the `846a01f` pass read 5.17 ms). Only C4 is affected by
  this polish, and the time budgets still pass.
- Remaining after the fix: the allocation-byte targets still fail (tiny
  official rows 16.6–59.2 KiB vs 16 KiB; N500 3.02 MB vs 128 KiB), and N500
  geometry is still ~45k x 26k px. Latency and allocation-count targets pass.

## Micro rows

Focused micro run (`--filter=Text,^Svg`, 300ms x3). `Svg/write` is the
4-item scene in `bench/bench.zig`; `Render/pie/docs1|2` are the two pie docs
examples kept from the original suite.

| Row                  | ns/op |  MB/s | B/op | allocs/op |
| -------------------- | ----: | ----: | ---: | --------: |
| `Text/width/short`   |     7 |     — |    0 |         0 |
| `Text/width/60ascii` |    35 |     — |    0 |         0 |
| `Text/width/utf8`    |    24 |     — |    0 |         0 |
| `Text/width/bold`    |     7 |     — |    0 |         0 |
| `Text/width/mono`    |     5 |     — |    0 |         0 |
| `Svg/write`          |   386 |     — |    0 |         0 |
| `Svg/writeNumber`    |    10 |     — |    0 |         0 |
| `Svg/writeEscaped`   |    56 |     — |    0 |         0 |
| `Render/pie/docs1`   |  2514 | 34.21 | 2944 |         1 |
| `Render/pie/docs2`   |  4558 | 61.00 | 4862 |         1 |

## Official corpus rows

`corpus/official/*.mmd` reads at setup; `Render/all-official` renders all 10
official sources in one op (109.6 µs, 1 alloc per diagram).

| Row                                  |  ns/op |  MB/s |   B/op | allocs/op |
| ------------------------------------ | -----: | ----: | -----: | --------: |
| `Render/official/flowchart_basic`    |  11457 | 10.47 |  22844 |         1 |
| `Render/official/flowchart_edges`    |  15859 | 13.37 |  56364 |         1 |
| `Render/official/flowchart_labels`   |  13024 | 17.12 |  25680 |         1 |
| `Render/official/flowchart_shapes`   |  21280 | 12.22 |  60600 |         1 |
| `Render/official/flowchart_styles`   |   9971 | 32.59 |  16964 |         1 |
| `Render/official/flowchart_subgraph` |   8883 | 17.22 |  21884 |         1 |
| `Render/official/sequence_basic`     |   3925 | 26.49 |  12496 |         1 |
| `Render/official/sequence_frames`    |   9272 | 30.74 |  38192 |         1 |
| `Render/official/class_basic`        |   6110 | 14.24 |  16008 |         1 |
| `Render/official/state_basic`        |   7898 | 11.77 |  23768 |         1 |
| `Render/all-official`                | 108956 | 17.09 | 294800 |        10 |

## Scaling rows

Generated inputs in `bench/scaling_bench.zig`. `flowchart/N<n>` is N labelled
nodes and N edges: a chain over the first half, a fan from `n0` to the second
half, and a back edge from the last node to `n0` (cycle breaking).
`sequence/N<n>` is N alternating messages. The other rows are one larger
chart/tree/git input each (`pie/N50`, `mindmap/N100`, `treeview/N100`,
`git/N100`, `timeline/N50`, `xychart/N60`). Flowchart now scales near-linearly:
5x nodes (N100 -> N500) costs about 5.2x time and 5.5x arena bytes.

| Row                             |  ns/op |  MB/s |    B/op | allocs/op |
| ------------------------------- | -----: | ----: | ------: | --------: |
| `Render/scaling/flowchart/N10`  |  18512 | 15.29 |   44700 |         1 |
| `Render/scaling/flowchart/N50`  |  85568 | 17.51 |  303356 |         1 |
| `Render/scaling/flowchart/N100` | 167457 | 18.05 |  545068 |         1 |
| `Render/scaling/flowchart/N500` | 874842 | 18.94 | 3021564 |         1 |
| `Render/scaling/sequence/N10`   |   9309 | 25.57 |   36784 |         1 |
| `Render/scaling/sequence/N50`   |  35825 | 28.97 |  187512 |         1 |
| `Render/scaling/sequence/N100`  |  68853 | 29.60 |  359248 |         1 |
| `Render/scaling/pie/N50`        |  26450 | 37.84 |   44056 |         1 |
| `Render/scaling/mindmap/N100`   |  55869 | 27.15 |  120528 |         1 |
| `Render/scaling/treeview/N100`  |  46521 | 57.52 |  118864 |         1 |
| `Render/scaling/git/N100`       |  37330 | 29.23 |  173600 |         1 |
| `Render/scaling/timeline/N50`   |  48271 | 20.70 |   96424 |         1 |
| `Render/scaling/xychart/N60`    |  15645 | 38.67 |   46672 |         1 |

## Docs rows

Every example of each `corpus/mermaid-12.1.0/docs/<type>-docs.json` is
rendered in one sweep; `ns/example` normalizes by the example count. The
aggregate `Render/docs-all` row renders all 522 examples in one op:
4.790 ms/op, 25.63 MB/s, 10.86 MB/op, 521 allocs/op at HEAD `9246b9e`
(about one arena chunk per example on average; see the per-type rows). The
`c4` row and the aggregate are from the `9246b9e` re-measurement; the rest
are from the `846a01f` pass.

| Type          | Examples | ns/op (sweep) | ns/example |  MB/s | B/op (sweep) | allocs/op |
| ------------- | -------: | ------------: | ---------: | ----: | -----------: | --------: |
| agentflow     |       12 |        175232 |    14602.6 | 23.67 |       631752 |        12 |
| architecture  |        6 |         51856 |     8642.7 | 49.62 |       154384 |         6 |
| block         |       30 |         86362 |     2878.8 | 31.67 |       326600 |        30 |
| c4            |        6 |        220111 |    36685.2 | 57.25 |       558112 |         6 |
| class         |       38 |        284330 |     7482.4 | 24.55 |       754768 |        38 |
| cynefin       |        3 |         16172 |     5390.8 | 46.80 |        42112 |         3 |
| er            |       25 |        267622 |    10704.9 | 21.79 |       942080 |        25 |
| eventmodeling |       12 |         60390 |     5032.5 | 35.52 |       104720 |        12 |
| flowchart     |      114 |        495868 |     4349.7 | 18.88 |       939280 |       114 |
| gantt         |       11 |         73076 |     6643.3 | 63.29 |       115280 |        10 |
| git           |       35 |        293286 |     8379.6 | 52.53 |       776600 |        35 |
| info          |        2 |          2674 |     1336.8 |  7.11 |         1860 |         2 |
| ishikawa      |        1 |          8178 |     8177.5 | 53.56 |        12200 |         1 |
| journey       |        1 |          7046 |     7045.5 | 28.10 |        13624 |         1 |
| kanban        |        3 |         16911 |     5637.0 | 63.80 |        34510 |         3 |
| mindmap       |       13 |         33452 |     2573.3 | 31.80 |        45208 |        13 |
| packet        |        4 |         80202 |    20050.4 | 10.41 |       110152 |         4 |
| pie           |        2 |          7129 |     3564.5 | 51.05 |         7806 |         2 |
| quadrant      |        3 |         18092 |     6030.5 | 82.08 |        30240 |         3 |
| radar         |        3 |         24882 |     8293.8 | 34.16 |        36904 |         3 |
| railroad      |       14 |        168806 |    12057.6 | 15.64 |       843784 |        14 |
| requirement   |        9 |         70791 |     7865.7 | 51.34 |       187800 |         9 |
| sankey        |        8 |         99519 |    12439.9 | 35.00 |       130264 |         8 |
| sequence      |       38 |        254138 |     6687.8 | 30.51 |       887496 |        38 |
| state         |       22 |        281747 |    12806.7 | 16.59 |      1154160 |        22 |
| swimlane      |       13 |        159812 |    12293.2 | 24.15 |       362416 |        13 |
| timeline      |       14 |        113622 |     8115.9 | 40.50 |       174488 |        14 |
| treemap       |        8 |         41548 |     5193.6 | 33.19 |        86320 |         8 |
| treeview      |       13 |         51524 |     3963.4 | 43.61 |        65216 |        13 |
| usecase       |       24 |        211978 |     8832.4 | 30.65 |       545344 |        24 |
| venn          |        8 |        110613 |    13826.6 | 11.12 |        50344 |         8 |
| wardley       |       19 |        178052 |     9371.2 | 27.31 |       565512 |        19 |
| xychart       |        8 |         67428 |     8428.6 | 35.91 |       165072 |         8 |

## Phase rows

Per-type attribution over all docs examples of that type (full sweep,
100ms x2); timings are sweeps (compare with the per-type docs row, where the
remainder is preprocess, detect, arena setup, and writer glue). `Write/*`
uses a prebuilt scene and a fresh fixed writer per example, so its 0 B/op /
0 allocs/op is the expected invariant for allocator-free `scene`/`svg`. Parse
and Layout use one fresh arena per example: their allocs/op is about the
example count in the Docs table (for example `Parse/flowchart` is 114
allocs/op for 114 examples; `Parse/gantt` is 10 for 11 examples), and Write
is 0 allocs/op for all 33 types.

| Type          | Parse ns/op | Layout ns/op | Write ns/op | Parse B/op | Layout B/op | Write B/op |
| ------------- | ----------: | -----------: | ----------: | ---------: | ----------: | ---------: |
| agentflow     |       42666 |        84320 |       18508 |     199826 |      427408 |          0 |
| architecture  |        8189 |        14458 |       14049 |      22532 |      132936 |          0 |
| block         |       19414 |        15237 |       21289 |     163992 |      124544 |          0 |
| c4            |       26794 |       100999 |       39138 |     129376 |      411976 |          0 |
| class         |       62998 |       104300 |       44396 |     136504 |      602168 |          0 |
| cynefin       |        1894 |         2658 |        5404 |       2640 |       39008 |          0 |
| er            |       26742 |       115294 |       53288 |     140408 |      792600 |          0 |
| eventmodeling |        5724 |         7203 |       22492 |      32496 |       76536 |          0 |
| flowchart     |      115178 |       189354 |       82621 |     435036 |      473544 |          0 |
| gantt         |        9726 |        17190 |       18896 |      19518 |       85752 |          0 |
| git           |       59167 |        35424 |       81870 |     212784 |      557432 |          0 |
| info          |          38 |          255 |        1179 |          0 |        1860 |          0 |
| ishikawa      |         574 |         1942 |        2568 |       2568 |        9896 |          0 |
| journey       |         658 |         1256 |        2634 |       2344 |       11088 |          0 |
| kanban        |        2960 |         4030 |        4679 |      11720 |       21582 |          0 |
| mindmap       |        3538 |         6398 |       10405 |      15112 |       31048 |          0 |
| packet        |        1430 |        12177 |       27850 |       3144 |       74868 |          0 |
| pie           |         524 |         1197 |        2244 |        576 |        7278 |          0 |
| quadrant      |        2974 |         1820 |        5672 |       5504 |       13680 |          0 |
| radar         |        3552 |         1218 |        9018 |      11272 |       24632 |          0 |
| railroad      |       17142 |        17766 |       61876 |      81992 |      751880 |          0 |
| requirement   |        7206 |        24505 |       16868 |      15616 |      164560 |          0 |
| sankey        |        7612 |        28954 |       26900 |      19558 |      107272 |          0 |
| sequence      |       25672 |        72686 |       72382 |     123232 |      755736 |          0 |
| state         |       24990 |       162131 |       41466 |     150192 |      989616 |          0 |
| swimlane      |       45641 |        52982 |       26174 |     184632 |      171216 |          0 |
| timeline      |        4420 |        22524 |       40287 |      14320 |      157872 |          0 |
| treemap       |        5894 |        10944 |       10514 |      44320 |       40016 |          0 |
| treeview      |       19088 |         3382 |       12906 |      29552 |       36456 |          0 |
| usecase       |       30180 |        77246 |       42252 |     114134 |      401352 |          0 |
| venn          |        4670 |        94696 |        5044 |      15488 |       33960 |          0 |
| wardley       |       19854 |        39728 |       56002 |      42960 |      523824 |          0 |
| xychart       |        6226 |         6871 |       23728 |      10344 |      150800 |          0 |

## Hotspots

1. **Flowchart scaling is fixed; the remaining cost is arena bytes.**
   Commit `846a01f` removed the per-rank `countCrossings` allocation/sort loop
   in `src/diagrams/flowchart/layout.zig`. Pre-fix scaling was N50 0.515 ms /
   0.88 MB, N100 1.094 ms / 2.55 MB, N500 27.49 ms / 46.85 MB; now it is
   N50 85.6 µs / 303 KB, N100 167.5 µs / 545 KB, N500 874.8 µs / 3.02 MB
   (5x nodes -> 5.2x time, 5.5x bytes). N500 passes the 25 ms latency budget
   with 29x margin. Its B/op is still over the 128 KiB byte target (3.02 MB,
   ~23x); the docs `Layout/flowchart` sweep is 189.4 µs / 474 KB over 114
   examples (~4.2 KB/example) and every single-diagram render row is
   1 alloc/op. A follow-up allocation audit of layout scratch is only needed
   if the byte target is enforced.
2. **Flowchart N500 geometry is still huge even though it is fast and finite.**
   The generated N500 graph puts 250 fan-out targets at rank 1, producing a
   viewBox of 44,971.645 × 25,966 px (verified by rendering the same source
   with the ReleaseFast CLI; SVG 244.9 KB, fits the 1 MiB bench buffer,
   viewBox finite and in-bounds). Rank spacing is ~104 px. Writing is not the
   bottleneck (`Write/flowchart` averages 0.72 µs/example over the 114 docs
   examples; the `Svg/write` micro row is 386 ns); this is layout geometry, so
   consumers rendering dense fan-outs should expect large viewBoxes.
3. **Tiny official rows are layout/arena-heavy; the byte budget is still
   missed.** Official rows: `flowchart_basic` 11.46 µs / 22.8 KB,
   `flowchart_labels` 13.02 µs / 25.7 KB, `flowchart_shapes` 21.28 µs /
   60.6 KB, `flowchart_edges` 15.86 µs / 56.4 KB, `flowchart_styles` 9.97 µs
   / 17.0 KB, `flowchart_subgraph` 8.88 µs / 21.9 KB, `sequence_frames`
   9.27 µs / 38.2 KB, `state_basic` 7.90 µs / 23.8 KB; only
   `sequence_basic` (3.93 µs / 12.5 KB) and `class_basic` (6.11 µs /
   16.0 KB) are under 16 KiB. All are 1 alloc/op. Docs `flowchart` phase
   averages: parse 1.01 µs, layout 1.66 µs, write 0.72 µs per example
   (3.39 µs sum) against 4.35 µs/example full render, leaving ~0.96 µs
   preprocess/detect/arena glue. Layout is still the largest phase, but the
   over-16 KiB B/op is dominated by arena chunk capacity (1.5x growth), not a
   leak; the old 23.9–126 KiB range is down to 16.6–59.2 KiB.
4. **Docs per-example heavies.** Highest `ns/example`: `c4` 36.7 µs
   (after the `9246b9e` C4 polish; layout 101 µs/sweep, 412 KB B/op),
   `packet` 20.1 µs, `agentflow` 14.6 µs, `venn` 13.8 µs, `state` 12.8 µs,
   `sankey` 12.4 µs, `swimlane` 12.3 µs, `railroad` 12.1 µs. Layout B/op
   per docs sweep is largest for `state` (990 KB / 22), `er` (793 KB / 25),
   `sequence` (756 KB / 38), `railroad` (752 KB / 14), `class` (602 KB /
   38), `git` (557 KB / 35), `wardley` (524 KB / 19), `flowchart` (474 KB /
   114), `agentflow` (427 KB / 12), and `c4` (412 KB / 6) — per-example
   arena scratch of roughly 4–69 KB. Writer time dominates several smaller
   docs sweeps: `git` write 82 µs of 293 µs, `sequence` write 72 µs of
   254 µs, `railroad` write 62 µs of 169 µs, `timeline` write 40 µs of
   114 µs, and `packet` write 28 µs of 80 µs.
5. **Micro rows are healthy.** Text measurement is 7 ns short, 35 ns for 60
   ASCII (about 1.6 ns/byte), 24 ns for the 16-byte UTF-8 mix, and 0 allocs;
   `svg.writeNumber` 10 ns and `svg.writeEscaped` 56 ns are 0 allocs,
   `svg.write` is 386 ns for the 4-item scene.
6. **Cycles.** `--cycles` worked on this host (`perf_event_paranoid=1`):
   `flowchart_basic` 37,534 cycles/op, 172,591 instructions/op, IPC 4.60;
   `sequence_basic` 12,649 cycles/op, 62,339 instructions/op, IPC 4.93;
   `all-official` 357,782 cycles/op, 1,606,883 instructions/op, IPC 4.49;
   `flowchart_shapes` 69,451 cycles/op, IPC 4.85. Full row values are in the
   `--cycles` command under How to run.

## How to run, profile, and gate

Run from the repository root inside the dev shell (`direnv exec . sh -c
'...'` or export its PATH). Use isolated caches when other workers build or
when comparing runs: `ZIG_GLOBAL_CACHE_DIR=/tmp/zig-global-perf2
ZIG_LOCAL_CACHE_DIR=/tmp/zig-local-perf2`.

- Full re-baseline:
  `just bench -- --benchtime=100ms --count=2 --benchmem --no-env` (2m47s
  including a cold build; 167 rows). For higher precision on the budget rows,
  add focused runs: `--benchtime=300ms --count=3 --filter=official`,
  `--benchtime=200ms --count=3 --filter=scaling`,
  `--benchtime=300ms --count=3 --filter=Text,^Svg`, and
  `--benchtime=150ms --count=2 --filter=docs`. A 200ms count 3 full sweep is
  optional on a quiet host.
- Smoke (proves every row builds and runs; not a measurement — at 8x the
  fixed timer read inflates the Text rows): `just bench-smoke` (167 rows,
  exit 0) or `zig build bench -- --benchtime=8x --count=1 --benchmem`.
- Machine-readable: add `--jsonl`; one JSON object per result, e.g.
  `zig build bench -- --benchtime=1x --count=1 --benchmem --jsonl
  --filter=flowchart_basic` emits
  `{"name":"Render/official/flowchart_basic","status":"ok","iters":1,"values":[{"value":18680,"unit":"ns/op"}, ...]}`.
- Hardware counters: `zig build bench -- --benchtime=100ms --count=1
  --no-env --benchmem --cycles --filter=official` (reports cycles/op,
  instructions/op, branches/op, branch-misses/op, cache-references/op,
  cache-misses/op, ipc). `perf` is not installed in this dev shell; when
  available, profile `zig build bench-bin` (`zig-out/bin/bench-mermaid`) with
  `perf record ./zig-out/bin/bench-mermaid --benchtime=100ms --count=1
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
  `--jsonl --benchmem` output on a quiet runner; hard-gate deterministic
  signals (no FAIL rows, no unexpected SKIPs, allocs/op not above baseline)
  and compare ns/op against this baseline with a generous tolerance (for
  example flag >20–25% regressions and re-run before failing). Official
  rows, N100, and N500 latency now all clear their budgets, so they are the
  right candidates for a soft gate; allocation-byte budgets still fail and
  should stay advisory until the layout scratch is reduced.
