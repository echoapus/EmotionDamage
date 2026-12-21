import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import Testing
@testable import StabCore

private final class M2Workspace {
    let dir: URL
    private var extraDirs: [URL] = []

    init() throws {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("StabCoreM2Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        self.dir = d
    }

    func makeClip(_ options: SyntheticClip.Options = SyntheticClip.Options()) throws -> URL {
        let url = try SyntheticClip.generate(options: options)
        extraDirs.append(url.deletingLastPathComponent())
        return url
    }

    func cleanup() {
        for d in extraDirs {
            try? FileManager.default.removeItem(at: d)
        }
        try? FileManager.default.removeItem(at: dir)
    }
}

private func withM2Workspace(_ body: (M2Workspace) async throws -> Void) async throws {
    let ws = try M2Workspace()
    defer { ws.cleanup() }
    try await body(ws)
}

private final class CancellableExportTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Error>?
    private var cancelRequested = false

    func set(_ t: Task<Void, Error>) {
        lock.lock()
        task = t
        let shouldCancel = cancelRequested
        lock.unlock()
        if shouldCancel {
            t.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelRequested = true
        let t = task
        lock.unlock()
        t?.cancel()
    }
}

private struct SampleTiming: Equatable {
    let pts: CMTime
    let duration: CMTime
}

private func readVideoPTS(_ url: URL) async throws -> (pts: [CMTime], trackDuration: Double, naturalSize: CGSize, transform: CGAffineTransform) {
    let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let track = try #require(tracks.first)
    let timeRange = try await track.load(.timeRange)
    let naturalSize = try await track.load(.naturalSize)
    let transform = try await track.load(.preferredTransform)

    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
        track: track,
        outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
    )
    output.alwaysCopiesSampleData = false
    reader.add(output)
    try #require(reader.startReading())

    var ptsList: [CMTime] = []
    while let sb = output.copyNextSampleBuffer() {
        ptsList.append(CMSampleBufferGetPresentationTimeStamp(sb))
    }
    #expect(reader.status == .completed)
    return (ptsList, CMTimeGetSeconds(timeRange.duration), naturalSize, transform)
}

private func readCompressedAudioTimings(_ url: URL) async throws -> [[SampleTiming]] {
    let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    var result: [[SampleTiming]] = []

    for track in audioTracks {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        try #require(reader.startReading())

        var timings: [SampleTiming] = []
        while let sb = output.copyNextSampleBuffer() {
            let numSamples = CMSampleBufferGetNumSamples(sb)
            guard numSamples > 0 else { continue }

            var needed: CMItemCount = 0
            CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: 0, arrayToFill: nil, entriesNeededOut: &needed)
            if needed > 0 {
                var infos = Array(repeating: CMSampleTimingInfo(), count: Int(needed))
                let status = CMSampleBufferGetSampleTimingInfoArray(
                    sb,
                    entryCount: needed,
                    arrayToFill: &infos,
                    entriesNeededOut: &needed
                )
                if status == noErr {
                    if infos.count == 1 && numSamples > 1 && infos[0].duration.isNumeric && infos[0].duration.value > 0 {
                        for k in 0..<numSamples {
                            let stepOffset = CMTimeMultiply(infos[0].duration, multiplier: Int32(k))
                            let p = CMTimeAdd(infos[0].presentationTimeStamp, stepOffset)
                            timings.append(SampleTiming(pts: p, duration: infos[0].duration))
                        }
                    } else {
                        for info in infos {
                            timings.append(SampleTiming(pts: info.presentationTimeStamp, duration: info.duration))
                        }
                    }
                    continue
                }
            }
            timings.append(
                SampleTiming(
                    pts: CMSampleBufferGetPresentationTimeStamp(sb),
                    duration: CMSampleBufferGetDuration(sb)
                )
            )
        }
        #expect(reader.status == .completed)
        result.append(timings)
    }

    return result
}

private func meanMotionMagnitude(_ frames: [FrameMotion]) -> Double {
    let valid = frames.dropFirst().filter { !$0.failed }
    guard !valid.isEmpty else { return 0 }
    let sum = valid.reduce(0.0) { acc, frame in
        acc + hypot(frame.motion.tx, frame.motion.ty) + abs(frame.motion.rotation) + abs(frame.motion.logScale)
    }
    return sum / Double(valid.count)
}

