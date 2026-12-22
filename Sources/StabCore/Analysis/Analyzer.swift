import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import Vision

public enum Analyzer {
    /// Maximum photometric residual (0...1) accepted as a valid frame registration.
    private static let maxValidResidual: Double = 0.12
    /// Residual level indicating a scene discontinuity when registration also fails.
    private static let cutResidualThreshold: Double = 0.24
    /// Minimum feature-print distance required to declare a cut from feature prints.
    private static let minFeatureCutDistance: Double = 0.35
    private static let featureOutlierMultiplier: Double = 3.0
    private static let medianWindowSize: Int = 30

    private enum ResidualComputationError: Error {
        case failed(String)
    }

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
        let videoTracks: [AVAssetTrack]
        do {
            videoTracks = try await asset.loadTracks(withMediaType: .video)
        } catch {
            if Task.isCancelled { throw StabilizeError.cancelled }
            throw StabilizeError.failed("Failed loading video track for analysis: \(error.localizedDescription)")
        }
        if Task.isCancelled {
            throw StabilizeError.cancelled
        }
        guard let videoTrack = videoTracks.first else {
            throw StabilizeError.rejected("No video track available for analysis.")
        }

        let requestedLongEdge = max(16, longEdge)
        let srcDisplayW = Double(probe.displaySize.width)
        let srcDisplayH = Double(probe.displaySize.height)
        let sourceDisplayLongEdge = max(srcDisplayW, srcDisplayH)
        let scale = min(1.0, Double(requestedLongEdge) / max(1.0, sourceDisplayLongEdge))

        let targetDisplayWidth: Int
        let targetDisplayHeight: Int
        if scale < 1.0 {
            if srcDisplayW >= srcDisplayH {
                targetDisplayWidth = requestedLongEdge
                targetDisplayHeight = max(2, Int((srcDisplayH * scale).rounded()))
            } else {
                targetDisplayHeight = requestedLongEdge
                targetDisplayWidth = max(2, Int((srcDisplayW * scale).rounded()))
            }
        } else {
            targetDisplayWidth = max(2, Int(srcDisplayW.rounded()))
            targetDisplayHeight = max(2, Int(srcDisplayH.rounded()))
        }

        let cgOrientation = imageOrientation(from: probe.preferredTransform)
        let swapsAxes = orientationSwapsDimensions(cgOrientation)
        let targetStoredWidth = swapsAxes ? targetDisplayHeight : targetDisplayWidth
        let targetStoredHeight = swapsAxes ? targetDisplayWidth : targetDisplayHeight

        // 420v decoder pixel buffers use 2x2 chroma subsampling (even dimensions); if the returned buffer
        // differs from targetDisplayWidth x targetDisplayHeight (odd target edge or unscaled codec output),
        // we fall back to exact Core Image scaling below.
        let decodedStoredWidth = makeEvenDimension(Double(targetStoredWidth))
        let decodedStoredHeight = makeEvenDimension(Double(targetStoredHeight))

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

        var gapBeforeNextFrame = false

        var frames: [FrameMotion] = []
        var detectedCuts: [Int] = []
        var recentCutScores: [Double] = []
        recentCutScores.reserveCapacity(medianWindowSize)

        var previousDisplayImage: CIImage? = nil
        var previousPyramid: [PointTracker.Level]? = nil
        var previousFeaturePrint: VNFeaturePrintObservation? = nil
        var lastValidMotion: Similarity = .identity
        var lastValidTime: Double? = nil
        var invalidPTSStreak: Int = 0
        let nominalFPS = max(1.0, probe.nominalFrameRate)
        let nominalStep = 1.0 / nominalFPS
        var actualAnalysisWidth = targetDisplayWidth
        var actualAnalysisHeight = targetDisplayHeight
        var frameIndex = 0

        progress(0.0)

