import AVFoundation
import CoreGraphics
import Foundation
import Testing
@testable import StabCore

private final class TestWorkspace {
    let dir: URL
    private var clipDirs: [URL] = []

    init() throws {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("StabCoreAGYTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        self.dir = d
    }

    func makeClip(_ options: SyntheticClip.Options = SyntheticClip.Options()) throws -> URL {
        let url = try SyntheticClip.generate(options: options)
        clipDirs.append(url.deletingLastPathComponent())
        return url
    }

    func cleanup() {
        for clipDir in clipDirs {
            try? FileManager.default.removeItem(at: clipDir)
        }
        try? FileManager.default.removeItem(at: dir)
    }
}

private func withWorkspace(_ body: (TestWorkspace) async throws -> Void) async throws {
    let ws = try TestWorkspace()
    defer { ws.cleanup() }
    try await body(ws)
}

private final class CancellableTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<AnalysisResult, Error>?
    private var cancelRequested = false

    func set(_ t: Task<AnalysisResult, Error>) {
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

/// Ensures Vision registration actually ran and produced non-identity motion (excluding frame 0 and identity cut frames).
private func assertVisionAvailable(_ result: AnalysisResult) -> Bool {
    let validNonIdentity = result.frames.dropFirst().filter { !$0.failed && $0.motion != .identity }
    let hasMotion = !validNonIdentity.isEmpty
    let reason = result.frames.first(where: \.failed)?.failureReason
        ?? "0 frames had failed == false with non-identity motion"
    #expect(hasMotion, "Vision homographic registration unavailable or produced no valid motion on this machine: \(reason)")
    return hasMotion
}

@Test func recoversKnownTranslationRotationAndScaleWithCorrectSign() async throws {
    try await withWorkspace { ws in
        let expected = Similarity(
            tx: 0.015,
            ty: -0.011,
            rotation: 0.016,
            logScale: log(1.012)
        )
        let clipURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 14,
                perFrameMotion: { _ in expected }
            )
        )

        let probe = try await Probe.probe(clipURL)
        let analysis = try await Analyzer.analyze(clipURL, probe: probe, longEdge: 640)

        try #require(analysis.frames.count == 14)
        #expect(analysis.frames[0].motion == .identity)
        #expect(analysis.detectedCuts.isEmpty)

        guard assertVisionAvailable(analysis) else { return }

        let validFrames = analysis.frames.dropFirst().filter { !$0.failed }
        #expect(validFrames.count >= 11)

        for (offset, frame) in analysis.frames.enumerated().dropFirst() where !frame.failed {
            // Explicit sign checks (RFP §9 coordinate system verification)
            #expect(frame.motion.tx > 0, "Frame \(offset) tx sign mismatch: got \(frame.motion.tx)")
            #expect(frame.motion.ty < 0, "Frame \(offset) ty sign mismatch: got \(frame.motion.ty)")
            #expect(frame.motion.rotation > 0, "Frame \(offset) rotation sign mismatch: got \(frame.motion.rotation)")
            #expect(frame.motion.logScale > 0, "Frame \(offset) logScale sign mismatch: got \(frame.motion.logScale)")

            // Magnitude tolerance checks
            #expect(abs(frame.motion.tx - expected.tx) < 0.005, "Frame \(offset) tx: \(frame.motion.tx) vs \(expected.tx)")
            #expect(abs(frame.motion.ty - expected.ty) < 0.005, "Frame \(offset) ty: \(frame.motion.ty) vs \(expected.ty)")
            #expect(abs(frame.motion.rotation - expected.rotation) < 0.006, "Frame \(offset) rot: \(frame.motion.rotation) vs \(expected.rotation)")
            #expect(abs(frame.motion.logScale - expected.logScale) < 0.006, "Frame \(offset) scale: \(frame.motion.logScale) vs \(expected.logScale)")
            #expect(frame.residual < 0.12)
        }
    }
}

@Test func rotatedPortraitClipSwapsDisplaySizeAndRecoversDisplayMotion() async throws {
    try await withWorkspace { ws in
        // Standard QuickTime 90° clockwise portrait transform for a stored 640x360 track -> 360x640 display.
        let portraitTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)
        let expected = Similarity(
            tx: -0.014,
            ty: 0.013,
            rotation: -0.015,
            logScale: log(0.990)
        )

        let clipURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 12,
                perFrameMotion: { _ in expected },
                preferredTransform: portraitTransform
            )
        )

        let probe = try await Probe.probe(clipURL)
        #expect(probe.naturalSize == CGSize(width: 640, height: 360))
        #expect(probe.displaySize == CGSize(width: 360, height: 640))

        let analysis = try await Analyzer.analyze(clipURL, probe: probe, longEdge: 640)
        #expect(analysis.analysisWidth == 360)
        #expect(analysis.analysisHeight == 640)
        try #require(analysis.frames.count == 12)

        guard assertVisionAvailable(analysis) else { return }

        let validFrames = analysis.frames.dropFirst().filter { !$0.failed }
        #expect(validFrames.count >= 9)

        for (offset, frame) in analysis.frames.enumerated().dropFirst() where !frame.failed {
            #expect(frame.motion.tx < 0, "Portrait frame \(offset) tx sign mismatch: \(frame.motion.tx)")
            #expect(frame.motion.ty > 0, "Portrait frame \(offset) ty sign mismatch: \(frame.motion.ty)")
            #expect(frame.motion.rotation < 0, "Portrait frame \(offset) rotation sign mismatch: \(frame.motion.rotation)")
            #expect(frame.motion.logScale < 0, "Portrait frame \(offset) logScale sign mismatch: \(frame.motion.logScale)")

            #expect(abs(frame.motion.tx - expected.tx) < 0.006)
            #expect(abs(frame.motion.ty - expected.ty) < 0.006)
            #expect(abs(frame.motion.rotation - expected.rotation) < 0.007)
            #expect(abs(frame.motion.logScale - expected.logScale) < 0.007)
        }
    }
}