@Test func identityPlanExportPreservesVideoFrameCountAndAACAudioTimings() async throws {
    try await withM2Workspace { ws in
        let sourceURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 36,
                audio: .aac(channels: 2)
            )
        )

        let probe = try await Probe.probe(sourceURL)
        let srcVideo = try await readVideoPTS(sourceURL)
        let srcAudio = try await readCompressedAudioTimings(sourceURL)
        try #require(srcVideo.pts.count == 36)
        try #require(srcAudio.count == 1)
        try #require(!srcAudio[0].isEmpty)

        let identityPlan = CorrectionPlan(
            transforms: Array(repeating: .identity, count: srcVideo.pts.count),
            requiredCropPercent: 0,
            clampedFrames: []
        )
        let asset = AVURLAsset(url: sourceURL)
        let composition = try await StabilizationComposition.make(
            asset: asset,
            probe: probe,
            times: srcVideo.pts.map(CMTimeGetSeconds),
            plan: identityPlan,
            resampling: .bicubic
        )

        let destURL = Exporter.defaultDestination(for: sourceURL, codec: .h264)
        try await Exporter.export(
            source: sourceURL,
            probe: probe,
            composition: composition,
            codec: .h264,
            to: destURL
        )

        #expect(FileManager.default.fileExists(atPath: destURL.path))

        let outVideo = try await readVideoPTS(destURL)
        let outAudio = try await readCompressedAudioTimings(destURL)

        #expect(outVideo.pts.count == srcVideo.pts.count)
        #expect(outAudio.count == srcAudio.count)

        let oneFrameTolerance = (1.0 / probe.nominalFrameRate) + 0.005
        #expect(abs(outVideo.trackDuration - srcVideo.trackDuration) <= oneFrameTolerance)

        try #require(outAudio.first?.count == srcAudio.first?.count)
        for (idx, (srcSample, outSample)) in zip(srcAudio[0], outAudio[0]).enumerated() {
            let ptsDiff = abs(CMTimeGetSeconds(srcSample.pts) - CMTimeGetSeconds(outSample.pts))
            let durDiff = abs(CMTimeGetSeconds(srcSample.duration) - CMTimeGetSeconds(outSample.duration))
            #expect(ptsDiff <= 1e-5, "Audio packet \(idx) PTS mismatch: \(srcSample.pts) vs \(outSample.pts)")
            #expect(durDiff <= 1e-5, "Audio packet \(idx) duration mismatch: \(srcSample.duration) vs \(outSample.duration)")
        }
    }
}

@Test func vfrClipExportPreservesSourceVideoPTSWithinOneMillisecond() async throws {
    try await withM2Workspace { ws in
        // Irregular VFR intervals alternating 20 ms, 45 ms, 18 ms, 52 ms (~29.6 fps average).
        let tickValues: [CMTimeValue] = [
            0, 120, 390, 498, 810, 930, 1212, 1320, 1632, 1752, 2022, 2142, 2448, 2580, 2838
        ]
        let vfrPTS = tickValues.map { CMTime(value: $0, timescale: 6000) }

        let sourceURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                framePTS: vfrPTS,
                perFrameMotion: { i in Similarity(tx: (i % 2 == 0) ? 0.005 : -0.005) }
            )
        )

        let probe = try await Probe.probe(sourceURL)
        let srcVideo = try await readVideoPTS(sourceURL)
        try #require(srcVideo.pts.count == vfrPTS.count)

        let identityPlan = CorrectionPlan(
            transforms: Array(repeating: .identity, count: srcVideo.pts.count),
            requiredCropPercent: 0,
            clampedFrames: []
        )
        let composition = try await StabilizationComposition.make(
            asset: AVURLAsset(url: sourceURL),
            probe: probe,
            times: srcVideo.pts.map(CMTimeGetSeconds),
            plan: identityPlan,
            resampling: .bicubic
        )

        let destURL = Exporter.defaultDestination(for: sourceURL, codec: .hevc)
        try await Exporter.export(
            source: sourceURL,
            probe: probe,
            composition: composition,
            codec: .hevc,
            to: destURL
        )

        let outVideo = try await readVideoPTS(destURL)
        try #require(outVideo.pts.count == srcVideo.pts.count)

        for (i, (srcT, outT)) in zip(srcVideo.pts, outVideo.pts).enumerated() {
            let diffSeconds = abs(CMTimeGetSeconds(outT) - CMTimeGetSeconds(srcT))
            #expect(
                diffSeconds <= 0.001,
                "Frame \(i) VFR PTS mismatch: output \(CMTimeGetSeconds(outT)) s vs source \(CMTimeGetSeconds(srcT)) s"
            )
        }
    }
}

