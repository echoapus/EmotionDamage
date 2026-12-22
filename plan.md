# Stabilize-Only: Implementation Plan (v2, native-first)

Source: `ED_RFP.md` v1.1 (2026-12-21). Section numbers like §4.3 and item numbers like #17 refer to that document.

## 0. Guiding decisions

- **Native first.** Use a macOS framework wherever one does the job, and write custom code only where none exists. §8 lists every place custom code remains and why.
- **One core library, two thin front ends.** `StabCore` does all the work. The `stab` CLI and the SwiftUI app only call it, so every acceptance test can run headless.
- **One render path for preview and export.** An `AVVideoComposition` built with a Core Image handler applies the per-frame correction. `AVPlayer` uses it for preview, and `AVAssetReaderVideoCompositionOutput` uses it for export. Before/after is just "composition on or off".
- **Similarity model (tx, ty, rotation, scale)** fitted from Vision's homography. A full homography mode is a later option, only if A8 fails.
- **Streaming, sequential, offline.** One reader feeds one writer with backpressure, about 10 floats are kept per frame, there is no network code, and there are no third-party packages (N6–N8).

## 1. Architecture

```
StabCore/
  Probe/        AVURLAsset checks, codec allowlist, HDR/projection detection, fingerprint   (#37–39, #6, #28)
  Analysis/     decoder-scaled luma frames → Vision registration + feature print → per-frame record   (#1–4, #21)
  Sidecar/      Codable model, version, atomic write, user cut edits   (#5–8, #23)
  Trajectory/   per-shot accumulation, vDSP smoothing, Lock, crop solver   (#10–17, #22)
  Composition/  AVVideoComposition + Core Image handler (+ one bicubic/Lanczos CIKernel)   (#18–20, #31, #35)
  Export/       AVAssetReader (composition output + audio passthrough) → AVAssetWriter   (#24–30, #42–44)
  Report/       per-frame diagnostics as text   (#43, N5)
stab (CLI)      stab probe|analyze|render <file> [--smooth 1.0 --mode lock --crop 5 --codec hevc]
StabilizeApp    SwiftUI + AVKit
```

Build: a single Swift package with no `.xcodeproj` (`StabCore` library, plus `stab` and `StabilizeApp` executables). `swift-tools-version: 6.0` in Swift 5 language mode. **Deployment target macOS 26**: the base M5 ships with it, and it adds native projection (360°) metadata. CI runs on GitHub Actions `macos-26` if that runner is available, and falls back to `macos-15` with the projection check compiled out (needs confirming).

## 2. Native framework map