@Test func hardCutAtFrameKIsDetectedAndResetsShotMotion() async throws {
    try await withWorkspace { ws in
        let cutFrame = 15
        let gentleDrift = Similarity(tx: 0.006, ty: 0.004, rotation: 0.003, logScale: 0)

        let clipURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 30,
                perFrameMotion: { _ in gentleDrift },
                cutAtFrame: cutFrame
            )
        )

        let probe = try await Probe.probe(clipURL)
        let analysis = try await Analyzer.analyze(clipURL, probe: probe, longEdge: 640)

        try #require(analysis.frames.count == 30)
        guard assertVisionAvailable(analysis) else { return }

        #expect(
            analysis.detectedCuts.contains(cutFrame),
            "Expected frame \(cutFrame) in detectedCuts, got \(analysis.detectedCuts)"
        )
        try #require(analysis.frames.indices.contains(cutFrame))
        #expect(analysis.frames[cutFrame].motion == .identity)
        #expect(!analysis.frames[cutFrame].failed)

        // Ensure tracking recovers cleanly on the shot after the cut.
        try #require(analysis.frames.indices.contains(cutFrame + 1))
        let postCut = analysis.frames[cutFrame + 1]
        #expect(!postCut.failed)
        #expect(abs(postCut.motion.tx - gentleDrift.tx) < 0.006)
    }
}

@Test func twoHardCutsAreDetectedWithAtMostTwoExtraFalsePositives() async throws {
    try await withWorkspace { ws in
        let cut1 = 15
        let cut2 = 30
        let gentleDrift = Similarity(tx: 0.006, ty: -0.004, rotation: 0.003, logScale: 0)

        let clipURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 45,
                perFrameMotion: { _ in gentleDrift },
                cutsAtFrames: [cut1, cut2]
            )
        )

        let probe = try await Probe.probe(clipURL)
        let analysis = try await Analyzer.analyze(clipURL, probe: probe, longEdge: 640)

        try #require(analysis.frames.count == 45)
        guard assertVisionAvailable(analysis) else { return }

        #expect(
            analysis.detectedCuts.contains(cut1),
            "Expected first cut \(cut1) in detectedCuts, got \(analysis.detectedCuts)"
        )
        #expect(
            analysis.detectedCuts.contains(cut2),
            "Expected second cut \(cut2) in detectedCuts, got \(analysis.detectedCuts)"
        )

        let extraCuts = Set(analysis.detectedCuts).subtracting([cut1, cut2])
        #expect(
            extraCuts.count <= 2,
            "Expected no more than 2 false-positive cuts, got \(extraCuts.sorted()) (all cuts: \(analysis.detectedCuts))"
        )

        try #require(analysis.frames.indices.contains(cut1))
        try #require(analysis.frames.indices.contains(cut2))
        #expect(analysis.frames[cut1].motion == .identity)
        #expect(analysis.frames[cut2].motion == .identity)
    }
}

@Test func cancellingAnalysisTaskThrowsCancelled() async throws {
    try await withWorkspace { ws in
        let clipURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 45,
                perFrameMotion: { _ in Similarity(tx: 0.005, ty: 0.003) }
            )
        )
        let probe = try await Probe.probe(clipURL)

        let box = CancellableTaskBox()
        let task = Task<AnalysisResult, Error> {
            try await Analyzer.analyze(clipURL, probe: probe, longEdge: 640) { progressValue in
                if progressValue > 0 {
                    box.cancel()
                }
            }
        }
        box.set(task)

        do {
            _ = try await task.value
            Issue.record("Expected cancelled analysis task to throw StabilizeError.cancelled.")
        } catch let error as StabilizeError {
            #expect(error == .cancelled)
        } catch {
            Issue.record("Expected StabilizeError.cancelled, got \(error)")
        }
    }
}

