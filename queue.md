# Glass

## Work queue

1. **Fast scrolling** · Paused by request · Glass · 2026-12-13
   The experiment defers swipe, context menu and rename gestures on eligible rows during fast flings. It is off by default. Nine default checks and two opt-in offscreen checks passed. When work resumes, compare the [scroll benchmark](Docs/PERFORMANCE.md#long-scrolls) with and without `GLASS_DEFER_FLING_INTERACTIONS=1`. Measure first-jump stalls separately from warm sweeps and check selection, transfer actions and gesture restoration on a trackpad. No release planned.

## Completed

- **Season grouping** · 2026-12-13 · Installed locally. Verified the expanded and collapsed groups in the live library. Missing season labels recover from episode names. The trigger for losing the original labels remains unknown.
- **Inspector preview** · 2026-12-13 · Installed locally. The waiting inspector uses the existing artwork and progress controls. All 418 tests passed. Standalone screenshots now register bundled appearance settings. Verified light and dark folder previews offscreen.

- **Glass 13** · 2026-12-12 · Published with the viewport, header and worker fixes. Release checks, worker probes, update feed and Pages installer verified.
- 2026-12-24 — Keep routine edits lightweight and record project work in one queue.
