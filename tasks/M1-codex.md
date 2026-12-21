# Task M1 — Codex: sidecar store and trajectory smoothing

You are working in a Swift package for a macOS video stabilizer. Read first:
`ED_RFP.md` (requirements), `plan.md` (design; §3.3 sidecar, §3.4 smoothing), and
`Sources/StabCore/Contracts/` (shared types — **read-only, do not modify**).

## Rules

- Only create or edit files under `Sources/StabCore/Sidecar/`, `Sources/StabCore/Trajectory/`,
  and `Tests/StabCoreTests/Codex/`. Touch nothing else.
- Swift 5 language mode, macOS 15, no third-party packages, no network code.
- Prefer native APIs (Foundation `Codable`, `Data.write(options: .atomic)`, Accelerate `vDSP`).
  Do not reimplement what Foundation or Accelerate already provide.
- The code cannot be compiled on this machine. Be careful with exact API names and signatures;
  CI on macOS compiles it later. Use only APIs you are sure exist on macOS 15.
- Tests use swift-testing (`import Testing`, `@Test`, `#expect`), like
  `Tests/StabCoreTests/Contracts/SimilarityTests.swift`.
- Do not run git commands.

## 1. `Sources/StabCore/Sidecar/SidecarStore.swift` (RFP #5–8, #23, #34)

```swift
public enum SidecarStore {
    /// "<video name>.stabilize.json" next to the video.
    public static func sidecarURL(for video: URL) -> URL
    /// ~/Library/Application Support/Stabilize/<headHash>.json (used when the video's folder is not writable).
    public static func fallbackURL(for fingerprint: Fingerprint) -> URL
    /// Returns the sidecar only if it decodes, `formatVersion == Sidecar.currentFormatVersion`
    /// and its fingerprint equals `expected`. Looks next to the video first, then the fallback.
    /// Never throws: anything invalid means "re-analyse" (returns nil).
    public static func load(for video: URL, expecting expected: Fingerprint) -> Sidecar?
    /// Writes atomically (`Data.write(options: .atomic)`) next to the video; if that folder is
    /// not writable, writes to the fallback (creating its directory). Returns the URL written.
    @discardableResult
    public static func save(_ sidecar: Sidecar, for video: URL) throws -> URL
}
```

- JSON with `JSONEncoder` (`.prettyPrinted`, `.sortedKeys`). Never store smoothed data (#7).
- Manual cut edits are saved by calling `save` again with updated `cutsAdded`/`cutsRemoved`.

## 2. `Sources/StabCore/Trajectory/TrajectoryPlanner.swift` (RFP #10–13, #22, #41)

```swift
public enum TrajectoryPlanner {
    public static func plan(frames: [FrameMotion], cuts: [Int], frameRate: Double,
                            settings: StabilizationSettings) -> CorrectionPlan
}
```

Semantics (read the doc comments in `Contracts/Models.swift` and `Contracts/Similarity.swift`):

1. Split frames into shots: a cut index `k` means frame `k` starts a new shot. Ignore cut indices
   `<= 0` or `>= frames.count`. Each shot is processed independently; nothing crosses a cut (#22).
2. Within a shot, the camera path is `C_0 = identity`, `C_i = frames[i].motion.composed(after: C_{i-1})`
   (the first frame of a shot uses identity, whatever its `motion` says).
3. Represent each `C_i` as 4 parameters `(tx, ty, rotation, logScale)`. Unwrap `rotation`
   so consecutive values never jump by more than π.
4. **Smooth mode:** Gaussian low-pass of each of the 4 parameter series, σ in frames =
   `settings.smoothingSeconds / 2 * frameRate` (clamp σ to at least 0.5 frame). Kernel radius = ceil(3σ),
   truncated to the shot. Pad the shot ends by reflection so the ends are not pulled toward zero.
   Use `vDSP.convolve` (Accelerate) for the convolution.
   **Lock mode:** each parameter becomes the shot's mean (a constant).
   Clamp `smoothingSeconds` into `StabilizationSettings.smoothingRange` first.
5. Correction `K_i = S_i.composed(after: C_i.inverse)` where `S_i` is the smoothed path.
6. Crop zoom: `z = 1 / (1 - cropPercent/100)` with `cropPercent` clamped into
   `StabilizationSettings.cropRange`. Output transform `T_i = Similarity(logScale: log(z)).composed(after: K_i)`.
7. Return `CorrectionPlan(transforms: T, requiredCropPercent: 0, clampedFrames: [])`.
   (Required-crop computation and clamping are milestone M2; leave a `// M2:` comment where they go.)
8. Empty input returns an empty plan. A shot of 1 frame gets identity correction.

## 3. Tests: `Tests/StabCoreTests/Codex/`

- Sidecar: save → load round trip in a temporary directory; mismatched fingerprint → nil;
  wrong `formatVersion` → nil; garbage file → nil; `effectiveCuts` survives the round trip.
- Planner, using synthetic `FrameMotion` arrays at 30 fps:
  - Constant pan (every motion = translation 0.002/frame) + sinusoidal 2 Hz jitter in `ty`:
    Smooth mode keeps the pan (residual output motion ≈ 0 drift relative to the pan, i.e. the
    corrected path still advances ~0.002/frame in `tx`) and reduces the 2 Hz jitter amplitude by
    at least 80% (measure on the shot interior, away from the ends).
  - Lock mode: corrected camera path `T_i ∘ C_i` (with crop 0) is constant within a shot.
  - Rotation and scale jitter are reduced too, not only translation (#12).
  - A cut at frame 50: frames before the cut are identical whether or not frames after it change.
  - Empty input and a single frame do not crash.
  - Crop 10% gives `transforms[i].logScale` offset by `log(1/0.9)` relative to crop 0.

## Done when

All three files compile in your head against the contracts, tests cover the points above, and
you list at the end: files created, any API you were unsure about, anything you skipped.