@Test func portraitClipExportsUprightWithDisplayNaturalSizeAndIdentityTransform() async throws {
    try await withM2Workspace { ws in
        let portraitTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)
        let sourceURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 15,
                perFrameMotion: { _ in Similarity(tx: 0.004, ty: -0.003) },
                preferredTransform: portraitTransform
            )
        )

        let srcProbe = try await Probe.probe(sourceURL)
        #expect(srcProbe.naturalSize == CGSize(width: 640, height: 360))
        #expect(srcProbe.displaySize == CGSize(width: 360, height: 640))

        let srcVideo = try await readVideoPTS(sourceURL)
        let plan = CorrectionPlan(
            transforms: Array(repeating: .identity, count: srcVideo.pts.count),
            requiredCropPercent: 0,
            clampedFrames: []
        )
        let composition = try await StabilizationComposition.make(
            asset: AVURLAsset(url: sourceURL),
            probe: srcProbe,
            times: srcVideo.pts.map(CMTimeGetSeconds),
            plan: plan,
            resampling: .bicubic
        )

        let destURL = Exporter.defaultDestination(for: sourceURL, codec: .h264)
        try await Exporter.export(
            source: sourceURL,
            probe: srcProbe,
            composition: composition,
            codec: .h264,
            to: destURL
        )

        let outVideo = try await readVideoPTS(destURL)
        #expect(outVideo.naturalSize == srcProbe.displaySize)
        #expect(outVideo.transform == .identity)

        let outProbe = try await Probe.probe(destURL)
        #expect(outProbe.naturalSize == CGSize(width: 360, height: 640))
        #expect(outProbe.displaySize == CGSize(width: 360, height: 640))
        #expect(outProbe.preferredTransform == .identity)
    }
}

@Test func lockModeStabilizationGreatlyReducesMeasuredJitter() async throws {
    try await withM2Workspace { ws in
        func targetPose(_ frame: Int) -> Similarity {
            guard frame > 0 else { return .identity }
            let t = Double(frame)
            return Similarity(
                tx: 0.016 * sin(1.7 * t),
                ty: -0.014 * cos(1.3 * t) + 0.014,
                rotation: 0.012 * sin(1.1 * t),
                logScale: 0.0
            )
        }

        let sourceURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 30,
                perFrameMotion: { i in
                    targetPose(i).composed(after: targetPose(i - 1).inverse)
                }
            )
        )

        let inProbe = try await Probe.probe(sourceURL)
        let inAnalysis = try await Analyzer.analyze(sourceURL, probe: inProbe, longEdge: 640)
        try #require(inAnalysis.frames.count == 30)

        let validInputFrames = inAnalysis.frames.dropFirst().filter { !$0.failed && $0.motion != .identity }
        let visionReason = inAnalysis.frames.first(where: \.failed)?.failureReason ?? "no valid motion"
        #expect(!validInputFrames.isEmpty, "Vision registration unavailable: \(visionReason)")
        guard !validInputFrames.isEmpty else { return }

        let inputMeanMotion = meanMotionMagnitude(inAnalysis.frames)
        #expect(inputMeanMotion > 0.01)

        let aspectRatio = Double(inProbe.displaySize.width / inProbe.displaySize.height)
        let settings = StabilizationSettings(
            smoothingSeconds: 1.0,
            mode: .lock,
            cropPercent: 12.0,
            resampling: .bicubic
        )
        // VERIFY: confirm Codex's M2 TrajectoryPlanner.plan signature matches (frames:cuts:frameRate:aspectRatio:settings:) with aspectRatio: Double.
        let plan = TrajectoryPlanner.plan(
            frames: inAnalysis.frames,
            cuts: inAnalysis.detectedCuts,
            frameRate: inProbe.nominalFrameRate,
            aspectRatio: aspectRatio,
            settings: settings
        )

        let composition = try await StabilizationComposition.make(
            asset: AVURLAsset(url: sourceURL),
            probe: inProbe,
            times: inAnalysis.frames.map(\.time),
            plan: plan,
            resampling: .bicubic
        )

        let destURL = Exporter.defaultDestination(for: sourceURL, codec: .hevc)
        try await Exporter.export(
            source: sourceURL,
            probe: inProbe,
            composition: composition,
            codec: .hevc,
            to: destURL
        )

        let outProbe = try await Probe.probe(destURL)
        let outAnalysis = try await Analyzer.analyze(destURL, probe: outProbe, longEdge: 640)
        try #require(outAnalysis.frames.count == 30)

        let outputMeanMotion = meanMotionMagnitude(outAnalysis.frames)
        #expect(
            outputMeanMotion < inputMeanMotion * 0.35,
            "Expected stabilized mean |motion| (\(outputMeanMotion)) << input mean |motion| (\(inputMeanMotion))"
        )
    }
}

