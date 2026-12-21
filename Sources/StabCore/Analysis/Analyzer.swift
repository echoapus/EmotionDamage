import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Vision
import simd

public enum Analyzer {
    /// Maximum photometric residual (0...1) accepted as a valid frame registration.
    private static let maxValidResidual: Double = 0.12
    /// Residual level indicating a likely scene discontinuity when paired with feature change or severe mismatch.
    private static let cutResidualThreshold: Double = 0.24
    private static let severeCutResidualThreshold: Double = 0.34
    /// Minimum feature-print distance required to declare a cut from feature prints alone (works for Vision Rev 1 & Rev 2).
    private static let minFeatureCutDistance: Double = 0.35
    private static let featureOutlierMultiplier: Double = 3.0
    private static let medianWindowSize: Int = 30

    public static func analyze(
        _ url: URL,
        probe: ProbeResult,
        longEdge: Int = 960,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> AnalysisResult {
        if Task.isCancelled {
            throw StabilizeError.cancelled
        }

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw StabilizeError.rejected("No video track available for analysis.")
        }

        let targetLongEdge = max(64, longEdge)
        let sourceDisplayLongEdge = max(probe.displaySize.width, probe.displaySize.height)
        let scale = min(1.0, Double(targetLongEdge) / max(1.0, Double(sourceDisplayLongEdge)))

        // Scale stored (natural) dimensions uniformly so 420v decoder buffers keep natural aspect ratio before orientation.
        let decodedStoredWidth = makeEvenDimension(Double(probe.naturalSize.width) * scale)
        let decodedStoredHeight = makeEvenDimension(Double(probe.naturalSize.height) * scale)

        let cgOrientation = imageOrientation(from: probe.preferredTransform)
        let swapsAxes = orientationSwapsDimensions(cgOrientation)
        let expectedAnalysisWidth = swapsAxes ? decodedStoredHeight : decodedStoredWidth
        let expectedAnalysisHeight = swapsAxes ? decodedStoredWidth : decodedStoredHeight

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw StabilizeError.failed("Could not create AVAssetReader: \(error.localizedDescription)")
        }

        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: decodedStoredWidth,
            kCVPixelBufferHeightKey as String: decodedStoredHeight
        ]
        let trackOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: outputSettings)
        trackOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOutput) else {
            throw StabilizeError.failed("AVAssetReader cannot attach downscaled video track output.")
        }
        reader.add(trackOutput)

        guard reader.startReading() else {
            let msg = reader.error?.localizedDescription ?? "unknown reader error"
            throw StabilizeError.failed("AVAssetReader failed to start: \(msg)")
        }

        let ciContext = CIContext(options: [
            .workingColorSpace: NSNull(),
            .outputColorSpace: NSNull()
        ])

        var sequenceHandler = VNSequenceRequestHandler()
        var trackRequest = VNTrackHomographicImageRegistrationRequest() // VERIFY: confirm VNTrackHomographicImageRegistrationRequest() availability and behavior with VNSequenceRequestHandler on macOS 15.

        var frames: [FrameMotion] = []
        var detectedCuts: [Int] = []
        var recentCutScores: [Double] = []
        recentCutScores.reserveCapacity(medianWindowSize)

        var previousDisplayImage: CIImage? = nil
        var previousFeaturePrint: VNFeaturePrintObservation? = nil
        var lastValidMotion: Similarity = .identity
        var actualAnalysisWidth = expectedAnalysisWidth
        var actualAnalysisHeight = expectedAnalysisHeight
        var frameIndex = 0

        progress(0.0)

        while let sampleBuffer = trackOutput.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                throw StabilizeError.cancelled
            }

            try autoreleasepool {
                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                    return
                }

                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                let timeSeconds = pts.isNumeric ? CMTimeGetSeconds(pts) : (Double(frameIndex) / max(1.0, probe.nominalFrameRate))

                let currentDisplayImage = normalizedDisplayCIImage(from: pixelBuffer, orientation: cgOrientation)
                let displayExtent = currentDisplayImage.extent
                actualAnalysisWidth = max(2, Int(displayExtent.width.rounded()))
                actualAnalysisHeight = max(2, Int(displayExtent.height.rounded()))

                // 1. Feature print for scene-cut detection.
                var currentFeaturePrint: VNFeaturePrintObservation? = nil
                var cutScore: Double = 0.0
                do {
                    let fpRequest = VNGenerateImageFeaturePrintRequest()
                    let imageHandler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: cgOrientation, options: [:])
                    try imageHandler.perform([fpRequest])
                    currentFeaturePrint = fpRequest.results?.first
                    if let currFP = currentFeaturePrint, let prevFP = previousFeaturePrint {
                        var dist: Float = 0
                        try currFP.computeDistance(&dist, to: prevFP)
                        cutScore = Double(dist)
                    }
                } catch {
                    // Feature print may be unavailable in headless VM environments without Neural Engine / GPU; continue gracefully.
                    currentFeaturePrint = nil
                }

                // Frame 0 initializes the stateful tracker and starts shot 0 with identity motion.
                if frameIndex == 0 || previousDisplayImage == nil {
                    // Prime stateful tracking request with frame 0 as the initial reference frame.
                    try? sequenceHandler.perform([trackRequest], on: pixelBuffer, orientation: cgOrientation)

                    frames.append(FrameMotion(
                        time: timeSeconds,
                        motion: .identity,
                        residual: 0.0,
                        cutScore: 0.0,
                        failed: false,
                        failureReason: nil
                    ))
                    previousDisplayImage = currentDisplayImage
                    previousFeaturePrint = currentFeaturePrint
                    lastValidMotion = .identity
                    frameIndex += 1
                    return
                }

                let prevImage = previousDisplayImage!

                // 2. Stateful homographic registration against previous frame.
                var fittedMotion: Similarity? = nil
                var registrationErrorText: String? = nil

                do {
                    try sequenceHandler.perform([trackRequest], on: pixelBuffer, orientation: cgOrientation)
                    if let observation = trackRequest.results?.first as? VNImageHomographicAlignmentObservation {
                        fittedMotion = fitSimilarity(
                            fromHomography: observation.warpTransform,
                            displaySize: displayExtent.size
                        )
                        if fittedMotion == nil {
                            registrationErrorText = "degenerate homography"
                        }
                    } else {
                        registrationErrorText = "no homographic observation returned"
                    }
                } catch {
                    registrationErrorText = error.localizedDescription
                }

                let candidateMotion = fittedMotion ?? lastValidMotion
                let residual = computeResidual(
                    previous: prevImage,
                    current: currentDisplayImage,
                    motion: candidateMotion,
                    context: ciContext
                )

                // 3. Scene-cut test (tuned for recall per RFP §6 / A6).
                let isFeatureOutlier = isCutOutlier(score: cutScore, history: recentCutScores)
                let isResidualCut = (residual >= severeCutResidualThreshold)
                    || (residual >= cutResidualThreshold && (fittedMotion == nil || cutScore >= 0.22))

                if isFeatureOutlier || isResidualCut {
                    detectedCuts.append(frameIndex)

                    // Reset tracker and prime it with this frame as the start of the new shot.
                    sequenceHandler = VNSequenceRequestHandler()
                    trackRequest = VNTrackHomographicImageRegistrationRequest()
                    try? sequenceHandler.perform([trackRequest], on: pixelBuffer, orientation: cgOrientation)

                    lastValidMotion = .identity
                    frames.append(FrameMotion(
                        time: timeSeconds,
                        motion: .identity,
                        residual: 0.0,
                        cutScore: cutScore,
                        failed: false,
                        failureReason: nil
                    ))
                } else {
                    if cutScore > 0 {
                        appendBounded(&recentCutScores, value: cutScore, limit: medianWindowSize)
                    }

                    if let validMotion = fittedMotion, residual <= maxValidResidual {
                        lastValidMotion = validMotion
                        frames.append(FrameMotion(
                            time: timeSeconds,
                            motion: validMotion,
                            residual: residual,
                            cutScore: cutScore,
                            failed: false,
                            failureReason: nil
                        ))
                    } else {
                        let reason: String
                        if let errText = registrationErrorText {
                            reason = String(
                                format: "frame %d: registration failed (%@), fallback residual %.3f",
                                frameIndex, errText, residual
                            )
                        } else {
                            reason = String(
                                format: "frame %d: residual %.3f > %.2f",
                                frameIndex, residual, maxValidResidual
                            )
                        }
                        frames.append(FrameMotion(
                            time: timeSeconds,
                            motion: lastValidMotion,
                            residual: residual,
                            cutScore: cutScore,
                            failed: true,
                            failureReason: reason
                        ))
                    }
                }

                previousDisplayImage = currentDisplayImage
                previousFeaturePrint = currentFeaturePrint

                if probe.durationSeconds > 0 {
                    progress(min(1.0, max(0.0, timeSeconds / probe.durationSeconds)))
                }
                frameIndex += 1
            }
        }

        if reader.status == .failed {
            let msg = reader.error?.localizedDescription ?? "unknown reader failure"
            throw StabilizeError.failed("Video decode failed at frame \(frameIndex): \(msg)")
        }

        guard !frames.isEmpty else {
            throw StabilizeError.failed("Video contains 0 readable frames.")
        }

        progress(1.0)
        return AnalysisResult(
            frames: frames,
            detectedCuts: detectedCuts,
            analysisWidth: actualAnalysisWidth,
            analysisHeight: actualAnalysisHeight
        )
    }

    // MARK: - Homography -> Similarity Conversion

    /// Converts Vision's `VNImageHomographicAlignmentObservation.warpTransform` into our contract `Similarity`.
    ///
    /// Coordinate & direction conclusion:
    /// - Coordinate space: Vision's `VNImageAlignmentObservation` family (`alignmentTransform` and `warpTransform`)
    ///   operates in oriented Core Image pixel coordinates: origin at bottom-left `(0, 0)`, x right (`0...width`),
    ///   y up (`0...height`), matching `CIImage` extent coordinates.
    /// - Direction: `VNTrackHomographicImageRegistrationRequest` aligns the current (floating) frame onto the
    ///   previous (reference) frame, so `p_previous ~ warpTransform * p_current`.
    /// - Therefore, mapping a 3×3 grid of current-frame pixel points `q_curr` through `warpTransform` yields
    ///   their corresponding previous-frame pixel positions `p_prev`. Converting both to normalized display
    ///   coordinates (origin centre, y up, 1 unit = display height) and fitting `from: prevPoints, to: currPoints`
    ///   yields the contract motion (`previous -> current`).
    private static func fitSimilarity(fromHomography warp: simd_float3x3, displaySize: CGSize) -> Similarity? {
        // VERIFY: confirm with synthetic sign-recovery test on macOS 15 CI that VNTrackHomographicImageRegistrationRequest.warpTransform is in bottom-left pixel space and maps current (floating) -> previous (reference) rather than normalized [0,1] or previous -> current.
        let w = Double(displaySize.width)
        let h = Double(displaySize.height)
        guard w > 1, h > 1 else { return nil }

        let fractions = [0.2, 0.5, 0.8]
        var prevPoints: [SIMD2<Double>] = []
        var currPoints: [SIMD2<Double>] = []
        prevPoints.reserveCapacity(9)
        currPoints.reserveCapacity(9)

        for fy in fractions {
            for fx in fractions {
                let qx = fx * w
                let qy = fy * h
                let projected = warp * simd_float3(Float(qx), Float(qy), 1.0)
                guard projected.z.isFinite, abs(projected.z) > 1e-6 else {
                    return nil
                }
                let px = Double(projected.x / projected.z)
                let py = Double(projected.y / projected.z)
                guard px.isFinite, py.isFinite else {
                    return nil
                }

                prevPoints.append(pixelToNormalized(x: px, y: py, width: w, height: h))
                currPoints.append(pixelToNormalized(x: qx, y: qy, width: w, height: h))
            }
        }

        return SimilarityFit.fit(from: prevPoints, to: currPoints)
    }

    private static func pixelToNormalized(x: Double, y: Double, width: Double, height: Double) -> SIMD2<Double> {
        SIMD2<Double>((x - width * 0.5) / height, (y - height * 0.5) / height)
    }

    // MARK: - Photometric Residual (Core Image)

    private static func computeResidual(
        previous: CIImage,
        current: CIImage,
        motion: Similarity,
        context: CIContext
    ) -> Double {
        let extent = current.extent
        guard extent.width > 4, extent.height > 4 else { return 1.0 }

        let warpedPrevious = previous
            .clampedToExtent()
            .transformed(by: motion.ciTransform(size: extent.size))
            .cropped(to: extent)

        guard let diffFilter = CIFilter(name: "CIDifferenceBlendMode") else { return 1.0 }
        diffFilter.setValue(warpedPrevious, forKey: kCIInputImageKey)
        diffFilter.setValue(current, forKey: kCIInputBackgroundImageKey)
        guard let diffImage = diffFilter.outputImage else { return 1.0 }

        // Measure over the central 84%×84% window so clamped border pixels from normal shake do not inflate residual.
        let insetX = floor(extent.width * 0.08)
        let insetY = floor(extent.height * 0.08)
        let roi = extent.insetBy(dx: insetX, dy: insetY)
        let sampleRect = roi.width >= 2 && roi.height >= 2 ? roi : extent

        guard let avgFilter = CIFilter(name: "CIAreaAverage") else { return 1.0 }
        avgFilter.setValue(diffImage, forKey: kCIInputImageKey)
        avgFilter.setValue(CIVector(cgRect: sampleRect), forKey: kCIInputExtentKey)
        guard let avgImage = avgFilter.outputImage else { return 1.0 }

        let outBounds = avgImage.extent
        guard outBounds.width >= 1, outBounds.height >= 1 else { return 1.0 }

        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(
            avgImage,
            toBitmap: &pixel,
            rowBytes: 4,
            bounds: CGRect(x: outBounds.minX, y: outBounds.minY, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: nil
        )

        let luma = 0.2126 * Double(pixel[0]) + 0.7152 * Double(pixel[1]) + 0.0722 * Double(pixel[2])
        return min(1.0, max(0.0, luma / 255.0))
    }

    // MARK: - Orientation Helpers

    /// Derives `CGImagePropertyOrientation` from an `AVAssetTrack.preferredTransform` (QuickTime top-left coordinates).
    static func imageOrientation(from transform: CGAffineTransform) -> CGImagePropertyOrientation {
        let a = transform.a, b = transform.b, c = transform.c, d = transform.d
        let det = a * d - b * c
        let angle = atan2(b, a)
        let quarterTurns = Int((angle / (.pi / 2.0)).rounded()) & 3

        if det >= 0 {
            switch quarterTurns {
            case 0: return .up
            case 1: return .right   // 90° CW (standard portrait phone rotation tag)
            case 2: return .down    // 180°
            case 3: return .left    // 270° CW / 90° CCW
            default: return .up
            }
        } else {
            switch quarterTurns {
            case 0: return .downMirrored
            case 1: return .leftMirrored
            case 2: return .upMirrored
            case 3: return .rightMirrored
            default: return .upMirrored
            }
        }
    }

    private static func orientationSwapsDimensions(_ orientation: CGImagePropertyOrientation) -> Bool {
        switch orientation {
        case .left, .right, .leftMirrored, .rightMirrored:
            return true
        default:
            return false
        }
    }

    private static func normalizedDisplayCIImage(
        from pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation
    ) -> CIImage {
        let oriented = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
        let origin = oriented.extent.origin
        if origin == .zero {
            return oriented
        }
        return oriented.transformed(by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
    }

    private static func makeEvenDimension(_ raw: Double) -> Int {
        max(2, Int((raw / 2.0).rounded()) * 2)
    }

    // MARK: - Cut Statistics

    private static func isCutOutlier(score: Double, history: [Double]) -> Bool {
        guard score >= minFeatureCutDistance else { return false }
        guard history.count >= 3 else {
            // Very early in a shot before a 3-frame median baseline exists, require a strong absolute feature jump.
            return score >= 0.65
        }
        let med = median(of: history)
        return score > max(minFeatureCutDistance, featureOutlierMultiplier * med)
    }

    private static func median(of values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        }
        return 0.5 * (sorted[mid - 1] + sorted[mid])
    }

    private static func appendBounded(_ array: inout [Double], value: Double, limit: Int) {
        if array.count >= limit {
            array.removeFirst(array.count - limit + 1)
        }
        array.append(value)
    }
}
