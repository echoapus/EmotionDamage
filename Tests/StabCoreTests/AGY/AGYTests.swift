import AVFoundation
import CoreGraphics
import Foundation
import Testing
@testable import StabCore

private func withTempDir(_ body: (URL) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("StabCoreAGYTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try await body(dir)
}

/// Ensures Vision registration actually ran instead of crashing or silently passing when Vision lacks Metal/ANE on a VM.
private func assertVisionAvailable(_ result: AnalysisResult) -> Bool {
    let tracked = result.frames.dropFirst()
    let allFailed = !tracked.isEmpty && tracked.allSatisfy(\.failed)
    let reason = tracked.first(where: \.failed)?.failureReason ?? "unknown Vision error"
    #expect(!allFailed, "Vision homographic registration failed on every frame on this machine: \(reason)")
    return !allFailed
}

@Test func recoversKnownTranslationRotationAndScaleWithCorrectSign() async throws {
    try await withTempDir { dir in
        let expected = Similarity(
            tx: 0.015,
            ty: -0.011,
            rotation: 0.016,
            logScale: log(1.012)
        )
        let clipURL = try SyntheticClip.generate(
            at: dir.appendingPathComponent("motion.mov"),
            options: SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 14,
                perFrameMotion: { _ in expected }
            )
        )

        let probe = try await Probe.probe(clipURL)
        let analysis = try await Analyzer.analyze(clipURL, probe: probe, longEdge: 640)

        #expect(analysis.frames.count == 14)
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
    try await withTempDir { dir in
        // Standard QuickTime 90° clockwise portrait transform for a stored 640x360 track -> 360x640 display.
        let portraitTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)
        let expected = Similarity(
            tx: -0.014,
            ty: 0.013,
            rotation: -0.015,
            logScale: log(0.990)
        )

        let clipURL = try SyntheticClip.generate(
            at: dir.appendingPathComponent("portrait.mov"),
            options: SyntheticClip.Options(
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
        #expect(analysis.frames.count == 12)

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
    try await withTempDir { dir in
        let cutFrame = 15
        let gentleDrift = Similarity(tx: 0.006, ty: 0.004, rotation: 0.003, logScale: 0)

        let clipURL = try SyntheticClip.generate(
            at: dir.appendingPathComponent("hardcut.mov"),
            options: SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 30,
                perFrameMotion: { _ in gentleDrift },
                cutAtFrame: cutFrame
            )
        )

        let probe = try await Probe.probe(clipURL)
        let analysis = try await Analyzer.analyze(clipURL, probe: probe, longEdge: 640)

        #expect(analysis.frames.count == 30)
        guard assertVisionAvailable(analysis) else { return }

        #expect(analysis.detectedCuts.contains(cutFrame), "Expected frame \(cutFrame) in detectedCuts, got \(analysis.detectedCuts)")
        #expect(analysis.frames[cutFrame].motion == .identity)
        #expect(!analysis.frames[cutFrame].failed)

        // Ensure tracking recovers cleanly on the shot after the cut.
        if cutFrame + 1 < analysis.frames.count {
            let postCut = analysis.frames[cutFrame + 1]
            #expect(!postCut.failed)
            #expect(abs(postCut.motion.tx - gentleDrift.tx) < 0.006)
        }
    }
}

@Test func fingerprintIsStableAndChangesWhenFileChanges() async throws {
    try await withTempDir { dir in
        let clipURL = dir.appendingPathComponent("fingerprint.mov")
        try SyntheticClip.generate(
            at: clipURL,
            options: SyntheticClip.Options(
                size: CGSize(width: 320, height: 180),
                fps: 30,
                frameCount: 45,
                perFrameMotion: { _ in Similarity(tx: 0.005) }
            )
        )

        let fp1 = try await Fingerprinter.fingerprint(clipURL)
        let fp2 = try await Fingerprinter.fingerprint(clipURL)

        #expect(fp1 == fp2)
        #expect(fp1.fileSize > 0)
        #expect(fp1.modificationTime > 0)
        #expect(fp1.headHash.count == 64)
        #expect(fp1.headHash == fp1.tailHash) // 1.5s clip (< 3s) hashes whole clip for both

        // Overwrite with longer clip (> 3s) containing a cut so head and tail samples differ.
        try SyntheticClip.generate(
            at: clipURL,
            options: SyntheticClip.Options(
                size: CGSize(width: 320, height: 180),
                fps: 30,
                frameCount: 120,
                perFrameMotion: { _ in Similarity(tx: -0.008, ty: 0.004) },
                cutAtFrame: 60
            )
        )

        let fpChanged = try await Fingerprinter.fingerprint(clipURL)
        #expect(fpChanged != fp1)
        #expect(fpChanged.headHash != fp1.headHash)
        #expect(fpChanged.headHash != fpChanged.tailHash)
    }
}

@Test func probeRejectsNonVideoAndReportsValidClipAndAudioTracks() async throws {
    try await withTempDir { dir in
        let bogusURL = dir.appendingPathComponent("bogus.mov")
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

        let validURL = try SyntheticClip.generate(
            at: dir.appendingPathComponent("with-audio.mov"),
            options: SyntheticClip.Options(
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

        #expect(result.audioTracks.count == 1)
        if let audio = result.audioTracks.first {
            #expect(audio.codec == "aac ")
            #expect(audio.channels == 2)
            #expect(audio.canPassThrough)
            #expect(audio.note == nil)
        }
    }
}
