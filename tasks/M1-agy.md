# Task M1 — AGY: probe, fingerprint, motion analysis, synthetic test clips

You are working in a Swift package for a macOS video stabilizer. Read first:
`ED_RFP.md` (requirements), `plan.md` (design; §2 native API map, §3.1 analysis, §3.2 cuts,
§3.3 fingerprint, §3.8 probe), and `Sources/StabCore/Contracts/` (shared types —
**read-only, do not modify**).

## Rules

- Only create or edit files under `Sources/StabCore/Probe/`, `Sources/StabCore/Analysis/`,
  and `Tests/StabCoreTests/AGY/`. Touch nothing else.
- Swift 5 language mode, macOS 15 deployment target, no third-party packages, no network code.
- **Native first**: use AVFoundation, Vision, Core Image, CryptoKit as described in `plan.md` §2.
  Do not reimplement anything those frameworks provide. Use the modern async `load(...)` APIs.
- The code cannot be compiled on this machine. Be careful with exact API names and signatures;
  CI on macOS 15 (Xcode 16) compiles it later. Use only APIs you are sure exist on macOS 15.
- Tests use swift-testing (`import Testing`, `@Test`, `#expect`), like
  `Tests/StabCoreTests/Contracts/SimilarityTests.swift`. Tests must create their own media in a
  temporary directory; there are no video files in the repo.
- Do not run git commands.

## 1. `Sources/StabCore/Probe/Probe.swift` (RFP #28–30, #37–39)

```swift
public enum Probe {
    /// Throws `StabilizeError.rejected(reason)` for anything unsupported, with a clear reason.
    public static func probe(_ url: URL) async throws -> ProbeResult
}
```

- Must be readable by `AVURLAsset` and have exactly one video track (use the first if several).
- Video codec allowlist (FourCC from the format description media subtype): `avc1`, `hvc1`, `hev1`,
  ProRes (`apcn`, `apch`, `apcs`, `apco`, `ap4h`, `ap4x`). Anything else → rejected, naming the codec.
- Frame rate outside 23.976–120 (allow small tolerance, e.g. 23.9) → rejected.
- Display size = naturalSize transformed by preferredTransform, absolute values.
- `bitsPerComponent` from the format description (`kCMFormatDescriptionExtension_BitsPerComponent`
  when present, else infer 10 for HEVC Main10 / ProRes, else 8).
- `isHDR`: `asset.loadTracks(withMediaCharacteristic: .containsHDRVideo)` non-empty, or the
  transfer function is HLG / PQ.
- Color tags from the format description extensions (primaries, transfer function, YCbCr matrix).
- Audio tracks: codec FourCC, channel count, `canPassThrough = true` for any audio format
  AVAssetWriter can write in a QuickTime movie without re-encoding; otherwise false with a `note`.
- 360°/projection: on macOS 15 there is no projection API; leave a clearly named function
  `isSphericalOrFisheye(_:) -> Bool` returning false with a `// macOS 26:` comment.

## 2. `Sources/StabCore/Probe/Fingerprinter.swift` (RFP #6)

```swift
public enum Fingerprinter {
    public static func fingerprint(_ url: URL) async throws -> Fingerprint
}
```

- File size and modification time from `URL.resourceValues`.
- `headHash` / `tailHash`: CryptoKit `SHA256` over the compressed video sample data of the first
  and last 3 seconds, read with `AVAssetReaderTrackOutput(outputSettings: nil)` and
  `reader.timeRange`. Hex string. Clips shorter than 3 s hash the whole clip for both.

## 3. `Sources/StabCore/Analysis/Analyzer.swift` (RFP #1–4, #21, #35, #43, N5, N7)

```swift
public enum Analyzer {
    public static func analyze(_ url: URL, probe: ProbeResult, longEdge: Int = 960,
                               progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> AnalysisResult
}
```

- Read with `AVAssetReaderTrackOutput` asking the decoder for a downscaled buffer
  (`kCVPixelBufferWidthKey`/`HeightKey` sized so the long edge of the DISPLAY size is `longEdge`,
  pixel format `kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`). Streaming: never keep more than
  the previous frame (N7). Check `Task.isCancelled` each frame → throw `StabilizeError.cancelled`.
- Orientation (#35): pass the `CGImagePropertyOrientation` derived from `probe.preferredTransform`
  to Vision, and rotate Core Image frames the same way, so all measurements are in display orientation.
- Motion: one `VNTrackHomographicImageRegistrationRequest` performed with a `VNSequenceRequestHandler`
  on consecutive frames. Take the homography from `VNImageHomographicAlignmentObservation.warpTransform`.
  **Verify its direction and coordinate space** (pixel vs normalized, which frame it maps to which)
  with the synthetic test below, and write the conclusion in a comment.
- Convert the homography to the contract convention: map a 3×3 grid of points through it, convert both
  point sets to normalized display coordinates (origin centre, y up, 1 unit = frame height), then
  `SimilarityFit.fit(from: previousFramePoints, to: currentFramePoints)` (already in Contracts).
- Residual (confidence #4): warp the previous frame by the fitted motion with Core Image, difference
  against the current frame (`CIFilter` difference blend), average with `CIAreaAverage`, value in 0…1.
- Cut score: `VNGenerateImageFeaturePrintRequest` on each frame, `computeDistance` to the previous one.
  A frame is a detected cut when the distance is a strong outlier versus the recent median
  (e.g. > 3× median of the last 30 and above an absolute floor) OR registration fails with a large
  residual. Tune for recall: missing a hard cut is worse than a false positive (RFP §6, A6).
  After a cut, reset the tracking request (new instance) and record identity motion for that frame.
- Failure (#43): if registration throws or residual exceeds a threshold, `failed = true`, carry the
  previous motion forward, and set `failureReason` with numbers, e.g.
  `"frame 1247: residual 0.31 > 0.12"` or the Vision error text.
- `time` = source PTS seconds. `progress` gets 0…1 by time.

## 4. Tests and test support: `Tests/StabCoreTests/AGY/`

- `SyntheticClip.swift`: a helper that writes a short H.264 `.mov` to a temp URL with
  `AVAssetWriter` + `AVAssetWriterInputPixelBufferAdaptor`, rendering each frame with Core Image from
  a fixed high-texture image (e.g. `CIRandomGenerator` cropped, or a checkerboard plus noise),
  moved by a known per-frame `Similarity`. Options: size, fps, frame count, per-frame motion,
  optional `preferredTransform` (for a portrait/rotated clip), optional hard cut (switch to a
  different image at frame k), optional AAC or LPCM audio track (silence is fine).
- Tests:
  - Known translation, rotation and scale per frame are recovered with the **correct sign**
    and within tolerance (this is the RFP §9 coordinate risk; write it first).
  - A rotated clip (preferredTransform 90°) reports display size swapped and still recovers
    motion in display orientation.
  - A clip with a hard cut at frame k reports k in `detectedCuts`.
  - Fingerprint is stable across two calls and changes when the file changes.
  - Probe rejects a non-video file and accepts the synthetic clip; audio track info is reported.
- If Vision is unavailable on the CI machine, tests must fail with a clear message, not crash.

## Done when

All files compile in your head against the contracts and macOS 15 SDK, the tests above exist, and
you list at the end: files created, every API you were unsure about, and anything you skipped.
