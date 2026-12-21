# Stabilize-Only: Implementation Plan

Source: `ED_RFP.md` v1.1 (2026-12-21). Section numbers like §4.3 and item numbers like #17 refer to that document.

## 0. Guiding decisions

- **One core library, two thin front ends.** `StabCore` (Swift package) does all the work. The `stab` CLI (M1) and the SwiftUI app (M2) only call it, so every acceptance test can be run headless and repeated.
- **Warp in YUV, never in RGB.** The Metal kernel resamples the Y plane and the CbCr plane separately, in the source's own pixel format (8-bit `420v` or 10-bit `x420`). No color conversion happens anywhere in the export path, so #27 (one consistent BT.709 convention, no conversion loss) and #28 (HDR metadata passthrough) hold by construction. RGB conversion happens only for the on-screen preview.
- **Similarity model only (tx, ty, rotation, scale).** Homography is a stretch goal and will not be built unless A8 fails.
- **Sequential and streaming everywhere.** One reader feeds one writer with backpressure. Nothing is held per frame except about 10 floats (N6, N7).
- **No network code at all.** No URLSession and no third-party packages. The app sandbox's network entitlement stays off (N8).

## 1. Architecture

```
StabCore/
  Probe/        file validation, format and HDR/360 detection, fingerprint   (#37–39, #6, #28)
  Analysis/     reader → downscale → Vision → similarity + confidence + cut score   (#1–4, #21)
  Sidecar/      Codable model, versioning, atomic write, user cut edits   (#5–8, #23)
  Trajectory/   per-shot accumulation, Smooth/Lock filters, crop solver   (#10–17, #22)
  Render/       Metal YUV warp kernels (bilinear/bicubic/Lanczos), CVMetalTextureCache   (#18–20)
  Export/       reader/writer pipeline, audio passthrough, metadata, temp+rename   (#24–30, #42–44)
  Report/       per-frame diagnostics → human-readable report   (#43, N5)
stab (CLI)      stab analyze|render|probe <file> [--smooth 1.0 --mode lock --crop 5 --codec hevc]
StabilizeApp    SwiftUI: drop zone, Analyze, 3 sliders, mode switch, before/after, Export
```

Build: a single Swift package, no `.xcodeproj` (`StabCore` library, `stab` and `StabilizeApp` executables). `swift-tools-version: 6.0` with Swift 5 language mode. CI runs on GitHub Actions `macos-15`. Requires macOS 15+ on Apple Silicon.

## 2. Technical approach per area

### 2.1 Motion estimation (S1). **Day-1 spike, decision gate**

Vision has no similarity or affine registration request. `VNTranslationalImageRegistrationRequest` gives translation only. `VNHomographicImageRegistrationRequest` gives a 3×3 homography and **no confidence value**. That resolves the RFP §9 risk on paper, but it still has to be confirmed on test frames.

Two candidate paths, both using Vision (so no justification for custom tracking is needed):