@Test func exporterRejectsHDRToH264TenBitToH264AndExistingOrSourceDestination() async throws {
    try await withM2Workspace { ws in
        let sourceURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 320, height: 180),
                fps: 30,
                frameCount: 8
            )
        )
        let baseProbe = try await Probe.probe(sourceURL)
        let composition = try await StabilizationComposition.make(
            asset: AVURLAsset(url: sourceURL),
            probe: baseProbe,
            times: (0..<8).map { Double($0) / 30.0 },
            plan: CorrectionPlan(transforms: Array(repeating: .identity, count: 8), requiredCropPercent: 0, clampedFrames: []),
            resampling: .bilinear
        )

        // 1. HDR source + .h264 -> rejected, no file created.
        var hdrProbe = baseProbe
        hdrProbe.isHDR = true
        hdrProbe.bitsPerComponent = 10
        hdrProbe.colorPrimaries = AVVideoColorPrimaries_ITU_R_2020
        hdrProbe.transferFunction = AVVideoTransferFunction_ITU_R_2100_HLG
        hdrProbe.yCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_2020

        let hdrDest = ws.dir.appendingPathComponent("hdr_h264_out.mov")
        do {
            try await Exporter.export(
                source: sourceURL,
                probe: hdrProbe,
                composition: composition,
                codec: .h264,
                to: hdrDest
            )
            Issue.record("Expected HDR + .h264 export to throw StabilizeError.rejected.")
        } catch let error as StabilizeError {
            if case .rejected(let msg) = error {
                #expect(msg.contains("HDR"))
            } else {
                Issue.record("Expected .rejected for HDR + .h264, got \(error)")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: hdrDest.path))
        #expect(!FileManager.default.fileExists(atPath: Exporter.makePartialURL(for: hdrDest).path))

        // 2. 10-bit SDR source + .h264 -> rejected, no file created.
        var tenBitProbe = baseProbe
        tenBitProbe.bitsPerComponent = 10
        tenBitProbe.isHDR = false
        let tenBitDest = ws.dir.appendingPathComponent("tenbit_h264_out.mov")
        do {
            try await Exporter.export(
                source: sourceURL,
                probe: tenBitProbe,
                composition: composition,
                codec: .h264,
                to: tenBitDest
            )
            Issue.record("Expected 10-bit + .h264 export to throw StabilizeError.rejected.")
        } catch let error as StabilizeError {
            if case .rejected = error {
                // expected
            } else {
                Issue.record("Expected .rejected for 10-bit + .h264, got \(error)")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: tenBitDest.path))

        // 3. Existing destination -> rejected, existing file untouched.
        let existingDest = ws.dir.appendingPathComponent("already_there.mov")
        let marker = Data("keep-me".utf8)
        try marker.write(to: existingDest)
        do {
            try await Exporter.export(
                source: sourceURL,
                probe: baseProbe,
                composition: composition,
                codec: .hevc,
                to: existingDest
            )
            Issue.record("Expected existing destination to throw StabilizeError.rejected.")
        } catch let error as StabilizeError {
            if case .rejected = error {
                // expected
            } else {
                Issue.record("Expected .rejected for existing destination, got \(error)")
            }
        }
        #expect((try? Data(contentsOf: existingDest)) == marker)

        // 4. Destination equal to source -> rejected.
        do {
            try await Exporter.export(
                source: sourceURL,
                probe: baseProbe,
                composition: composition,
                codec: .hevc,
                to: sourceURL
            )
            Issue.record("Expected destination == source to throw StabilizeError.rejected.")
        } catch let error as StabilizeError {
            if case .rejected = error {
                // expected
            } else {
                Issue.record("Expected .rejected for destination == source, got \(error)")
            }
        }
    }
}

