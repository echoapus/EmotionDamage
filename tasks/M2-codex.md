# Task M2 — Codex: crop solver, clamping, diagnostics report

Read first: `ED_RFP.md` (#14–17, #43, N5), `plan.md` §3.5, `Sources/StabCore/Contracts/` (read-only),
and your own M1 code in `Sources/StabCore/Trajectory/TrajectoryPlanner.swift`.

## Rules

- Only create or edit files under `Sources/StabCore/Trajectory/`, `Sources/StabCore/Report/`, and
  `Tests/StabCoreTests/Codex/`. Touch nothing else. Do not run git.
- Swift 5 language mode, macOS 15, no third-party packages. No CI until M3: be exact about API names and
  types (e.g. Darwin constants are Int32, `NSError.code` is Int).
- Tests use swift-testing.

## 1. Required crop and clamping in `TrajectoryPlanner` (RFP #14–17)

Change the signature (the CLI will be updated by the architect):

```swift
public static func plan(frames: [FrameMotion], cuts: [Int], frameRate: Double,
                        aspectRatio: Double,   // display width / height, e.g. 16/9 or 9/16
                        settings: StabilizationSettings) -> CorrectionPlan
```

In normalized display coordinates the frame is the rectangle |x| ≤ aspectRatio/2, |y| ≤ 1/2.
For a frame with correction `K_i` (before zoom) and zoom `z = 1/(1 − c/100)`, the output transform is
`T_i = zoom ∘ K_i`. The output frame is borderless iff the 4 output corners `(±aspectRatio/2, ±1/2)`,
mapped back by `T_i.inverse`, all lie inside the source rectangle (use a tiny tolerance, 1e-9).

1. `requiredCropPercent` = the smallest c in [0, 20] for which every frame is borderless, found per frame
   by bisection on c (40 iterations is plenty), then the maximum over frames. If some frame needs more
   than 20%, report 20 for that frame's need and let clamping handle it.
2. With the chosen crop `settings.cropPercent` (clamped to 0…20): for every frame that is not borderless,
   reduce its correction toward identity: `K_i(α)` = parameters `(α·tx, α·ty, α·rotation, α·logScale)` of
   `K_i`; bisect the largest α in [0, 1] that is borderless (α = 0 is always borderless because zoom ≥ 1
   keeps the identity frame inside). Use that `K_i(α)` and add `i` to `clampedFrames` (sorted, unique).
   No black edges are ever produced (#17).
3. Keep everything from M1 (shots, smoothing, Lock, empty input, single frame).

## 2. `Sources/StabCore/Report/AnalysisReport.swift` (RFP #43, N5)

```swift
public enum AnalysisReport {
    /// Human-readable report: frame count, analysis size, failed-frame count with every failed frame
    /// number and its reason (group consecutive frames with the same reason as "frames 120–131: …"),
    /// effective cuts (marking manual additions/removals), required crop, chosen crop, effective
    /// resolution kept (100 − crop %, #15), and clamped frames (grouped as ranges).
    public static func text(sidecar: Sidecar, plan: CorrectionPlan, settings: StabilizationSettings) -> String
}
```

Never say just "failed": always the numbers from `failureReason`.

## 3. Tests (`Tests/StabCoreTests/Codex/`)

- Update existing planner tests to the new signature (aspectRatio 16/9).
- Required crop: a single-shot clip in Lock mode whose raw path translates by ±0.03 (frame heights) needs
  a crop of about 2·0.03/(1)… compute the expected value analytically for pure vertical translation
  (`|ty| ≤ (1 − 1/z)/2`) and assert within 0.05 percentage points.
- Rotation needs crop too: a constant 2° rotation correction requires a nonzero crop.
- Clamping: crop 0 with nonzero corrections → every non-identity frame clamped, and every output corner
  check passes for every frame; crop ≥ required → `clampedFrames` empty.
- Portrait (aspectRatio 9/16) gives a different required crop than landscape for the same motion.
- Report: contains each failed frame number and reason, groups consecutive frames, lists clamped
  frames and the resolution kept.

End with: files changed, anything unsure.
