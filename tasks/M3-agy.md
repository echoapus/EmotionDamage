# Task M3 — AGY: the SwiftUI app

Read first: `docs/apple-api-notes.md` (**use these facts, do not search the web**), `ED_RFP.md` (#21–23,
#31–34, #40–44, N5), `plan.md` §3.9, `Sources/stab/main.swift` (the CLI does the same pipeline: copy its
order), and the public API in `Sources/StabCore/` (read-only for you).

## Rules

- Only create or edit files under `Sources/StabilizeApp/`. Touch nothing else. Do not run git.
- Swift 5 language mode, macOS 15, SwiftUI + AVKit + AppKit only where SwiftUI has no equivalent
  (`NSSavePanel`). No third-party packages, no network code.
- Mark every API you are not sure about with `// VERIFY:`.

## APIs you call (exact signatures)

- `Probe.probe(_:) async throws -> ProbeResult`, `Fingerprinter.fingerprint(_:) async throws -> Fingerprint`
- `SidecarStore.load(for:expecting:) -> Sidecar?`, `SidecarStore.save(_:for:) throws -> URL`
- `Analyzer.analyze(_:probe:longEdge:progress:) async throws -> AnalysisResult`
- `TrajectoryPlanner.plan(frames:cuts:frameRate:aspectRatio:settings:) -> CorrectionPlan`
- `AnalysisReport.text(sidecar:plan:settings:) -> String`
- `StabilizationComposition.make(asset:probe:times:plan:resampling:) async throws -> AVVideoComposition`
- `Exporter.defaultDestination(for:codec:) -> URL`,
  `Exporter.export(source:probe:composition:codec:to:progress:) async throws`
- Written in parallel by Codex (call them exactly so):
  `CutEditor.markCut(at:in:)`, `CutEditor.removeCut(at:in:)` (both `inout Sidecar`),
  `CutEditor.frameIndex(nearest:in:) -> Int?`;
  `SettingsStore(defaults:)`, `.load() -> StabilizationSettings`, `.save(_:)`, `.loadCodec() -> ExportCodec`,
  `.saveCodec(_:)`.
- Errors are `StabilizeError` (`.rejected(String)`, `.failed(String)`, `.cancelled`); show
  `errorDescription` verbatim — never just "failed" (N5).

## Files

1. `AppModel.swift` — `@MainActor final class AppModel: ObservableObject`.
   - State: source URL, probe, sidecar, settings (loaded from `SettingsStore`, saved on every change),
     codec, plan, report text, phase (idle / analyzing(progress) / ready / exporting(progress)), error message.
   - `open(_ url:)`: probe → fingerprint → `SidecarStore.load`; if a valid sidecar exists go straight to
     ready without analysis (#34).
   - `analyze()`: runs `Analyzer.analyze` in a `Task` you keep, so `cancel()` cancels it; then builds the
     sidecar, saves it, plans.
   - Re-plan (cheap) whenever settings or cuts change; rebuild the preview composition after re-plan
     (debounce ~0.2 s so slider drags stay smooth).
   - Cut edits: `markCutAtCurrentTime()`, `removeCut(_ frame:)` via `CutEditor`, then save the sidecar (#23).
   - `export(to:)`: `Exporter.export` in a cancellable `Task`; progress; on success show the output path.
2. `ContentView.swift` — the ONLY controls (#32, #33: no timeline, no inspector, no library):
   - file area: drop target (`.dropDestination(for: URL.self)`) + "Open…" (`.fileImporter`, movie types);
   - Analyze button / `ProgressView` with Cancel;
   - `VideoPlayer` (AVKit) with a Before/After toggle: Before = player item without composition, After =
     the same item with `videoComposition` set (#31). Keep the playback time when toggling.
   - Shot boundaries (#23): a compact single row under the player listing each effective cut as a small
     button with its time (tap = seek; context menu "Remove cut") plus "Mark cut here". This is the
     visible marking; it is not a timeline.
   - Smoothing slider in seconds (`StabilizationSettings.smoothingRange`, label "1.0 s") and a
     Smooth/Lock segmented picker (#41);
   - Crop slider (`cropRange`, %) with the hint "needs N.N %" from `plan.requiredCropPercent`, and the
     number of clamped frames when > 0;
   - Export button → `NSSavePanel` (default name from `Exporter.defaultDestination`) with an accessory
     view holding the codec and resampling pickers; then progress with Cancel.
   - A disclosure "Details" showing `AnalysisReport.text` (selectable text) — failed frames with reasons (N5).
3. `StabilizeApp.swift` — replace the placeholder: one `WindowGroup` with `ContentView`, a reasonable
   minimum size, no other windows.

The app must build with `swift build` as an SPM executable (no Info.plist, no asset catalog).
End with files written and every `// VERIFY:` item.