@Test func downscalingMatchesRequestedLongEdgeAndDisplayAspectRatio() async throws {
    try await withWorkspace { ws in
        let landscapeURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 6,
                perFrameMotion: { _ in Similarity(tx: 0.005) }
            )
        )
        let landscapeProbe = try await Probe.probe(landscapeURL)

        let landscapeEven = try await Analyzer.analyze(landscapeURL, probe: landscapeProbe, longEdge: 320)
        try #require(landscapeEven.frames.count == 6)
        #expect(landscapeEven.analysisWidth == 320)
        #expect(landscapeEven.analysisHeight == 180)

        // Odd short-edge aspect ratio (240 * 360 / 640 = 135) exercises Core Image fallback scaling.
        let landscapeOdd = try await Analyzer.analyze(landscapeURL, probe: landscapeProbe, longEdge: 240)
        try #require(landscapeOdd.frames.count == 6)
        #expect(landscapeOdd.analysisWidth == 240)
        #expect(landscapeOdd.analysisHeight == 135)

        // Portrait 90° CW (display 360x640, aspect 9:16) downscaled to longEdge 320 -> 180x320.
        let portraitTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)
        let portraitURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 6,
                perFrameMotion: { _ in Similarity(ty: -0.005) },
                preferredTransform: portraitTransform
            )
        )
        let portraitProbe = try await Probe.probe(portraitURL)
        #expect(portraitProbe.displaySize == CGSize(width: 360, height: 640))

        let portraitScaled = try await Analyzer.analyze(portraitURL, probe: portraitProbe, longEdge: 320)
        try #require(portraitScaled.frames.count == 6)
        #expect(portraitScaled.analysisWidth == 180)
        #expect(portraitScaled.analysisHeight == 320)
    }
}

@Test func fingerprintIsStableAndChangesWhenFileChanges() async throws {
    try await withWorkspace { ws in
        let sourceShortURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 320, height: 180),
                fps: 30,
                frameCount: 45,
                perFrameMotion: { _ in Similarity(tx: 0.005) }
            )
        )
        let workingURL = ws.dir.appendingPathComponent("fingerprint-working.mov")
        try FileManager.default.copyItem(at: sourceShortURL, to: workingURL)

        let fp1 = try await Fingerprinter.fingerprint(workingURL)
        let fp2 = try await Fingerprinter.fingerprint(workingURL)

        #expect(fp1 == fp2)
        #expect(fp1.fileSize > 0)
        #expect(fp1.modificationTime > 0)
        #expect(fp1.headHash.count == 64)
        #expect(fp1.headHash == fp1.tailHash) // 1.5s clip (< 3s) hashes whole clip for both

        // Replace workingURL contents with a longer clip (> 3s) containing a cut so head and tail samples differ.
        let sourceLongURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 320, height: 180),
                fps: 30,
                frameCount: 120,
                perFrameMotion: { _ in Similarity(tx: -0.008, ty: 0.004) },
                cutAtFrame: 60
            )
        )
        try Data(contentsOf: sourceLongURL).write(to: workingURL, options: .atomic)

        let fpChanged = try await Fingerprinter.fingerprint(workingURL)
        #expect(fpChanged != fp1)
        #expect(fpChanged.headHash != fp1.headHash)
        #expect(fpChanged.headHash != fpChanged.tailHash)
    }
}

@Test func probeRejectsNonVideoNonQuarterTurnAndReportsValidClipAndAudioTracks() async throws {
    try await withWorkspace { ws in
        let bogusURL = ws.dir.appendingPathComponent("bogus.mov")
        try Data("not a QuickTime movie".utf8).write(to: bogusURL)

        do {
            _ = try await Probe.probe(bogusURL)
            Issue.record("Expected Probe.probe to reject a non-video file.")
        } catch let error as StabilizeError {
            switch error {
            case .rejected(let reason):
                #expect(!reason.isEmpty)
            default:
                Issue.record("Expected StabilizeError.rejected, got \(error)")
            }
        }

        // Non-quarter-turn preferredTransform (30°) must be rejected.
        let nonQuarterTurnURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 320, height: 180),
                fps: 30,
                frameCount: 6,
                preferredTransform: CGAffineTransform(rotationAngle: .pi / 6.0)
            )
        )
        do {
            _ = try await Probe.probe(nonQuarterTurnURL)
            Issue.record("Expected Probe.probe to reject a non-quarter-turn preferredTransform.")
        } catch let error as StabilizeError {
            switch error {
            case .rejected(let reason):
                #expect(reason.lowercased().contains("rotat"), "rejection should name the rotation, got: \(reason)")
            default:
                Issue.record("Expected StabilizeError.rejected for non-quarter-turn transform, got \(error)")
            }
        }

        let validURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 30,
                audio: .aac(channels: 2)
            )
        )

        let result = try await Probe.probe(validURL)
        #expect(result.videoCodec == "avc1")
        #expect(result.naturalSize == CGSize(width: 640, height: 360))
        #expect(result.displaySize == CGSize(width: 640, height: 360))
        #expect(abs(result.nominalFrameRate - 30.0) < 1.0)
        #expect(abs(result.durationSeconds - 1.0) < 0.15)
        #expect(result.bitsPerComponent == 8)
        #expect(!result.isHDR)

        try #require(result.audioTracks.count == 1)
        let audio = try #require(result.audioTracks.first)
        #expect(audio.codec == "aac ")
        #expect(audio.channels == 2)
        #expect(audio.canPassThrough)
        #expect(audio.note == nil)
    }
}
