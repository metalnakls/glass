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
Use matching builds and fixtures. This is not a GPU frame-rate measurement.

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
