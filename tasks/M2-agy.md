# Task M2 — AGY: composition (render), resampling kernel, export

Read first: `docs/apple-api-notes.md` (**Apple API facts — use these, do not search the web**),
`ED_RFP.md` (#18–20, #24–30, #35–36, #42, #44, N4, N7), `plan.md` §3.6–3.7, and
`Sources/StabCore/Contracts/` (read-only; note `CorrectionPlan`, `Similarity.ciTransform`, `ExportCodec`).

## Rules

- Only create or edit files under `Sources/StabCore/Render/`, `Sources/StabCore/Export/`, and
  `Tests/StabCoreTests/AGY/`. You may extend your own `Tests/StabCoreTests/AGY/SyntheticClip.swift`.
  Touch nothing else. Do not run git.
- Swift 5 language mode, macOS 15 deployment target, no third-party packages, no network code.
- Native first (`plan.md` §2). No CI until M3: mark every API you are not sure about with `// VERIFY:`.

## 1. `Sources/StabCore/Render/Resampler.swift` (#18, #19)

```swift
public enum Resampler {
    /// Returns `image` transformed by `transform` (Core Image pixel space, origin bottom-left), cropped to
    /// `outputExtent`, sampled with `mode`. GPU only (Core Image), never via CPU bitmaps.
    public static func apply(_ image: CIImage, transform: CGAffineTransform, outputExtent: CGRect,
                             mode: Resampling) -> CIImage
}
```

- `.bilinear`: `image.samplingLinear().transformed(by:)`.
- `.bicubic` (Catmull-Rom, 4×4 taps) and `.lanczos` (Lanczos-3, 6×6 taps): one general `CIKernel` each,
  written in the Core Image Metal language as a Swift string and loaded once with
  `CIKernel.kernels(withMetalString:)` (see notes §3: NOT `CIKernel(source:)`, NOT `.ci.metal` files).
  The kernel receives the source sampler and the inverse transform (as a float3x3 or 6 floats) and, for each
  destination coordinate, maps it back to source pixel coordinates and samples the neighbourhood with
  `src.sample(src.transform(p))`. Supply an ROI callback that expands by the tap radius.
- If kernel compilation fails, log once and fall back to bilinear (never crash).

## 2. `Sources/StabCore/Render/StabilizationComposition.swift` (#20, #29, #31, #35, #27–28)

```swift
public enum StabilizationComposition {
    /// times[i] = FrameMotion.time of frame i (seconds), plan.transforms[i] applies to that frame.
    public static func make(asset: AVAsset, probe: ProbeResult, times: [Double], plan: CorrectionPlan,
                            resampling: Resampling) async throws -> AVVideoComposition
}
```

- Build with `AVVideoComposition.videoComposition(with:applyingCIFiltersWithHandler:)` (async; the
  synchronous init is deprecated on macOS 15). In the handler: frame index = the last `times[i]` ≤
  compositionTime + half a frame (binary search); `Resampler.apply(request.sourceImage,
  transform: plan.transforms[i].ciTransform(size: probe.displaySize), outputExtent: CGRect(origin: .zero,
  size: probe.displaySize), mode:)`; `request.finish(with:context:)`. If the index is out of range, pass
  the source image through unchanged.
- `sourceImage` is already upright (display orientation): the composition's `renderSize` respects
  `preferredTransform` (notes §2).
- VFR: make a mutable copy and set `sourceTrackIDForFrameTiming` to the video track ID (notes §2).
- Color: set `colorPrimaries`, `colorTransferFunction`, `colorYCbCrMatrix` from `probe` when tagged; when
  untagged set BT.709 explicitly (`AVVideoColorPrimaries_ITU_R_709_2` etc.).
- Before/after preview simply uses no composition; nothing to build here for that.

## 3. `Sources/StabCore/Export/Exporter.swift` (#24–30, #36, #42, #44, N4, N7)

```swift
public enum Exporter {
    /// "<name>_stabilized.<ext>" next to the source; if taken, "<name>_stabilized 2.<ext>", " 3", …
    /// (never an existing file). ext = "mov" for ProRes, else the source extension if mov/mp4/m4v, else "mov".
    public static func defaultDestination(for source: URL, codec: ExportCodec) -> URL

    /// Throws StabilizeError.rejected BEFORE reading anything when: destination exists or equals the source;
    /// probe.isHDR && !codec.carriesHDR ("HDR source cannot be exported as H.264 without converting to SDR;
    /// choose HEVC or ProRes"); probe.bitsPerComponent > 8 && codec == .h264 (same idea, 10-bit).
    public static func export(source: URL, probe: ProbeResult, composition: AVVideoComposition,
                              codec: ExportCodec, to destination: URL,
                              progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws
}
```

- One `AVAssetReader`: `AVAssetReaderVideoCompositionOutput` (the composition; pixel format 10-bit
  `kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange` when the source is 10-bit, else 8-bit 420v) plus one
  `AVAssetReaderTrackOutput(outputSettings: nil)` per audio track.
- One `AVAssetWriter` writing to a hidden temporary file in the destination folder
  (".<name>.partial.<ext>"). Video input settings from `AVOutputSettingsAssistant` for the codec
  (`sourceVideoFormat` = source format description; pick presets via `availableOutputSettingsPresets()`
  rather than hard-coding unsure names) with the source color properties copied into
  `AVVideoColorPropertiesKey`. Audio inputs: `outputSettings: nil` + `sourceFormatHint:` (passthrough,
  notes §2). Video input `transform` = identity (frames are already upright).
- `writer.metadata` = source metadata, set before `startWriting()` (#36).
- Drive all inputs with `requestMediaDataWhenReady(on:)` on one serial queue; finish each input when
  its output is exhausted; propagate reader/writer errors (`StabilizeError.failed` with the reason).
- Cancellation or any error: `cancelWriting()`, delete the partial file, rethrow (`.cancelled` for
  cancellation). On success `finishWriting`, then move the partial file to `destination`
  (FileManager.moveItem). Never leave a file that looks finished (#44).
- Streaming only; memory must not grow with clip length (N7).

## 4. Tests (`Tests/StabCoreTests/AGY/`)

Use your SyntheticClip helper (extend it: optional VFR timing — explicit per-frame PTS list).

- Identity plan export (all transforms identity, crop 0) of a clip with AAC audio: output exists, has the same
  number of video frames, the same audio track count, audio sample PTS/duration equal to the source,
  and video duration within one frame.
- VFR clip (irregular PTS list): output video PTS equal the source PTS (tolerance 1 ms) — proves
  `sourceTrackIDForFrameTiming` works.
- Portrait clip (90° preferredTransform): output natural size equals the source display size, output
  transform is identity.
- Stabilization works: a clip with known per-frame jitter, plan from
  `TrajectoryPlanner.plan(frames:cuts:frameRate:aspectRatio:settings:)` in Lock mode (this is the M2
  signature Codex is adding in parallel; your tree still has the M1 one without `aspectRatio:` — call the
  NEW one) → analyse the output with `Analyzer.analyze` → mean |motion| is much smaller than the input's.
- Refusals: HDR probe (construct a `ProbeResult` with `isHDR: true`) + `.h264` throws `.rejected` and no
  file is created; existing destination throws `.rejected`.
- Cancellation mid-export throws `.cancelled` and leaves neither the partial nor the destination file.
- `defaultDestination` never returns an existing path.
- Bicubic and Lanczos kernels compile (`CIKernel.kernels(withMetalString:)` returns a kernel) and
  rendering a small image does not crash; resampling a pure translation by an integer pixel offset
  reproduces the source pixels within 1/255 for all three modes.

End with files written and every `// VERIFY:` item.