        do {
            while let sampleBuffer = trackOutput.copyNextSampleBuffer() {
                if Task.isCancelled {
                    throw StabilizeError.cancelled
                }

                try autoreleasepool {
                    var frameErrors: [String] = []

                    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                    let rawPTS = pts.isNumeric ? CMTimeGetSeconds(pts) : .nan
                    let timeSeconds: Double
                    if pts.isNumeric && rawPTS.isFinite {
                        timeSeconds = rawPTS
                        lastValidTime = rawPTS
                        invalidPTSStreak = 0
                    } else {
                        invalidPTSStreak += 1
                        if let prevValid = lastValidTime {
                            timeSeconds = prevValid + Double(invalidPTSStreak) * nominalStep
                            frameErrors.append(
                                String(
                                    format: "frame %d: invalid PTS (flags=0x%X), using previous valid time %.4f s + %d * (1/%.3f fps) = %.4f s",
                                    frameIndex, pts.flags.rawValue, prevValid, invalidPTSStreak, nominalFPS, timeSeconds
                                )
                            )
                        } else {
                            timeSeconds = Double(invalidPTSStreak - 1) * nominalStep
                            frameErrors.append(
                                String(
                                    format: "frame %d: invalid PTS (flags=0x%X) before any valid PTS (step 1/%.3f fps = %.4f s), using %.4f s",
                                    frameIndex, pts.flags.rawValue, nominalFPS, nominalStep, timeSeconds
                                )
                            )
                        }
                    }

                    guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                        let sampleCount = CMSampleBufferGetNumSamples(sampleBuffer)
                        frameErrors.append(
                            "frame \(frameIndex): sample buffer missing image buffer (numSamples=\(sampleCount))"
                        )
                        frames.append(FrameMotion(
                            time: timeSeconds,
                            motion: lastValidMotion,
                            residual: 0.0,
                            cutScore: 0.0,
                            failed: true,
                            failureReason: frameErrors.joined(separator: "; ")
                        ))
                        // The next frame must not measure motion across this gap (it would double-count
                        // the carried-forward motion): restart tracking like a shot start.
                        previousDisplayImage = nil
                        previousFeaturePrint = nil
                        gapBeforeNextFrame = true
                        if probe.durationSeconds > 0 {
                            progress(min(1.0, max(0.0, timeSeconds / probe.durationSeconds)))
                        }
                        frameIndex += 1
                        return
                    }

                    let rawDisplayImage = normalizedDisplayCIImage(from: pixelBuffer, orientation: cgOrientation)
                    let rawW = Int(rawDisplayImage.extent.width.rounded())
                    let rawH = Int(rawDisplayImage.extent.height.rounded())

                    let currentDisplayImage: CIImage
                    let usedFallbackCIScale: Bool
                    if rawW == targetDisplayWidth && rawH == targetDisplayHeight {
                        currentDisplayImage = rawDisplayImage
                        usedFallbackCIScale = false
                    } else {
                        currentDisplayImage = scaleDisplayCIImage(
                            rawDisplayImage,
                            toWidth: targetDisplayWidth,
                            height: targetDisplayHeight
                        )
                        usedFallbackCIScale = true
                    }

                    let displayExtent = currentDisplayImage.extent
                    actualAnalysisWidth = max(2, Int(displayExtent.width.rounded()))
                    actualAnalysisHeight = max(2, Int(displayExtent.height.rounded()))

                    // 1. Feature print for scene-cut detection.
                    var currentFeaturePrint: VNFeaturePrintObservation? = nil
                    var cutScore: Double = 0.0
                    var hasValidCutScore = false

                    do {
                        let fpRequest = VNGenerateImageFeaturePrintRequest()
                        if usedFallbackCIScale {
                            let imageHandler = VNImageRequestHandler(
                                ciImage: currentDisplayImage,
                                orientation: .up,
                                options: [:]
                            )
                            try imageHandler.perform([fpRequest])
                        } else {
                            let imageHandler = VNImageRequestHandler(
                                cvPixelBuffer: pixelBuffer,
                                orientation: cgOrientation,
                                options: [:]
                            )
                            try imageHandler.perform([fpRequest])
                        }
                        if Task.isCancelled {
                            throw StabilizeError.cancelled
                        }
                        guard let currFP = fpRequest.results?.first else {
                            throw StabilizeError.failed("no feature print observation returned")
                        }
                        currentFeaturePrint = currFP
                        if let prevFP = previousFeaturePrint {
                            var dist: Float = 0
                            try currFP.computeDistance(&dist, to: prevFP)
                            guard dist.isFinite else {
                                throw StabilizeError.failed("non-finite feature print distance (\(dist))")
                            }
                            cutScore = Double(max(0, dist))
                            hasValidCutScore = true
                        }
                    } catch let error as StabilizeError where error == .cancelled {
                        throw error
                    } catch {
                        if Task.isCancelled {
                            throw StabilizeError.cancelled
                        }
                        currentFeaturePrint = nil
                        frameErrors.append("frame \(frameIndex): feature print failed: \(error.localizedDescription)")
                    }

                    let currentPyramid = PointTracker.pyramid(of: currentDisplayImage, context: ciContext)

                    // First decodable image frame starts shot 0 with identity motion.
                    if previousDisplayImage == nil {
                        if gapBeforeNextFrame {
                            frameErrors.append("frame \(frameIndex): motion not measured (previous frame had no image)")
                            gapBeforeNextFrame = false
                        }
                        let didFail = !frameErrors.isEmpty
                        frames.append(FrameMotion(
                            time: timeSeconds,
                            motion: .identity,
                            residual: 0.0,
                            cutScore: cutScore,
                            failed: didFail,
                            failureReason: didFail ? frameErrors.joined(separator: "; ") : nil
                        ))
                        previousDisplayImage = currentDisplayImage
                        previousPyramid = currentPyramid
                        previousFeaturePrint = currentFeaturePrint
                        lastValidMotion = .identity
                        if probe.durationSeconds > 0 {
                            progress(min(1.0, max(0.0, timeSeconds / probe.durationSeconds)))
                        }
                        frameIndex += 1
                        return
                    }

                    let prevImage = previousDisplayImage!

                    // 2. Camera motion against the previous frame.
                    let fittedMotion = previousPyramid.flatMap { previous in
                        currentPyramid.flatMap { PointTracker.motion(from: previous, to: $0) }
                    }
                    let registrationErrorText = fittedMotion == nil ? "too few points agree on one camera motion" : nil
                    if Task.isCancelled {
                        throw StabilizeError.cancelled
                    }

                    let candidateMotion = fittedMotion ?? lastValidMotion
                    var measuredResidual: Double? = nil
                    do {
                        measuredResidual = try computeResidual(
                            previous: prevImage,
                            current: currentDisplayImage,
                            motion: candidateMotion,
                            context: ciContext
                        )
                    } catch ResidualComputationError.failed(let reason) {
                        frameErrors.append("frame \(frameIndex): residual computation failed (\(reason))")
                    } catch {
                        frameErrors.append(
                            "frame \(frameIndex): residual computation failed (\(error.localizedDescription))"
                        )
                    }

                    // 3. Scene-cut test: requires feature-print outlier OR registration failure paired with a large residual.
                    let isFeatureOutlier = hasValidCutScore && isCutOutlier(
                        score: cutScore,
                        history: recentCutScores,
                        measuredResidual: measuredResidual,
                        registrationFailed: fittedMotion == nil
                    )
                    let isRegistrationFailureCut: Bool = {
                        guard fittedMotion == nil, let res = measuredResidual else { return false }
                        return res >= cutResidualThreshold
                    }()

                    if isFeatureOutlier || isRegistrationFailureCut {
                        detectedCuts.append(frameIndex)
                        recentCutScores.removeAll(keepingCapacity: true)
                        // By design, a registration failure AT a detected cut is expected (the scene changed)
                        // and does not mark the frame failed; other errors (feature print) do.
                        lastValidMotion = .identity
                        let cutFailed = !frameErrors.isEmpty
                        frames.append(FrameMotion(
                            time: timeSeconds,
                            motion: .identity,
                            residual: measuredResidual ?? 0.0,
                            cutScore: cutScore,
                            failed: cutFailed,
                            failureReason: cutFailed ? frameErrors.joined(separator: "; ") : nil
                        ))
                    } else {
                        if hasValidCutScore {
                            appendBounded(&recentCutScores, value: cutScore, limit: medianWindowSize)
                        }

                        if let errText = registrationErrorText {
                            if let res = measuredResidual {
                                frameErrors.append(
                                    String(
                                        format: "frame %d: registration failed (%@), fallback residual %.3f",
                                        frameIndex, errText, res
                                    )
                                )
                            } else {
                                frameErrors.append("frame \(frameIndex): registration failed (\(errText))")
                            }
                        } else if let res = measuredResidual, res > maxValidResidual {
                            frameErrors.append(
                                String(
                                    format: "frame %d: residual %.3f > %.2f",
                                    frameIndex, res, maxValidResidual
                                )
                            )
                        }

                        if frameErrors.isEmpty, let validMotion = fittedMotion, let res = measuredResidual {
                            lastValidMotion = validMotion
                            frames.append(FrameMotion(
                                time: timeSeconds,
                                motion: validMotion,
                                residual: res,
                                cutScore: cutScore,
                                failed: false,
                                failureReason: nil
                            ))
                        } else {
                            frames.append(FrameMotion(
                                time: timeSeconds,
                                motion: lastValidMotion,
                                residual: measuredResidual ?? 0.0,
                                cutScore: cutScore,
                                failed: true,
                                failureReason: frameErrors.joined(separator: "; ")
                            ))
                        }
                    }

                    previousDisplayImage = currentDisplayImage
                    previousPyramid = currentPyramid
                    previousFeaturePrint = currentFeaturePrint

                    if probe.durationSeconds > 0 {
                        progress(min(1.0, max(0.0, timeSeconds / probe.durationSeconds)))
                    }
                    frameIndex += 1
                }
            }
        } catch {
            reader.cancelReading()
            throw error
        }

        if Task.isCancelled {
            reader.cancelReading()
            throw StabilizeError.cancelled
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

    // MARK: - Photometric Residual (Core Image)

    private static func computeResidual(
        previous: CIImage,
        current: CIImage,
        motion: Similarity,
        context: CIContext
    ) throws -> Double {
        let extent = current.extent
        guard extent.width > 4, extent.height > 4 else {
            throw ResidualComputationError.failed(
                String(format: "image extent %.1f×%.1f is too small", extent.width, extent.height)
            )
        }

        let warpedPrevious = previous
            .clampedToExtent()
            .transformed(by: motion.ciTransform(size: extent.size))
            .cropped(to: extent)

        guard let diffFilter = CIFilter(name: "CIDifferenceBlendMode") else {
            throw ResidualComputationError.failed("CIDifferenceBlendMode filter unavailable")
        }
        diffFilter.setValue(warpedPrevious, forKey: kCIInputImageKey)
        diffFilter.setValue(current, forKey: kCIInputBackgroundImageKey)
        guard let diffImage = diffFilter.outputImage else {
            throw ResidualComputationError.failed("CIDifferenceBlendMode produced nil outputImage")
        }

        // Measure over the central 84%×84% window so clamped border pixels from normal shake do not inflate residual.
        let insetX = floor(extent.width * 0.08)
        let insetY = floor(extent.height * 0.08)
        let roi = extent.insetBy(dx: insetX, dy: insetY)
        let sampleRect = roi.width >= 2 && roi.height >= 2 ? roi : extent

        guard let avgFilter = CIFilter(name: "CIAreaAverage") else {
            throw ResidualComputationError.failed("CIAreaAverage filter unavailable")
        }
        avgFilter.setValue(diffImage, forKey: kCIInputImageKey)
        avgFilter.setValue(CIVector(cgRect: sampleRect), forKey: kCIInputExtentKey)
        guard let avgImage = avgFilter.outputImage else {
            throw ResidualComputationError.failed("CIAreaAverage produced nil outputImage")
        }

        let outBounds = avgImage.extent
        guard outBounds.width >= 1, outBounds.height >= 1, outBounds.minX.isFinite, outBounds.minY.isFinite else {
            throw ResidualComputationError.failed(
                String(format: "CIAreaAverage output bounds invalid (%.1f, %.1f, %.1f×%.1f)",
                       outBounds.minX, outBounds.minY, outBounds.width, outBounds.height)
            )
        }

        // CIContext.render(_:toBitmap:...) reports no error. The averaged image of opaque frames has
        // alpha > 0, so alpha still 0 afterwards means nothing was rendered.
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(
            avgImage,
            toBitmap: &pixel,
            rowBytes: 4,
            bounds: CGRect(x: outBounds.minX, y: outBounds.minY, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: nil
        )

        guard pixel[3] > 0 else {
            throw ResidualComputationError.failed("CIAreaAverage render produced no output (alpha 0)")
        }
        let luma = 0.2126 * Double(pixel[0]) + 0.7152 * Double(pixel[1]) + 0.0722 * Double(pixel[2])
        let residual = min(1.0, max(0.0, luma / 255.0))
        guard residual.isFinite else {
            throw ResidualComputationError.failed("computed residual is non-finite")
        }
        return residual
    }

    // MARK: - Orientation & Scaling Helpers

    /// Derives `CGImagePropertyOrientation` from a quarter-turn (optionally mirrored) `AVAssetTrack.preferredTransform`
    /// validated by `Probe.probe`.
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

    private static func scaleDisplayCIImage(_ image: CIImage, toWidth width: Int, height: Int) -> CIImage {
        let srcExtent = image.extent
        guard srcExtent.width > 0, srcExtent.height > 0 else { return image }
        let sx = CGFloat(width) / srcExtent.width
        let sy = CGFloat(height) / srcExtent.height
        let targetRect = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        return image
            .samplingLinear()
            .transformed(by: CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY))
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .cropped(to: targetRect)
    }

    private static func makeEvenDimension(_ raw: Double) -> Int {
        max(2, Int((raw / 2.0).rounded()) * 2)
    }

    // MARK: - Cut Statistics

    private static func isCutOutlier(
        score: Double,
        history: [Double],
        measuredResidual: Double?,
        registrationFailed: Bool
    ) -> Bool {
        // A frame the tracker still lines up with the previous one is the same shot, however different it scores.
        // (Fast motion or motion blur alone can triple the feature distance.)
        guard score >= minFeatureCutDistance,
              registrationFailed || (measuredResidual ?? 0.0) > maxValidResidual else { return false }
        if history.isEmpty {
            return score >= 0.65
        }
        let med = median(of: history)
        if history.count < 3 {
            return score > max(0.50, (featureOutlierMultiplier + 0.5) * med)
        }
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
