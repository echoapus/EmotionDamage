# Video Stabilizer — Request for Proposal (RFP)

**Version**: 1.1
**Date**: 2026-12-21
**Project codename**: Stabilize-Only (working title)

---

## 1. Background and Objective

Existing editing applications (DaVinci Resolve, Premiere Pro, Final Cut Pro) are feature-heavy and carry a steep learning curve, while the only capability actually needed here is a single one: making shaky footage steady.

This project will deliver a **native macOS tool that does nothing but video stabilization**: no timeline, no project management, no grading or editing features.

**The core value proposition is workflow, not superior quality.** Stabilization quality should target parity with Resolve's Similarity/Perspective modes. Exceeding that is not required, but the operation flow must require roughly 90% fewer steps than established editors.

### 1.1 Source Material Premise

- Capture devices provide **no accessible gyroscope (IMU) telemetry**, so no sensor-driven approach is in scope (no Gyroflow/HyperSmooth-style data path).
- The only viable technical route is **pure image analysis**.

---

## 2. Scope

### 2.1 In Scope

| ID | Capability |
|---|---|
| S1 | Motion analysis of a single video file |
| S2 | Persistent, reusable analysis output (sidecar trajectory file) |
| S3 | Trajectory smoothing and stabilization transform computation, recomputable live as parameters change |
| S4 | Frame resampling (warp), cropping, and scaling render |
| S5 | Export of a single video file, preserving audio |
| S6 | Minimal graphical interface (file, button, sliders) |
| S7 | Handling of scene cuts so they are not misread as violent motion |

### 2.2 Out of Scope

The following are explicitly **not** in scope; proposals premised on expanding into them will not be considered:

- Custom codecs; system frameworks only
- Gyroscope data reading, synchronization, or IMU integration
- 3D scene reconstruction (SfM)
- Mesh / dense deformation models (mesh warp, subspace warp equivalents) — future option, not part of this delivery
- Lens distortion correction (fisheye / barrel) — not in this version
- 360° equirectangular footage and fisheye footage
- HDR output pipeline (see §4.5 item 28 for the metadata-passthrough requirement; tone mapping and HDR mastering are out of scope)
- Timeline, multi-track editing, transitions, grading, titles
- Batch processing, queue management, or concurrent multi-clip export
- Commercial distribution, multi-user support, cloud processing
- Windows / Linux / mobile support
- Project file management (reopening projects, media libraries, etc.)

---

## 3. Technical Constraints

| Item | Specification |
|---|---|
| OS | macOS only |
| Baseline hardware | Apple Silicon (base M5: 10-core CPU / 10-core GPU / 16-core Neural Engine, 16 GB unified memory minimum) |
| Implementation language | Swift (Python must not be the primary implementation) |
| Video I/O | AVFoundation / VideoToolbox (AVAssetReader / AVAssetWriter or equivalent) |
| Motion estimation | Vision framework as primary (`VNImageRegistrationRequest`, `VNGenerateOpticalFlowRequest`); custom feature tracking requires justification |
| Resampling and render | Metal, using `CVMetalTextureCache` for the zero-copy texture path |
| Interface | SwiftUI |
| Licensing | Avoid directly linking GPL code; any third-party component must be permissively licensed |
| Execution model | **Single task, sequential.** Concurrency is neither required nor scored |
| Network | The application must not connect to the network and must contain no telemetry |

---

## 4. Functional Requirements

### 4.1 Analysis Phase (S1, S2)

