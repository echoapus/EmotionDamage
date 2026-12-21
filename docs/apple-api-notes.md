# Apple API notes for this project (macOS 15 target)

Compiled by Claude on 2026-12-21 from developer.apple.com documentation JSON
(`https://developer.apple.com/tutorials/data/documentation/<framework>/<symbol>.json`).
Agents work offline: **read this file instead of searching the web.**

Legend: **DOC** = stated by Apple's docs (quotes are verbatim). **CI** = confirmed by our own
macOS 15 CI build. **UNVERIFIED** = not in the docs we read; treat as an assumption, mark the code
with `// VERIFY:` and cover it with a test.

---

## 1. Vision — motion between frames

### `VNTrackHomographicImageRegistrationRequest` (macOS 14+, not deprecated) — use this
- DOC: "as a VNStatefulRequest, it automatically computes the registration against the **previous frame**."
- DOC: `init()`, `init(completionHandler:)`, `results: [VNImageHomographicAlignmentObservation]?`.
- It is stateful: one instance per shot; create a new instance after a cut to reset it.
- Perform it with one `VNSequenceRequestHandler` reused for all frames (DOC: "you supply each image
  frame one by one as you continue to call one of the perform methods").

### `VNSequenceRequestHandler` (macOS 10.13+)
- DOC overloads (all `throws`): `perform(_:on:)` and `perform(_:on:orientation:)` for `CGImage`,
  `CIImage`, `CVPixelBuffer`, `CMSampleBuffer`; also `onImageData:` / `onImageURL:` variants.
- Pass `orientation:` (`CGImagePropertyOrientation`) so Vision works in display orientation.

### `VNImageHomographicAlignmentObservation.warpTransform` (macOS 10.13+)
- DOC declaration: `var warpTransform: matrix_float3x3 { get }`.
- DOC (the only prose): "The warp transform matrix to morph the **floating** image into the
  **reference** image." For the tracking request the reference is the previous frame.
- UNVERIFIED: coordinate space (pixels vs normalized), origin, y direction, and whether simd column
  vectors multiply on the left. The docs say nothing. **The synthetic known-motion test is the only
  way to pin this down** (task M1-agy §3): apply a known shift/rotation/scale, read the matrix, and
  derive the convention from the result. Write the conclusion in a code comment.

### Swift-native alternative: `TrackHomographicImageRegistrationRequest` (macOS 15+)
- DOC: `final class`, `Sendable`, `init(_ revision:frameAnalysisSpacing:)`,
  `perform(on:orientation:) async throws` for CVPixelBuffer, CIImage, CGImage, CMSampleBuffer, Data, URL.
- DOC does NOT state the reference frame (previous vs first). We use the VN class above, whose
  docs do state it.

### `VNGenerateImageFeaturePrintRequest` (macOS 10.15+) and `VNFeaturePrintObservation`
- DOC: results are `[VNFeaturePrintObservation]`; option `imageCropAndScaleOption`.
- DOC declaration: `func computeDistance(_ outDistance: UnsafeMutablePointer<Float>, to featurePrint: VNFeaturePrintObservation) throws`
  — note the **out-pointer** form, e.g. `var d: Float = 0; try a.computeDistance(&d, to: b)`.
- DOC: "Shorter distances indicate greater similarity." Units/scale not documented → use relative
  thresholds (ratio to recent median), not absolute magic numbers alone.

---

## 2. AVFoundation — reading, composition, writing

### Asset properties
- DOC (reference metadata): `AVAssetTrack.nominalFrameRate` and `.preferredTransform` (synchronous
  properties) are marked deprecated. Use the async loaders:
  `try await track.load(.nominalFrameRate)`, `.load(.preferredTransform)`, `.load(.naturalSize)`,
  `.load(.formatDescriptions)`, `try await asset.load(.duration)`, `asset.load(.metadata)`.
- DOC: `func loadTracks(withMediaCharacteristic: AVMediaCharacteristic) async throws -> [AVAssetTrack]` (macOS 12+).
- DOC: `AVMediaCharacteristic.containsHDRVideo` (macOS 11+): "The system infers this characteristic
  from the format description of the associated track." It does not distinguish HLG from PQ → read the
  transfer function from the format description extensions for that.

### `AVAssetReaderTrackOutput(track:outputSettings:)` (macOS 10.7+)
- DOC: "Specify nil to receive samples in their **storage format**." (= compressed passthrough read,
  used for audio passthrough and for fingerprint hashing).
- DOC: otherwise "use keys and values from audio settings, video settings, or CVPixelBuffer".
  For downscaled analysis frames pass CVPixelBuffer keys: `kCVPixelBufferPixelFormatTypeKey`,
  `kCVPixelBufferWidthKey`, `kCVPixelBufferHeightKey`. UNVERIFIED: that the decoder scales to the
  requested size for every codec; the Analyzer must check the returned buffer size and fall back to
  scaling with Core Image if it differs.

### `AVAssetWriterInput(mediaType:outputSettings:)` — passthrough
- DOC: "If you're appending samples that are already in an acceptable compressed format, pass a value
  of `nil` for the output settings to pass the buffers to the output **unaltered**."
- DOC: "if you're not writing to a QuickTime movie file, an asset writer only supports passing through
  a restricted set of media types and subtypes. To pass through media data to files with a type other
  than `mov`, pass a nonnull format hint using `init(mediaType:outputSettings:sourceFormatHint:)`."
- → Audio passthrough (RFP #25): reader output `nil` + writer input `nil` (+ `sourceFormatHint:` the
  track's format description, always — harmless for .mov, required for .mp4).
- DOC: with non-nil settings the video dictionary "must request a compressed video format".
- DOC (reference metadata): `append(_:)`, `isReadyForMoreMediaData`, `requestMediaDataWhenReady(on:using:)`
  and `AVAssetWriterInputPixelBufferAdaptor` are flagged deprecated in the newest SDK, but they exist
  and are the normal API on macOS 15. Use them.

### `AVAssetWriter.metadata` (macOS 10.7+)
- DOC: "You can't modify this property value after writing starts." → set it before `startWriting()`.

### `AVOutputSettingsAssistant` (macOS 10.9+)
- DOC: `init?(preset: AVOutputSettingsPreset)`, `videoSettings`, `audioSettings`,
  `sourceVideoFormat: CMVideoFormatDescription?`, `sourceVideoAverageFrameDuration`,
  `sourceVideoMinFrameDuration`, `outputFileType`.
- DOC: setting `sourceVideoFormat` "ensures that the assistant generates settings that don't scale up
  video frames from a smaller size"; "After setting a value, requery the videoSettings property."
- Presets seen in DOC: `.preset1920x1080` (H.264), `.hevc3840x2160WithAlpha`. UNVERIFIED: the exact
  list of HEVC / ProRes preset names — call `AVOutputSettingsAssistant.availableOutputSettingsPresets()`
  at runtime instead of hard-coding names you are unsure about.

### Video composition with Core Image (render, preview and export share it)
- DOC: `AVVideoComposition(asset:applyingCIFiltersWithHandler:)` is **deprecated in macOS 15.0**
  ("Use videoCompositionWithAsset:applyingCIFiltersWithHandler:completionHandler: instead").
- DOC, use this on macOS 15 (macOS 13+, deprecated only in 27.0):
  `class func videoComposition(with asset: AVAsset, applyingCIFiltersWithHandler applier: @escaping @Sendable (AVAsynchronousCIImageFilteringRequest) -> Void) async throws -> AVVideoComposition`
- DOC: the applier is called "one time for each frame to display (or processed for export) from the
  asset's first enabled video track."
- DOC: created composition has `frameDuration` from the track's `nominalFrameRate` ("If the nominal
  frame rate is zero, AVFoundation uses a default frame rate of 30 fps"), `renderSize` "respecting the
  track's preferredTransform" (so `sourceImage` is upright — display orientation), `renderScale` 1.0.
- DOC `AVAsynchronousCIImageFilteringRequest`: `sourceImage: CIImage`, `compositionTime: CMTime`,
  `renderSize: CGSize`, `finish(with: CIImage, context: CIContext?)`, `finish(with: Error)`.
- **VFR (RFP #29, A10):** DOC `sourceTrackIDForFrameTiming`: "the frame timing for the video
  composition is derived from the source asset's track with the corresponding ID" (except across empty
  edits). It is read-only on `AVVideoComposition`; settable only on `AVMutableVideoComposition`
  (macOS 10.7+, deprecated only in 26.0). Plan: `let m = composition.mutableCopy() as! AVMutableVideoComposition`
  then `m.sourceTrackIDForFrameTiming = videoTrack.trackID`. UNVERIFIED: that `mutableCopy()` keeps the
  Core Image applier — must be covered by a test that compares output PTS with source PTS on a VFR clip.
- **Color (RFP #27, #28):** DOC `colorPrimaries`: "The default value is nil. When the value of this
  property is nil, the source's color primaries are propagated and used." `colorTransferFunction` and
  `colorYCbCrMatrix` exist (`String?`); their nil behaviour was not documented in what we read
  (UNVERIFIED, assume the same and test it). DOC `containsHDRVideo`: HDR "requires explicit support when
  compositing".

### `AVAssetReaderVideoCompositionOutput` (macOS 10.7+)
- DOC: `init(videoTracks: [AVAssetTrack], videoSettings: [String: Any]?)`, `var videoComposition: AVVideoComposition?`.
- The docs say nothing about timing or color; rely on the composition properties above.

### `AVPlayerItem.videoComposition`
- DOC: settable `AVVideoComposition?`; "can only be used with file-based media".
- UNVERIFIED: that assigning a new composition while paused redraws the current frame. If not, seek to
  the current time after assigning (N2 preview latency).

---

## 3. Core Image

- DOC: `CIImage.transformed(by: CGAffineTransform)`; `samplingLinear()` = "bilinear interpolation",
  `samplingNearest()` = nearest. No bicubic sampling mode exists → bicubic/Lanczos needs a custom kernel.
- DOC: `CIWarpKernel` "uses exactly one input image"; the kernel returns a position "in source image
  coordinates"; "Core Image then samples from the source image at the returned coordinates" (with the
  sampler's own interpolation, i.e. bilinear) → a warp kernel alone does NOT give bicubic. Use a general
  `CIKernel` that reads 4×4 (bicubic) or 6×6 (Lanczos-3) neighbours with `src.sample(...)`.
- **How to load a custom kernel in a Swift package — use runtime MSL strings:**
  DOC `class func kernels(withMetalString source: String) throws -> [CIKernel]` (macOS 12+, not deprecated).
  No build flags, no .metallib, works in SwiftPM.
  - Do NOT use `CIKernel(source:)` (CIKL string): DOC deprecated since macOS 10.14.
  - Do NOT use `.ci.metal` files + `init(functionName:fromMetalLibraryData:)`: DOC requires Xcode flags
    `-fcikernel` (Metal compiler) and `MTLLINKER_FLAGS = -cikernel`, which SwiftPM cannot set
    (Swift Forums; needs a build-tool plugin).
- DOC MSL kernel vocabulary: header `CIKernelMetalLib.h`, types `sampler`, `sample_t`, `destination`;
  `dest.coord()`, `src.transform(p)`, `src.coord()`, `src.sample(p)`, `src.extent()`.

---

## 4. Accelerate

- CI: `vDSP.convolve(_ vector:, withKernel:, result: inout)` compiles on macOS 15 and is used in
  `TrajectoryPlanner`. Output length = input length − kernel length + 1. It is a correlation (kernel
  not flipped) — fine for symmetric kernels.

## 5. CryptoKit

- `SHA256.hash(data:)`, or incremental `var h = SHA256(); h.update(data:); h.finalize()`; hex with
  `digest.map { String(format: "%02x", $0) }.joined()`.

---

## Sources

- Vision: vntrackhomographicimageregistrationrequest, vnhomographicimageregistrationrequest,
  vnimagehomographicalignmentobservation(/warptransform), vnimageregistrationrequest, vnstatefulrequest,
  vnsequencerequesthandler, vngenerateimagefeatureprintrequest, vnfeatureprintobservation(/computedistance),
  trackhomographicimageregistrationrequest.
- AVFoundation: avvideocomposition (init(asset:applyingcifilterswithhandler:),
  videocomposition(with:applyingcifilterswithhandler:completionhandler:), sourcetrackidforframetiming,
  colorprimaries), avmutablevideocomposition(/sourcetrackidforframetiming),
  avasynchronousciimagefilteringrequest, avassetreadervideocompositionoutput,
  avassetreadertrackoutput/init(track:outputsettings:), avassetwriterinput(/init(mediatype:outputsettings:),
  /init(mediatype:outputsettings:sourceformathint:)), avoutputsettingsassistant(/sourcevideoformat),
  avmediacharacteristic/containshdrvideo, avasset/loadtracks(withmediacharacteristic:...),
  avassetwriter/metadata, avplayeritem/videocomposition, avciimagefilteringparameters.
- Core Image: cikernel, cikernel/init(functionname:frommetallibrarydata:), cikernel/init(source:),
  cikernel/kernels(withmetalstring:), ciwarpkernel, cisampler, ciimage/transformed(by:),
  ciimage/transformed(by:highqualitydownsample:), ciimage/samplinglinear(), writing-custom-kernels.
- SwiftPM + Core Image Metal: https://forums.swift.org/t/swift-package-with-core-image-ci-metal-resources/40962
- Pages that returned 404 (not used): vnsequencerequesthandler/perform(_:on:orientation:)-5ytg6,
  cicontext/render(_:to:bounds:colorspace:)-7imfs, coreimage/metal-shading-language-for-core-image-kernels,
  accelerate/vdsp/convolve(...).