@Test func cancellingExportMidStreamThrowsCancelledAndCleansUpPartialFile() async throws {
    try await withM2Workspace { ws in
        let sourceURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 60,
                perFrameMotion: { _ in Similarity(tx: 0.004) },
                audio: .aac(channels: 2)
            )
        )
        let probe = try await Probe.probe(sourceURL)
        let composition = try await StabilizationComposition.make(
            asset: AVURLAsset(url: sourceURL),
            probe: probe,
            times: (0..<60).map { Double($0) / 30.0 },
            plan: CorrectionPlan(transforms: Array(repeating: .identity, count: 60), requiredCropPercent: 0, clampedFrames: []),
            resampling: .bicubic
        )

        let destURL = ws.dir.appendingPathComponent("cancelled_export.mov")
        let partialURL = Exporter.makePartialURL(for: destURL)

        let box = CancellableExportTaskBox()
        let task = Task<Void, Error> {
            try await Exporter.export(
                source: sourceURL,
                probe: probe,
                composition: composition,
                codec: .h264,
                to: destURL
            ) { fraction in
                if fraction > 0 {
                    box.cancel()
                }
            }
        }
        box.set(task)

        do {
            try await task.value
            Issue.record("Expected cancelled export task to throw StabilizeError.cancelled.")
        } catch let error as StabilizeError {
            #expect(error == .cancelled)
        } catch {
            Issue.record("Expected StabilizeError.cancelled, got \(error)")
        }

        #expect(!FileManager.default.fileExists(atPath: destURL.path))
        #expect(!FileManager.default.fileExists(atPath: partialURL.path))

        let remainingItems = try FileManager.default.contentsOfDirectory(atPath: ws.dir.path)
        #expect(remainingItems.isEmpty, "Expected no partial or destination files in export directory, found: \(remainingItems)")
    }
}

@Test func defaultDestinationNeverReturnsAnExistingPathAndRespectsContainerRules() async throws {
    try await withM2Workspace { ws in
        let srcMP4 = ws.dir.appendingPathComponent("holiday.mp4")
        try Data("src".utf8).write(to: srcMP4)

        let d1 = Exporter.defaultDestination(for: srcMP4, codec: .hevc)
        #expect(d1.lastPathComponent == "holiday_stabilized.mp4")
        #expect(!FileManager.default.fileExists(atPath: d1.path))

        try Data("taken1".utf8).write(to: d1)
        let d2 = Exporter.defaultDestination(for: srcMP4, codec: .hevc)
        #expect(d2.lastPathComponent == "holiday_stabilized 2.mp4")
        #expect(!FileManager.default.fileExists(atPath: d2.path))

        try Data("taken2".utf8).write(to: d2)
        let d3 = Exporter.defaultDestination(for: srcMP4, codec: .hevc)
        #expect(d3.lastPathComponent == "holiday_stabilized 3.mp4")
        #expect(!FileManager.default.fileExists(atPath: d3.path))

        // ProRes always uses .mov even when source is .mp4 or .m4v.
        let proresDest = Exporter.defaultDestination(for: srcMP4, codec: .prores422)
        #expect(proresDest.lastPathComponent == "holiday_stabilized.mov")
        #expect(!FileManager.default.fileExists(atPath: proresDest.path))

        // m4v preserved for non-ProRes; unknown extension defaults to .mov.
        let srcM4V = ws.dir.appendingPathComponent("clip.m4v")
        #expect(Exporter.defaultDestination(for: srcM4V, codec: .h264).lastPathComponent == "clip_stabilized.m4v")

        let srcOther = ws.dir.appendingPathComponent("clip.mts")
        #expect(Exporter.defaultDestination(for: srcOther, codec: .h264).lastPathComponent == "clip_stabilized.mov")
    }
}