| Need | Native API | Replaces (v1 custom code) |
|---|---|---|
| Downscaled grayscale analysis frames (#2) | `AVAssetReaderTrackOutput` with `kCVPixelBufferWidthKey/HeightKey`, `420v`: the decoder scales, and the Y plane is the gray image | vImage/Metal downscale |
| Display orientation for analysis (#35) | `VNImageRequestHandler(cvPixelBuffer:orientation:)` with the orientation derived from `preferredTransform` | Manual rotation |
| Frame-to-frame motion (#3) | `PointTracker`: Lucas–Kanade grid + RANSAC similarity fit. Replaced `VNTrackHomographicImageRegistrationRequest`, which has no outlier rejection and invented rotation/zoom on real clips with foreground subjects and netting | Optical flow (`VNGenerateOpticalFlowRequest`): similar motion, about 10× slower |
| Confidence (#4) | Core Image: warp previous frame by H → `CIDifferenceBlendMode` → `CIAreaAverage` = residual | Inlier counting |
| Scene-cut score (#21) | `VNGenerateImageFeaturePrintRequest` + `computeDistance` between adjacent frames, plus the residual jump | Luma histogram χ² |
| Fingerprint hashes (#6) | CryptoKit `SHA256` | — |
| Sidecar persistence (#5, #8) | `Codable` + `JSONEncoder`, `Data.write(options: .atomic)` | Manual temp + rename |
| Smoothing (#10–12) | `L1Path`: L1-optimal camera path with the crop as a constraint. Replaced the Gaussian, which could only be cut back frame by frame when it left the crop | Accelerate `vDSP.convolve` with a Gaussian kernel |
| Transform math | `simd`, `CGAffineTransform`, `CGRect.contains` | Matrix helpers |
| Warp, crop, scale on GPU (#14, #18–19) | Core Image on Metal (`CIImage.transformed`, IOSurface-backed `CVPixelBuffer`) | Metal YUV kernels, `CVMetalTextureCache` plumbing |
| Preview + before/after (#20, #31) | `AVPlayer` + `AVPlayerItem.videoComposition`, AVKit `VideoPlayer` | `AVPlayerItemVideoOutput` + `MTKView` + display shader |
| Encoder settings (#26) | `AVOutputSettingsAssistant` (H.264 / HEVC / ProRes 422, given the source format) | Hand-built settings dictionaries |
| HDR detection (#28) | `AVMediaCharacteristic.containsHDRVideo`, format-description color extensions | Parsing transfer-function tags |
| 360° detection (#39) | Format description projection extension (macOS 26) | Parsing `st3d`/`sv3d` boxes |
| Audio passthrough (#25) | `AVAssetReaderTrackOutput(outputSettings: nil)` → `AVAssetWriterInput(outputSettings: nil, sourceFormatHint:)` | — |
| Metadata (#36) | `AVAssetWriter.metadata = try await asset.load(.metadata)` | — |
| File in / out (#1, #24) | SwiftUI `.dropDestination(for: URL.self)`, `.fileImporter`, `NSSavePanel` | — |
| Settings (#41) | `@AppStorage` | — |
| Progress, cancel (#9, #42) | Swift `Task` cancellation + SwiftUI `ProgressView` | — |
| Logging | `os.Logger` | — |

## 3. Technical approach per area

### 3.1 Motion estimation (S1)

- Read the video at analysis size (long edge 960 by default, configurable) in `420v`, so the decoder does the scaling for free.
- (Superseded by `PointTracker`, see the table above.) Pass each buffer to one `VNTrackHomographicImageRegistrationRequest` together with its display orientation. The request returns H relative to the previous frame.
- Reduce H to a similarity transform: map a 3×3 grid of points through H, then do a closed-form least-squares similarity fit (Umeyama, about 20 lines of `simd`). This is the only custom math in analysis.
- Confidence = the Core Image residual after warping. Frames above a threshold are marked `failed`: the last valid transform is carried forward and the reason is recorded, for example `frame 1247: residual 0.31 (max 0.12)` (#43, N5).
- RFP §9 verification: unit tests generate synthetic frames with Core Image (shift, rotate and scale by known amounts) and assert sign and magnitude. These tests are written first.
- **Trade-off:** registration is a global fit with no outlier rejection, so A5 (a moving subject) is the weak case. Fallback if A5 fails: `VNGenerateOpticalFlowRequest` with a robust fit. That is custom code, so it is only built if needed.

### 3.2 Scene cuts (S7, #21–23)

- Cut score = feature-print distance between adjacent frames, combined with a jump in the residual. Tune for 100% recall on A6.
- Shots are the ranges between cuts. Each shot is smoothed on its own (#22).
- The sidecar stores `cutsAdded` / `cutsRemoved` separately from `detectedCuts`, and rewrites them atomically when the user edits (#23).

### 3.3 Sidecar (S2, #5–8)

- `<video>.stabilize.json` next to the source. If that folder is not writable, it goes to Application Support.
- Fields: `formatVersion`, `fingerprint {size, mtime, headHash, tailHash}`, `analysisSize`, `frames[]` (raw values only, #7), `detectedCuts`, `cutsAdded`, `cutsRemoved`.
- `headHash`/`tailHash`: SHA256 of the compressed sample data in the first and last 3 seconds, read with a passthrough reader.
- Write with `Data.write(options: .atomic)`. If the version or fingerprint does not match, analysis runs again.

### 3.4 Smoothing (S3, #10–13, #41)

- For each shot, accumulate the motion into a trajectory `(x, y, θ unwrapped, log s)`.
- **Smooth mode:** `L1Path` minimizes absolute velocity, acceleration and jerk plus the distance to the raw path, inside the chosen crop. Back-and-forth movement shorter than 4 × seconds is removed; longer pans are followed. Seconds are converted to frames using the nominal frame rate.
- **Lock mode:** the target is the mean of the shot.
- Correction = smoothed ∘ raw⁻¹, stored as a `CGAffineTransform` per frame. Recomputing is sub-millisecond, and a slider change just installs a new composition (#10, N2).

### 3.5 Crop solver (#14–17)

Nothing native does this, so it stays custom (about 40 lines):
- Crop c% = a centered window scaled by 1/(1−c). The resolution loss is stated in the UI and the docs (#15).
- Required crop = the maximum over the clip of the smallest crop for which the 4 corners of the window, mapped through the inverse correction, stay inside the source (`CGRect.contains`).
- Smooth plans inside the chosen crop, so it reports the crop it *uses*. In Lock, if the user's crop is below that, clamp the correction on those frames (bisect a blend toward identity), list the clamped frames, and offer "Use required crop" (#17).

### 3.6 Composition: render, preview, export share it (S4, #18–20, #31, #35)

- `try await AVVideoComposition.videoComposition(with:applyingCIFiltersWithHandler:)` (the synchronous `init(asset:applyingCIFiltersWithHandler:)` is deprecated in macOS 15). The handler gets the upright source image and its time, looks up the correction, applies the crop scale, and returns the result. Orientation is handled by AVFoundation, and the output is upright with identity transform. That matches the source's display orientation (A11). The pixel layout differs from the source; see §7.
- **Resampling (#18):** Core Image's built-in `transformed(by:)` is bilinear. For bicubic (default) and Lanczos, one custom general `CIKernel` (a `CIWarpKernel` would still sample bilinearly) samples a 4×4 or 6×6 neighbourhood. It is loaded at runtime with `CIKernel.kernels(withMetalString:)` (macOS 12+), because SwiftPM cannot pass the `-fcikernel` build flags `.ci.metal` files need (`docs/apple-api-notes.md` §3). This is the only custom GPU code.
- Everything runs on Metal through Core Image, with IOSurface-backed buffers, so frames are never copied to the CPU (#19).
- Color: set `colorPrimaries`, `colorTransferFunction` and `colorYCbCrMatrix` on the composition from the source. Core Image converts YUV↔RGB with that single convention in a half-float working space (#27). HDR (HLG/PQ) goes through Core Image's extended-range path (#28); see §7.
- Preview: `AVPlayer` with the composition and `VideoPlayer` in SwiftUI. Before/after sets `videoComposition = nil` (#31). Preview runs at full resolution; if N2 is missed, use a lower `renderSize` in preview only (#20).

### 3.7 Export (S5, #24–30, #42–44)

- Video: `AVAssetReaderVideoCompositionOutput` (the same composition) → `AVAssetWriterInput` with settings from `AVOutputSettingsAssistant` for H.264, HEVC or ProRes 422 (#26).
- Audio: passthrough for every track. If there is no audio, or a track cannot be passed through, say so before export (#25).
- Timing: by default a video composition renders at its fixed `frameDuration`, which would turn VFR into constant frame rate and break A10. Set `sourceTrackIDForFrameTiming` to the source video track so output frames keep the source PTS (to verify in CI with a synthetic VFR clip). Accept 23.976–120 fps and refuse anything else at probe (#29, #30).
- HDR rule: an HLG/PQ source can only go to HEVC Main10 or ProRes. H.264 is refused with a message, never converted to SDR silently (A12).
- Metadata copied from the source; keys the writer rejects are listed (#36).
- Write to `.<name>.partial.mov`, then `FileManager.moveItem` after `finishWriting`. Delete it on cancel or failure. Collision → add ` 2`, ` 3`, never overwrite (#24, #42, #44).

### 3.8 Probe (#37–39)

Runs on drop: the asset must be readable with a video codec in the allowlist (avc1, hvc1/hev1, ProRes family). HDR comes from `containsHDRVideo` and the color extensions. 360° comes from the projection extension. Fisheye can only be detected from metadata, which is a documented limitation. Unsupported files are rejected with the reason (A13).

### 3.9 UI (S6, #32–34)

One window: drop zone → Analyze (`ProgressView` + Cancel) → `VideoPlayer` with a before/after toggle and cut markers (remove / mark here) → Smoothing slider (seconds), Smooth/Lock picker, Crop slider with the required-crop hint → Export (`NSSavePanel` with codec and resampling pickers). No timeline (#33).

## 4. Milestones

| Stage | Work | Exit check (CI unless noted) |
|---|---|---|
| **M1** | Synthetic test-clip generator (Core Image + AVAssetWriter, including a clip with a rotation tag); probe; analysis; sidecar; smoothing; CLI `analyze` | Known shift/rotation/scale recovered with the correct sign; sidecar reused on second run |
| **M2** | Composition + bicubic kernel; crop solver; export with audio passthrough; CLI `render` | Synthetic clip stabilized; audio PTS identical; portrait clip exports upright |
| **M3** | SwiftUI + AVKit preview; cut detection + manual edits; HDR/10-bit rules; metadata; rejection paths; Lanczos | A6, A11, A12, A13 behaviour on synthetic or supplied clips |
| **M4** | A1–A13 on real footage, N1–N3 on base M5 (on your Mac), tuning, docs | §6 report complete |

## 5. Tests

- **Unit (swift-testing):** similarity fit from a known H; synthetic registration sign/magnitude; sidecar round trip and invalidation; smoothing keeps a pan and removes 2 Hz noise; Lock is flat; no smoothing across cuts; crop solver and clamping; collision naming.
- **Integration (CI, synthetic clips):** export keeps the audio PTS and duration; portrait output is upright; an HDR-tagged clip exported to H.264 is refused.
- **Acceptance (M4, real machine):** A1–A13 comparison clips; N1–N3 measurements.

## 6. Risks

| Risk | Mitigation |
|---|---|
| Global registration pulled by moving subjects (A5) | Fallback to optical flow + robust fit, only if A5 fails |
| `VNTrackHomographicImageRegistrationRequest` behaviour on low-texture or noisy frames (A7) | The residual flags failure; carry forward; report frame numbers |
| Core Image HDR path alters HLG/PQ values | Integration test compares the output's color extensions with the source's; refuse HDR if it can't hold (#28 allows refusal) |
| Bilinear softness if the custom kernel is skipped | The kernel is in M2 scope, not optional |
| Rolling shutter (A4), wide-angle edges (A8) | Documented limits of a similarity model |
| Composition re-times VFR to constant rate (A10, mandatory) | `sourceTrackIDForFrameTiming`; CI test compares every output PTS with the source |
| Core Image color shift (wrong gamma/matrix on untagged or 10-bit input) | CI identity test: correction = identity, output vs input max difference ≤ 1 code value for 8-bit and 10-bit SDR clips; untagged sources treated as BT.709 explicitly |
| `macos-26` runner not available | Build on `macos-15`, guard the projection check with `#available` |

## 7. Deviations from the RFP text (need requester sign-off)

1. **§3 Render: "Metal, using `CVMetalTextureCache`".** Rendering uses Core Image, which runs on Metal over IOSurface-backed buffers. It meets #19 (GPU-only, zero-copy) but does not call `CVMetalTextureCache` directly.
2. **#27 color.** Core Image converts YUV to RGB internally, in a half-float working space with one convention taken from the source tags. That is not the "never convert" approach of v1, but it is consistent and has no 10-bit quantization loss.
3. **#35 orientation.** The output is written upright, with identity transform, instead of keeping the source's rotation tag. It displays the same way (A11). The stored pixel layout differs.

## 8. Custom code that remains, and why

| Code | Why no native API covers it | Size |
|---|---|---|
| Homography → similarity fit | Vision has no similarity registration | ~20 lines |
| Trajectory accumulation, Lock, shot splitting | Domain logic | ~60 lines |
| Crop solver + clamping | Domain logic | ~40 lines |
| Bicubic / Lanczos `CIKernel` | Core Image's affine sampling is bilinear only | ~30 lines |
| Probe allowlist and rules | Domain rules | ~50 lines |

## 9. Deliverables (§7)

1. App plus `stab` CLI, built with `swift build`.
2. `README.md` (supported inputs, dropped metadata, resolution loss, limits, the deviations in §7), `ARCHITECTURE.md`.
3. `acceptance/REPORT.md` for A1–A13 and N1–N3.
4. `SIDECAR.md`: schema, version policy, fingerprint method.

## 10. Open questions for the requester

- Are the three deviations in §7 acceptable?
- Sidecar location: next to the source (current plan), or always in Application Support?
- Crop too small: is clamping by default (current plan) acceptable, or should the crop rise automatically?
- Will test footage A1–A13 arrive before M4?