1. The user selects a single video file by drag-and-drop or file picker.
2. Analysis defaults to **half-resolution grayscale** input (e.g., long edge 960–1280 px) to reduce runtime; this scale should be configurable.
3. Estimate motion frame by frame and output per-frame 2D transform parameters. **The model must at minimum cover translation, rotation, and scale (similarity transform)**; perspective (homography) support is a bonus, not required.
4. Analysis output must include a **per-frame confidence metric** (e.g., usable inlier count or match score) for failure detection.
5. Analysis output **must** be persistable as a standalone sidecar file (JSON or binary, format at the implementer's discretion), separate from the video. When the same video is reopened and a valid sidecar exists, **it must not be re-analyzed**.
6. The sidecar must carry a **format version field** and a **source fingerprint** (file size, modification time, and hashes of the first and last few seconds). A mismatched version or fingerprint makes the sidecar invalid and triggers re-analysis.
7. The sidecar must store **raw per-frame transforms only** — never the smoothed result. Smoothing is recomputed on load from the raw data.
8. The sidecar must be written atomically (write to a temporary file, then rename), so an interrupted analysis never leaves a corrupt sidecar behind.
9. The interface may be disabled or show progress during analysis; the preview/apply stage is entered after analysis completes.

### 4.2 Smoothing and Apply Phase (S3)

10. The user can adjust a "smoothing amount" (radius or time constant). **The preview must update within 1 second of an adjustment** and must not trigger re-analysis.
11. Provide at least two modes covering the two common needs of this domain:
    - **Smooth mode**: low-pass / moving average, preserving slow intentional camera moves (pans, dolly).
    - **Lock mode**: tripod-equivalent, removing all camera motion (Resolve's Camera Lock equivalent).
12. Smoothing must not apply only to linear position parameters; rotation and scale parameters must be smoothed as well to avoid residual rotational shake.
13. Smoothing should tolerate camera intent to a basic degree: a slow single-direction pan must not be treated as shake and flattened out.

### 4.3 Crop and Render (S4)

14. After stabilization, exposed borders must be eliminated. The default behavior is **scale-up and crop**, with the crop amount adjustable.
15. **Output resolution is the source resolution by default.** Cropping is implemented by upsampling (scale-up sampling), and the resulting effective resolution loss must be documented. A custom output resolution option may be offered.
16. Fixed crop ratio is the recommended default (full-frame output with no dynamic black edges); dynamic cropping is a future option.
17. **Crop sizing must account for the largest displacement across the clip**, not just a fixed percentage: the required crop is computed so that the whole clip stays inside the frame. If shake in some frames exceeds the chosen crop, the implementation must either clamp the transform (allowing occasional exposed edges) or raise the crop automatically, and must report which frames exceeded the margin. Silently emitting black edges is not acceptable.
18. Resampling quality: support at least bilinear and bicubic (or Lanczos), with bicubic as the default.
19. Rendering must happen on Metal; frames must not be round-tripped back to CPU images (zero-copy path).
20. Preview rendering may run at reduced resolution (e.g., half resolution) for responsiveness; **only the final export must be full resolution**.

### 4.4 Scene Cut Handling (S7)

21. Scene cuts must be detected (simple methods acceptable: adjacent-frame feature match failure, histogram difference, sharp drop in inliers).
22. A single smoothed trajectory **must not** span a cut; each continuous shot must be computed independently.
23. Detection results must be visible in the interface (e.g., marked shot boundaries) and allow manual correction by the user (at least a quick manual mark or ignore). **Manual corrections must be saved back into the sidecar** and reused on reload.

### 4.5 Export (S5)

24. Export a new video file; never overwrite the source. Default naming appends `_stabilized` next to the source; the destination is confirmed before writing; name collisions must not overwrite an existing file.
25. Audio must be preserved intact and remain time-aligned with picture. **Audio is copied by stream passthrough (no re-encoding)**, including multichannel tracks and multiple audio tracks. If the file has no audio, or the audio encoding cannot be passed through, the application must say so explicitly.
26. Output formats must include at least: H.264 (compatibility), HEVC (efficiency), ProRes 422 (quality-oriented, where the hardware encoder supports it).
27. Support 10-bit sources; if the pipeline operates on YUV planes, it must not introduce unnecessary color-conversion loss. **BT.709 material must follow one consistent RGB↔YUV convention throughout.**
28. **HDR sources**: full HDR processing is out of scope for v1, but color metadata (transfer function, primaries, matrix, and the HDR flag) **must be passed through unchanged**. Silently converting HLG or PQ material to SDR is not acceptable; if a source cannot keep its characteristics through the pipeline, it must be refused with a clear message.
29. Support variable frame rate (VFR) and non-standard aspect ratio material; if timebase complexity cannot be handled, the interface must state this clearly.
30. Supported frame rates are stated explicitly: 23.976–120 fps.
31. Provide a before/after comparison preview prior to export (scrubbable or toggleable).

### 4.6 Interface (S6)

32. The main interface contains only: a file area, an analyze button/progress, a smoothing slider, a mode switch, a crop slider, and an export button.
33. A timeline, inspector panel trees, media library, or project windows **must not** appear.
34. After quitting and relaunching, if a sidecar exists, the tool must be able to continue adjusting and exporting without re-analyzing.

### 4.7 Orientation and Metadata

35. **Analysis and rendering must be performed in display orientation.** Portrait footage from phones is stored landscape with a rotation tag; the rotation must be applied before analysis and preserved on export, so the output carries the same orientation as the source.
36. Non-orientation metadata (creation date, location, camera model, and similar) should be preserved by default. If any are intentionally dropped, the documentation must list them.

### 4.8 Input Formats and Unsupported Material

37. Supported inputs must be listed explicitly in the documentation: the container and codec combinations AVFoundation can read (e.g., `.mov`, `.mp4`, `.m4v`, AVCHD), including 8-bit and 10-bit H.264/HEVC and ProRes.
38. Unsupported material (e.g., `.mkv`, `.webm`) must be **rejected at file selection with a clear explanation** — never a mid-analysis failure, and never a half-written output.
39. 360° equirectangular and fisheye footage are out of scope and must be identified and rejected with a clear message rather than stabilized incorrectly.

### 4.9 Defaults and Parameter Ranges

40. Defaults and ranges (tunable during M1–M2, but they must be defined and documented):

| Parameter | Default | Range |
|---|---|---|
| Smoothing | 1.0 s | 0.1–3.0 s |
| Crop | 5% | 0–20% |
| Mode | Smooth | Smooth / Lock |
| Resampling | bicubic | bilinear / bicubic / Lanczos |

41. Slider units are expressed in **seconds** for smoothing (not raw frame counts), so the meaning does not change with frame rate. The last-used settings are restored on relaunch.

### 4.10 Error Handling, Cancellation, and Fallback

42. Analysis and export must both be cancellable; cancelling leaves no partial sidecar or partial output file.
43. When analysis fails on an individual frame, the last valid transform is carried forward and the failure is counted. The affected frame numbers must be listed in the report (this satisfies N5).
44. Export must write to a temporary file and rename to the final name on completion; a failure or crash must never leave a file that looks like a finished export.

---

## 5. Non-Functional Requirements

| ID | Requirement |
|---|---|
| N1 | Analysis time: for 1080p footage, throughput no slower than 0.5× real time (target near or faster than 1× real time at the half-resolution setting) |
| N2 | Preview latency: the picture updates within 1 second of a slider adjustment (1080p material) |
| N3 | Memory: peak memory during 4K processing must not exceed 8 GB (safe headroom on a 16 GB machine) |
| N4 | Robustness: a crash must never corrupt the source file; exports write to a temporary file and rename on completion |
| N5 | Diagnosability: when analysis fails or quality is poor, the cause must be quantified (e.g., "insufficient trackable features at frame 1247"), not merely reported as "failed" |
| N6 | Multithreaded optimization and concurrent multi-clip processing are neither required nor scored |
| N7 | Streaming: analysis and export process frames in a streaming fashion. **Memory usage must not grow with clip length**; the sidecar holds only per-frame parameters |
| N8 | Offline: no network access, no telemetry, no update checking |

---

## 6. Acceptance Criteria

The following is the mandatory acceptance test set. Each item must be delivered as a before/after comparison clip plus a brief written note.

| ID | Footage type | Acceptance focus |
|---|---|---|
| A1 | Handheld standing shot, light shake | Residual shake not noticeable, no black edges, no distortion |
| A2 | Handheld walking shot | Walking-frequency (about 1.5–2 Hz) random sway removed; forward travel preserved |
| A3 | Slow single-direction pan | The intended pan direction must not be misread as shake and eliminated |
| A4 | Fast pan / whip | Edge rolling-shutter skew must not be amplified; no "bending" artifacts |
| A5 | Foreground person crossing / moving subject | Must not cause background warping or stretching |
| A6 | Clip containing 2+ hard cuts | Cuts must not be treated as violent motion that distorts the whole clip |
| A7 | Low light, high noise | Graceful degradation allowed (residual shake acceptable); must not collapse entirely |
| A8 | Wide-angle lens with strong edge motion | Edges must not exhibit severe stretching; deformation within acceptable limits |
| A9 | Long clip with audio (> 3 minutes) | Audio sync correct, no truncation, no drift; memory does not grow with length (N7) |
| A10 | Variable frame rate (phone recording) | Timebase correct, no A/V offset |
| A11 | Portrait footage from a phone (rotation tag) | Output orientation matches source; no sideways picture |
| A12 | HDR (HLG or PQ) source | Must either pass through with color metadata intact or be refused with a clear message — never silently converted to SDR |
| A13 | Unsupported file (.mkv) and 360° footage | Rejected at selection with a clear explanation |

**Pass thresholds**: A1, A2, A6, A9, A10, A11 are mandatory passes; A12 and A13 require the stated behavior (pass through or refuse) but not full HDR processing; A3–A5, A7, A8 may be accepted with limitations documented explicitly.

**Scene cut accuracy**: hard cuts in A6 must be detected with 100% recall. False positives (a camera move treated as a cut) must be removable through the manual correction in item 23.

### 6.2 Performance Acceptance

- Measure N1–N3 on the baseline machine (base M5, 16 GB) and attach the data.
- Memory (N3, N7) is measured across the full duration of A9, confirming it does not grow with clip length.

### 6.3 Interface Acceptance

- From launching the app to a completed export, no other application needs to be opened; the flow must be completable without consulting documentation (verifiable via a first-time user test).

### 6.4 Test Material

- Acceptance footage A1–A13 is supplied by the requester. If any clip must be filmed, that effort is estimated and included in the proposal.

---

## 7. Deliverables

1. macOS application (executable; source cleaned up and buildable by the requester)
2. Source code and documentation (build instructions, architecture notes, known limitations)
3. Acceptance test report (comparison clips or file references for every §6 scenario)
4. A short specification of the sidecar trajectory file format, including the version field and fingerprint scheme

---

## 8. Milestones and Phasing

| Stage | Content | Indicative schedule |
|---|---|---|
| M1 | Command-line minimum flow: analyze → write sidecar → smooth → Metal render → export | Week 1 |
| M2 | SwiftUI interface + live preview slider | Week 2 |
| M3 | Scene cut detection + crop strategy + failure diagnostics + orientation/metadata handling | Week 3 |
| M4 | Acceptance tests (§6) + tuning and documentation | Week 4 |

> Milestones are estimates; formal project management process is not required and stages may be merged or reordered.

---

## 9. Known Risks and Notes

| Risk | Note / mitigation |
|---|---|
| Vision registration transform components are not clearly documented | Whether `VNImageAlignmentObservation`'s affine includes scale and rotation must be verified with controlled test frames before committing; if insufficient, fall back to custom feature tracking or optical flow |
| Coordinate system mismatch | Vision and pixel buffer conventions are fiddly; verify direction and sign with known-displacement test images after implementation |
| Rolling shutter cannot be repaired | Without IMU data, only limiting amplification is possible; must be stated in documentation |
| Perspective deformation (keystone) | No perspective model committed in this version; if A8 is unsatisfactory, add a homography mode as a later extension |
| Single encode engine | The base M5 has one encode engine; this project does not require concurrent export, but any behavior that previews/records while exporting must avoid contention |
| HDR pass-through | Passing HLG/PQ metadata through does not guarantee correct display; v1 only promises that the metadata is not altered and that unconvertible sources are refused |
| Rotation handling | The most common source of silent failure in tools of this kind; covered by A11 but should be built into the earliest pipeline spike |

---

## 10. Proposal Response Format (if outsourced)

1. Technical summary (motion model, smoothing method, render path)
2. Work breakdown and estimates per milestone
3. Known technical risks and how they will be handled
4. Mapping to acceptance criteria (which mandatory items you are confident about, which carry risk)
5. No marketing material beyond a commercial quotation

---

**End**

