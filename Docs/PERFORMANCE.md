# List performance audit — 2026-10-06

## Evidence

A 25-second CPU Profiler recording of the installed debug app collected 15,236 samples. Its largest identified leaf costs were SwiftUI AttributeGraph updates, propagation, and runtime allocation/dispatch. The recording included list interactions, but automation was interrupted by concurrent user input, so it is not a controlled scrolling benchmark. It does not measure GPU frame time or establish a before/after speedup.

## Changes

- Match the folder flight to the native row animation (260 ms). Previously every flight also waited through an unconditional 320 ms settling animation, even at its correct destination. Now only displaced destinations receive a 120 ms correction; later changes receive bounded 80 ms corrections. The same live glass view still flies.
- Avoid repeating unchanged frame, transform, rotation, opacity, and visibility writes during native icon layout. Ignore scroll cancellation when no flight is active.
- Preserve header-specific section insets instead of overriding them with zero at the enclosing row collection.
- Apply header scroll coordinates without inherited AppKit animation timing; retain the existing opacity and blur transitions.

## Remaining costs and validation

Each glass icon still contains a live system glass effect. Frost adds a material and blur, and nonzero HDR adds a separate highlight pass. These settings remain shared and user-controlled; this audit does not silently reduce quality. Native List recycling, SwiftUI layout, and artwork realization remain measurable costs.

The flight tests cover late destination movement, view identity, ownership recovery, and all visible members. The complete test suite and canonical debug build/install validate the source. Perceived smoothness, header spacing, and GPU hitches still need a visual check on the installed app. A controlled repeatable scroll recording with frame-time instrumentation is needed before claiming a measured improvement.

## Build checks

Run either configuration without installing or publishing anything.

```sh
python3 -B Scripts/check-regressions.py debug
python3 -B Scripts/check-regressions.py release
```

The build stops if Swift fails or any required test is absent, skipped or fails.
When renaming a test, update `REQUIRED` in the script and run both commands.
The suite exercises the production list offscreen, header handoff, artwork,
inspector updates, visibility batching and shared file reads. SwiftPM matches
the build configuration but does not exercise the signed bundle or compositor.

`LibraryLifecycleTests.flingAndClose` mounts the same 250-record list as the
timing fixture. It jumps down twice, reverses to the top and checks the blur
immediately, before waiting for visible artwork to recover. After close, the
window, host, table and presentation model must all release. A process-wide
memory reading cannot distinguish those objects from reusable system caches.

Run `python3 -B Tests/Scripts/test_build_install.py` to check rejection,
replacement and rollback with temporary bundles. For broader coverage run
`swift test --package-path . --disable-sandbox --no-parallel`. The full suite
can show native fixture windows.

## Repeatable local checks

Run the opt-in test by itself with no other benchmarks running.

```sh
GLASS_BENCHMARK=1 swift test --package-path . --disable-sandbox --filter GlassPerformanceTests
```

Compare the same machine, build configuration, appearance, settings and display
scale. The size fixture reports nine cold and warm passes at 100, 1,000 and
10,000 files. Warm passes include rebuilding the size array. The library fixture
hosts the production List offscreen with synthetic records, native selection
and an isolated completion visibility reporter. It records elapsed and main-thread CPU time for synchronous scroll
and selection work, process resident memory after repeated passes, and process
CPU over three idle seconds. It does not exercise a server, real media decoding
or WindowServer presentation. Treat the timings as diagnostics. Compare repeat
runs and stable plateaus before attributing a slowdown or leak.

An empty provider delta still refreshes visible details, retries pending
operations and honors cache expiry. Watch registration follows changed records.
Overlapping file-list readers share a source and torrent request, while forced
reads after edits get a new request. Cache checkpoints on deactivation and
periodic writes share one serial queue with synchronous durable edits. The
termination path awaits its last checkpoint before releasing the local engine.

### Long scrolls

`GLASS_BENCHMARK=1 GLASS_FAST_SCROLL=1 swift test --package-path . --disable-sandbox --filter GlassPerformanceTests.library`
runs three forward and reverse sweeps of 60 steps each on the native List.
Each step covers up to 80 percent of the viewport. The metric is synchronous
main-thread CPU time including layout, excluding the gap between inputs.
For optimized measurements add `-c release --no-parallel`. Compare runs
within the same configuration on the same machine. Record the revision,
load, median and p95 for each sweep. Timing stays diagnostic because CPU
work excludes compositor and display latency.

Baseline at `d09c58f` on 2026-12-12, Release first, 60 jumps per sweep.
Each cell gives median / p95 main-thread CPU in milliseconds. Load is the
one-minute system average before starting each run.

| Configuration | Load | First sweep | Second sweep | Third sweep |
| --- | ---: | ---: | ---: | ---: |
| Release | 10.77 | 30.4 / 76.3 | 23.4 / 38.9 | 20.3 / 24.8 |
| Debug | 9.59 | 20.4 / 47.5 | 19.8 / 23.2 | 20.0 / 24.0 |

The sampled row used lightweight artwork throughout both runs. The first
sweep includes cold work. Run order and load differ, so these numbers
cannot establish a speedup or rank the two configurations.

The clip observer in `TorrentArtworkPreloader` owns fast-scroll detection.
A jump of at least 96 points or speed of 2,400 points per second pauses
lookahead, folder resolution and new preview work. Rows show cached artwork
or file-type icons without a separate animation host. Transfer buttons
keep their actions and hit areas. The 1,200-point-per-second exit threshold
and 120 ms settling delay prevent repeated swaps during momentum. The delay
starts after the current layout work, so even an overloaded frame leaves
time for the next input. The fixture samples a visible row after each step
to detect premature return of full artwork during a fling.
Programmatic view-mode restoration keeps the live renderers. The icon
grid keeps its own visibility-driven lookahead.