| | A: Homographic registration | B: Optical flow + RANSAC |
|---|---|---|
| Motion | Project a 4×4 grid through H, then least-squares similarity fit | `VNGenerateOpticalFlowRequest` sampled on a ~32×18 grid, then RANSAC similarity fit |
| Confidence (#4) | Must be derived separately (photometric residual after warp) | Inlier count / ratio, as the RFP suggests |
| Moving subject (A5) | Global fit, so it may get pulled by the subject | RANSAC rejects the subject as outliers |
| Speed | Faster | Slower; needs measuring against N1 |

**Decision (revised): build B only**, because it covers #4, A5 and cut detection with one mechanism. Correctness is checked in CI on synthetic frames. Speed (N1) can only be measured on the real M5 in M4; if B misses N1 even at `.low` accuracy, fall back to A plus a residual-based confidence.

- Coordinate verification (§9 risk): unit tests render a synthetic textured frame with a known shift, rotation and scale, then assert that the recovered parameters have the right sign and size. This test is written before any other code uses the estimator.
- Input: `AVAssetReaderTrackOutput` → `vImage`/Metal downscale to a gray `OneComponent8` buffer, long edge 960 by default (configurable, #2). Frames are rotated into **display orientation** before Vision sees them (#35).
- Per frame stored: `t` (PTS seconds), `dx, dy, dθ, log s` (relative to the previous frame, in normalized display coordinates), `inliers`, `inlierRatio`, `histDiff`.
- Failed frame (inliers below threshold): carry the last valid transform forward, set `failed=true`, and record the reason (#43, N5), for example `frame 1247: 9 trackable points (min 40)`.

### 2.2 Scene cuts (S7, #21–23)

- Cut score = sharp drop in inlier ratio **and/or** a luma-histogram chi² difference between the two downscaled frames, which costs almost nothing. Both are computed during analysis. Tune for **100% recall** on A6 and accept false positives, because users can remove them.
- Shots = the frame ranges between cuts. Each shot gets its own trajectory and filter, and the kernel never reaches across a boundary (#22).
- User edits are stored in the sidecar as `cutsAdded: [frame]` and `cutsRemoved: [frame]`, kept separate from the detected cuts. Effective cuts = detected + added − removed. Saving an edit rewrites the sidecar atomically; analysis does not run again.

### 2.3 Sidecar (S2, #5–8; deliverable 4)

- JSON (Codable), `<video>.stabilize.json` next to the source. If the folder is not writable, it goes to `~/Library/Application Support/Stabilize/<fingerprint>.json`.
- Fields: `formatVersion`, `fingerprint {size, mtime, headHash, tailHash}`, `analysisWidth`, `orientation`, `frames[]` (raw values only, never smoothed, #7), `detectedCuts`, `cutsAdded`, `cutsRemoved`.
- `headHash`/`tailHash`: SHA-256 (CryptoKit) of the compressed video sample data in the first and last 3 seconds, read with a passthrough reader. This matches the wording of #6 and does not decode anything.
- Write to a `.tmp` file in the same folder, then `FileManager.replaceItemAt` (an atomic rename). If cancelled, delete the `.tmp` file (#8, #42).
- Load rule: a version or fingerprint mismatch makes the sidecar invalid, so analysis runs again. A valid sidecar goes straight to the adjust stage (#5, #34).
- Size check: 3 minutes at 60 fps is about 10.8k frames, roughly 1.5 MB of JSON. That is fine.

### 2.4 Smoothing (S3, #10–13, #41)

- For each shot, accumulate the relative transforms into an absolute trajectory `(x, y, θ unwrapped, log s)`. Rotation and scale are smoothed the same way as position (#12).
- **Smooth mode:** a Gaussian filter in **time**, not frame index. σ = smoothing seconds / 2, and the weights use real PTS, so VFR material is handled correctly (#41, A10). Shot ends are padded by reflection. A low-pass filter keeps slow pans by design (#13, A3). The unit test feeds a linear pan plus 2 Hz noise and asserts that the pan slope is kept and the noise is removed (A2, A3).
- **Lock mode:** the target is the trajectory mean for that shot, a constant (#11).
- Correction per frame = `smoothed ∘ raw⁻¹`, a similarity transform. Recomputing 10k frames takes under a millisecond, so a slider change only re-renders the current preview frame (#10, N2).

### 2.5 Crop solver (#14–17)

- Output size = source size (#15). Crop c% means the output samples a centered window scaled by `1/(1−c)`. Effective resolution loss is `c` linear and is stated in the UI and the docs.
- For each frame, test whether the 4 corners of the cropped output window, mapped through the inverse correction, stay inside the source frame. From that, compute **required crop = the maximum over the whole clip**, found by bisection per frame (#17).
- If the user's crop is below the required crop, **clamp** the correction on the frames that exceed it. Bisect a blend factor α∈[0,1] toward identity until the window fits, so no black edges are ever produced. The UI shows "Required crop 7.3%, 14 frames clamped: [list]" with a one-click "Use 7.3%" button. The export report lists the clamped frames.
- The crop is fixed for the whole clip (#16).

### 2.6 Render (S4, #18–20)

- Compute kernels, one dispatch per plane. The output pixel is mapped back to the source coordinate through `M_storage = R⁻¹ · M_display · R`, where R is the source's `preferredTransform`. Transforms are computed in display orientation, while pixels stay in stored orientation and the rotation tag is copied unchanged (#35, A11). The output never has its dimensions swapped.
- Filters: bilinear, Catmull-Rom bicubic (default), and Lanczos-3. Chroma uses the same matrix scaled for 4:2:0 subsampling (with chroma-siting offset).
- Zero copy: `CVMetalTextureCache` wraps both the reader's buffers and the writer's `CVPixelBufferPool` buffers. Frames never go through a CPU image (#19).
- Preview: an `AVPlayerItemVideoOutput` provides the frame at the scrub time, it is warped at half resolution (#20), then shown in an `MTKView` through a YUV→RGB display shader that uses the source matrix. The before/after toggle swaps in the identity transform (#31).

### 2.7 Export (S5, #24–30, #42–44)

- Destination: an `NSSavePanel` prefilled with `<name>_stabilized.<ext>`. If that name exists, add ` 2`, ` 3`, and so on, so nothing is overwritten (#24). The file is written to `.<name>.partial.mov` in the same folder and renamed only after `finishWriting` succeeds. On failure or cancel it is deleted (#42, #44, N4).
- Video: H.264, HEVC, or ProRes 422 through `AVAssetWriterInput` with VideoToolbox (#26). Output color properties are copied from the source format description: primaries, transfer function, YCbCr matrix, plus HDR metadata attachments (#28).
- **HDR rule:** an HLG or PQ source can be exported only to HEVC Main10 or ProRes. Choosing H.264 with an HDR source shows a refusal message rather than converting to SDR (A12). The same applies to 10-bit sources with H.264: refuse or warn rather than truncate to 8-bit silently.
- Audio: every audio track uses `AVAssetReaderTrackOutput(outputSettings: nil)` and `AVAssetWriterInput(outputSettings: nil, sourceFormatHint:)`, which is passthrough and keeps multichannel audio and multiple tracks (#25). Before export, the UI states either "no audio" or "track N cannot be passed through: <reason>".
- Timing: the original video PTS values are passed through unchanged, so VFR timing is kept by construction (#29, A10). Supported range is 23.976–120 fps; anything outside it is refused at probe (#30). Edit lists or a non-zero start time: offset everything the same way, or refuse with a message if that cannot be done.
- Metadata: `writer.metadata = asset.metadata` (common and QuickTime keys: date, location, model). Any key the writer rejects is listed in the report and the docs (#36).
- Backpressure: `requestMediaDataWhenReady` for each input on a single serial queue. Memory stays flat no matter how long the clip is (N3, N7).

### 2.8 Probe and rejection at selection (#37–39, #29)

Run on drop, before the Analyze button is enabled:
1. `AVURLAsset` must load and be `isReadable`, with a video track whose codec FourCC is in the allowlist (avc1, hvc1/hev1, apcn/apch/apcs/apco/ap4h). Anything else (`.mkv`, `.webm`, VP9, AV1 in an unsupported container) is rejected with the reason (A13).
2. 360°: spherical or projection metadata (`st3d`/`sv3d`, or the CoreMedia projection extension) means rejection. If an equirectangular 2:1 aspect ratio has no metadata, show a warning.
3. Fisheye: rejected only when metadata identifies it. Image-based fisheye detection is a documented limitation.
4. Report: resolution, fps (VFR flag), bit depth, HDR transfer function, audio tracks and whether each can be passed through, and rotation.

### 2.9 UI (S6, #32–34, #41)

A single window: drop zone or Open button → Analyze (with a progress bar and Cancel) → preview with a before/after toggle and a scrub bar (just a slider, not a timeline) with cut markers you can click to remove, plus a "mark cut here" button → Smoothing slider (seconds), Smooth/Lock picker, Crop slider (with the required-crop hint) → Export (codec picker inside the save sheet). Settings persist through `@AppStorage` (#41). Resampling is a small picker inside the export sheet so the main window keeps only the controls listed in #32.

## 3. Milestones

| Stage | Work | Exit check |
|---|---|---|
| **M1 (wk 1)** | Synthetic coordinate tests and a **synthetic portrait clip with a rotation tag** generated in CI (§9). Then: probe, analysis, sidecar, smoothing, wired into the CLI. | CI: synthetic shift/rotate/scale recovered with correct sign; rotation tag detected; sidecar reused on second run |
| **M2 (wk 2)** | SwiftUI shell, preview pipeline, sliders, mode switch, before/after, settings persistence, cancellation. | Slider → preview < 1 s on 1080p (N2) |
| **M3 (wk 3)** | Cut detection + manual edits in sidecar; crop solver + clamping report; diagnostics report; HDR/10-bit rules; metadata; 360/unsupported rejection; Lanczos. | A6, A11, A12, A13 pass on the CLI |
| **M4 (wk 4)** | Run A1–A13, measure N1–N3 on base M5 (Instruments memory trace over A9), tune thresholds and defaults, write docs and the sidecar spec, first-time-user test. | §6 report complete |

## 4. Tests

- **Unit (swift-testing):** synthetic-frame estimator sign and size; sidecar round trip; fingerprint mismatch → invalid; atomic write leaves no file on a simulated crash; smoothing keeps a pan and removes 2 Hz noise; Lock gives a flat trajectory; filter never crosses a cut; crop solver required crop and clamping; collision naming.
- **Acceptance:** a script runs `stab` over A1–A13 and produces side-by-side comparison clips plus a JSON report (timings, peak RSS, failed or clamped frames). Sample-accurate A/V sync check on A9 and A10: compare first and last audio and video PTS between source and output.
- **Performance:** N1 analysis fps, N2 slider-to-frame latency (signposts), N3/N7 peak memory over A9 (sampled RSS must stay flat).

## 5. Risks (beyond RFP §9) and mitigations

| Risk | Mitigation |
|---|---|
| Optical flow too slow for N1 | Use `.low` accuracy and a 640 px analysis option, or fall back to path A |
| No Vision confidence for path A | Photometric NCC residual after warp, computed on the GPU at analysis resolution |
| Clamping causes visible jumps | Smooth α over ±0.25 s, and push users toward "Use required crop" |
| Rolling shutter wobble (A4) and wide-angle edges (A8) | Cannot be fixed with a similarity model; accept with documented limits, homography mode is a later option |
| ProRes encode on base M5 | Check `AVAssetExportSession`/VT support at runtime and hide the option if it is missing |
| Edit lists / odd timebases | Refuse at probe with a specific message rather than guessing |

## 6. Deliverables mapping (§7)

1. App plus `stab` CLI, buildable with `swift build`.
2. `README.md` (build steps, supported inputs #37, dropped metadata #36, resolution loss #15, rolling shutter and other limits), `ARCHITECTURE.md`.
3. `acceptance/REPORT.md` with clips or file references for A1–A13 and N1–N3 data.
4. `SIDECAR.md`: schema, version policy, fingerprint method.

## 7. Open questions for the requester

- Sidecar location: next to the source (current plan), or always in Application Support?
- When the crop is too small: is clamping by default (the current plan) acceptable, or should the crop rise automatically?
- Will test footage A1–A13 arrive by week 3? A12 (HDR) and A8 (wide-angle) are the clips most likely to be missing.