@Test func bicubicAndLanczosKernelsCompileAndIntegerTranslationMatchesSourcePixels() throws {
    let loaded = try CIKernel.kernels(withMetalString: Resampler.metalSource)
    #expect(loaded.count >= 2)
    #expect(loaded.contains(where: { $0.name == "bicubicResample" }))
    #expect(loaded.contains(where: { $0.name == "lanczosResample" }))

    let width = 32
    let height = 24
    let extent = CGRect(x: 0, y: 0, width: width, height: height)
    let rowBytes = width * 4

    var srcPixels = [UInt8](repeating: 255, count: height * rowBytes)
    for r in 0..<height {
        for c in 0..<width {
            let idx = r * rowBytes + c * 4
            srcPixels[idx + 0] = UInt8((c * 7 + r * 3) & 0xFF)
            srcPixels[idx + 1] = UInt8((c * 5 + r * 11 + 40) & 0xFF)
            srcPixels[idx + 2] = UInt8((((c ^ r) * 13) + 17) & 0xFF)
            srcPixels[idx + 3] = 255
        }
    }

    let ciContext = CIContext(options: [
        .workingColorSpace: NSNull(),
        .outputColorSpace: NSNull()
    ])
    let srcImage = CIImage(
        bitmapData: Data(srcPixels),
        bytesPerRow: rowBytes,
        size: CGSize(width: width, height: height),
        format: .RGBA8,
        colorSpace: nil
    )

    var refPixels = [UInt8](repeating: 0, count: height * rowBytes)
    ciContext.render(srcImage, toBitmap: &refPixels, rowBytes: rowBytes, bounds: extent, format: .RGBA8, colorSpace: nil)

    // 1. Non-trivial affine warp (subpixel translation + rotation + zoom) renders cleanly without crashing.
    let generalTransform = Similarity(tx: 0.03, ty: -0.02, rotation: 0.05, logScale: log(1.08))
        .ciTransform(size: extent.size)
    for mode in Resampling.allCases {
        let warped = Resampler.apply(srcImage, transform: generalTransform, outputExtent: extent, mode: mode)
        var warpedBytes = [UInt8](repeating: 0, count: height * rowBytes)
        ciContext.render(warped, toBitmap: &warpedBytes, rowBytes: rowBytes, bounds: extent, format: .RGBA8, colorSpace: nil)
        #expect(warpedBytes[3] == 255, "Mode \(mode) rendered empty alpha")
    }

    // 2. Pure integer pixel translation reproduces source pixels within 1/255 (<= 1 code value in 8-bit) for all three modes.
    let dx = 5
    let dy = -3
    let integerShift = CGAffineTransform(translationX: CGFloat(dx), y: CGFloat(dy))

    for mode in Resampling.allCases {
        let shifted = Resampler.apply(srcImage, transform: integerShift, outputExtent: extent, mode: mode)
        var outPixels = [UInt8](repeating: 0, count: height * rowBytes)
        ciContext.render(shifted, toBitmap: &outPixels, rowBytes: rowBytes, bounds: extent, format: .RGBA8, colorSpace: nil)

        // In toBitmap top-down row coordinates (row = height - 1 - y_ci), CI shift (+dx, +dy) maps
        // source (c - dx, r + dy) -> destination (c, r).
        for r in 0..<height {
            let srcR = r + dy
            guard (0..<height).contains(srcR) else { continue }
            for c in 0..<width {
                let srcC = c - dx
                guard (0..<width).contains(srcC) else { continue }

                let dstIdx = r * rowBytes + c * 4
                let srcIdx = srcR * rowBytes + srcC * 4
                for channel in 0..<4 {
                    let diff = abs(Int(outPixels[dstIdx + channel]) - Int(refPixels[srcIdx + channel]))
                    #expect(
                        diff <= 1,
                        "Mode \(mode) pixel (\(c),\(r)) ch \(channel) differed by \(diff)/255 (\(outPixels[dstIdx + channel]) vs \(refPixels[srcIdx + channel]))"
                    )
                }
            }
        }
    }
}
