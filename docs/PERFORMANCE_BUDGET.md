# Echo performance budget

The targets below are proposals. Record an A14 iPhone 12 Pro baseline and an M-series Mac baseline before ratifying them. For each row, use the Release-optimised `Echo Perf` configuration. Record the median of five runs after one warm-up unless the row specifies a different statistic.

## Measurement table

| Interval / metric | Begins → ends | Fixture | Target (proposed) | Tool | Policy |
|---|---|---|---|---|---|
| Launch.AppInit → first frame | `App.init` → first `onAppear` of the root | real library | ≤400 ms iPhone, ≤600 ms Mac | XCTApplicationLaunchMetric + signpost | nightly warn |
| Launch.DatabaseOpen | open start → migrator done | shipped-shape DB | ≤100 ms | signpost | nightly warn |
| Launch.RestoreSelection | restore start → title/cover shown (elapsed); main-thread time inside it | 1 restored book | elapsed ≤300 ms; main ≤150 ms | signpost; Time Profiler main-thread lane | decides B-6 |
| Launch.ContainerRepair | repair start → end | moved container | measure only | signpost | decides the dropped steady-state skip |
| Player.Tick | timer fire → presenter writes done | playing book | ≤1 ms | signpost | nightly warn |
| Reader.open | tab shown → first paragraph visible | F-Book (150k words, 5,000 blocks) | ≤500 ms | signpost | nightly warn |
| Reader.edit.ack | tap → acknowledgement pulse | F-Book | ≤100 ms | signpost | nightly warn |
| Reader.edit.result | tap → committed snapshot published | F-Book | ≤1 s, no hang >250 ms | signpost + Hangs instrument | nightly warn |
| ReaderTabSwitch | tab tap → first paragraph visible | F-Book | measure only; decides B-7 | signpost | — |
| PDF.open | open → first page drawn | F-PDF (300 pages) | ≤500 ms, 0 ms main-thread DB | signpost + probe | nightly warn / CI probe |
| Shelf.snapshot | load start → snapshot ready | F-Library (1,000 books) | ≤150 ms off-main | signpost | nightly warn |
| StatsLoad | load start → tiles ready | F-Stats (20,000 segment rows) | ≤150 ms p95 | signpost | nightly warn |
| Capture.ack / Capture.result | tap → acknowledgement; tap → durable result | any book | ≤50 ms / ≤500 ms | signpost | nightly warn |
| ResumeCheckpoint | trigger → durable commit (elapsed); main-thread time inside it | any book | elapsed ≤250 ms; main ≤1 ms | signpost; Time Profiler | nightly warn |
| WatchContextBuild | build start → payload ready | F-Stats + 200 due cards | ≤48 KB serialized | signpost + byte count test | CI test (bytes) |
| Narration.firstAudio | render start → first buffer | F-Book chapter 1 | measure only | signpost | — |
| Reader scroll hitches | — | F-Book | ≤5 ms/s hitch time | XCTOSSignpostMetric | nightly warn |

The subsystem is `com.echo.audiobooks`. The trace also includes `Reader.reload`, `Reader.tapSeek`, `Shelf.regroup`, `Narration.prepare`, `Narration.renderSegment`, and `ResumeCheckpoint.Enqueue`. Pair the Points of Interest or os_signpost instrument with Hangs. Use Animation Hitches or the XCTest scroll metric for hitch data. Use Time Profiler to measure main-thread work.

Existing paths define the initial probes. The restore interval measures restore dispatch. Reader tab-switch timing begins when the selected tab changes, and PDF timing ends at the first visible PDFKit page layout. The checkpoint interval now wraps trigger-to-durable-commit on the serialized `ResumeCheckpointWriter` across periodic (15 s wall or media time), seek (> 5 s), chapter/track-change, pause/interruption/route-disconnect, background, and book-switch triggers, while `ResumeCheckpoint.Enqueue` measures the main-thread enqueue work. Revisit the remaining boundaries when later slices add explicit restore and rendering completion hooks.

## Fixtures

Build the `echo-cli` target with the `Echo Perf` configuration and `SWIFT_COMPILATION_MODE=incremental`, then pass its executable to `Scripts/perf/make-fixtures` followed by a new output directory. The script generates an Echo SQLite database, silent audio and a 300-page PDF. It seeds 5,000 blocks of 30 words, 1,000 books and 20,000 completed listening segments and 200 due cards. For a fixture moved to a device, pass `--runtime-root` with the absolute destination directory, then transfer the entire fixture directory there.

Run the app built with `Echo Perf` and pass `-EchoPerfFixture <absolute path to echo.sqlite>` as launch arguments. The app copies the database to a unique temporary directory before opening it. Keep the generated media and PDF at the recorded paths. The ordinary Release configuration does not parse this launch argument.

## CI

Gate on deterministic counts such as observation notifications, statements, query plans and serialized bytes, or use a probe that checks the executor. Keep timing results advisory until the device baseline is recorded. MetricKit writes recent timestamped metric and diagnostic JSON to local Application Support.
