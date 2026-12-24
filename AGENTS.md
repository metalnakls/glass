# Glass

Start with the [interface contracts](Docs/DESIGN-SYSTEM.md) for UI, Tune, layout, presentation and motion. For list or import recovery also read the [recovery plan](Docs/UI-RECOVERY-PLAN.md). A plan grants no permission to resume paused work.

Track tasks and ideas in [queue.md](queue.md). Use one short public-safe line per item and update it at milestones. Keep private plans local and preserve holds.

## Interface changes

- Identify the observed failure, state owner, callers and variants. Check current changes and relevant history for regressions. Reproduce uncertain causes before editing. An old commit alone cannot establish a safe rollback.
- Give shared components responsibility for styling, padding, hit targets and interruptible motion. Screens supply content, actions and named variants. Share parts across torrent and file rows where their structures differ.
- Preserve native SwiftUI and AppKit input, focus, accessibility and hybrid List ownership. Use native spacing first. Assign each inset to one owner. Use scoped metrics with units and rationale or approved Tune overrides. Preserve text-aligned separators, header behavior and filename case.
- Keep sticky release timing, scroll ownership, selection, row identity and import lifecycle intact in spacing fixes. Explain structural changes and focus on the interaction most at risk. Ask before changing established interactions. For ambiguous design choices give two or three options and a recommendation.
- Apply Tune to the shared owner immediately. Label units, default, range and effect. Migrate saved values when meanings change. Keep glass controls fully clickable, decorative effects transparent to input and motion responsive to Reduce Motion.
- For a shared behavior change, choose one representative caller or sibling variant with matching content, size, appearance, scroll position and Tune values. If a fix regresses another case, isolate that change, revise the diagnosis and repair it before proceeding.

## Tests and local installs

Skip checks for obvious low-risk edits. For substantive changes, choose one focused check. Recheck a specific failure after fixing it. Reserve `swift test --package-path . --disable-sandbox` for work that needs the full suite. Prefer isolated fixtures. Explain any disruptive test sequence and obtain permission before replacing or restarting the active app, changing background registrations or triggering repeated permission prompts. Never request Finder access.

For build and install work follow `app-build-install-scripts` and `macos-app-signing`. Run [Scripts/build-mac-app.sh](Scripts/build-mac-app.sh) with `debug` and elevated Keychain access. Local builds, including Release, sign the app and worker with the saved Apple Development identity in `.signing-identity`. Confirm the first selection. Use `GLASS_CODESIGN_IDENTITY` only for an approved override.

Verify `/Applications/Glass.app` after in-place installation. The installer restores the previous contents on failure. Preserve `.app-backups/Glass.app.backup` unless cleanup is explicitly approved through `cleanup-backups`.

## Delivery

Use Evenator when available for scoped local commits and queue entries. Choose the subject without prompting. Rename only on request before pushing. Never force-push or rewrite published history. A build reminder grants no push permission. Push only with explicit approval.

Follow [UPDATES](Docs/UPDATES.md) for releases. Local builds derive timestamps. Reserve one approved point version in `VERSION` per unreleased batch, keep it across fixes and resume, and restore an accidental second bump in a new commit. Both bundle versions use `GLASS_VERSION`. Major changes need approval. Use `GLASS_REQUESTED_RELEASE_VERSION` only for an exact user-specified version.

Only [Scripts/release.sh](Scripts/release.sh) publishes the app. Distribution uses ad-hoc signing and Sparkle EdDSA, without Developer ID or notarization. Preserve the signed local installation. Publish Tune separately without bumping the app.
