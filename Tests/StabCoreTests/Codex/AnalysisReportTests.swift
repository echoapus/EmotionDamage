import Foundation
import Testing
@testable import StabCore

@Test func reportListsFailuresGroupsRangesAndCropDetails() {
    let failures = [
        FrameMotion(time: 0, motion: .identity, residual: 0, cutScore: 0),
        FrameMotion(time: 1, motion: .identity, residual: 0, cutScore: 0, failed: true, failureReason: "insufficient features"),
        FrameMotion(time: 2, motion: .identity, residual: 0, cutScore: 0, failed: true, failureReason: "insufficient features"),
        FrameMotion(time: 3, motion: .identity, residual: 0, cutScore: 0, failed: true, failureReason: "blur"),
        FrameMotion(time: 4, motion: .identity, residual: 0, cutScore: 0)
    ]
    let analysis = AnalysisResult(frames: failures, detectedCuts: [2, 4], analysisWidth: 960, analysisHeight: 540)
    let sidecar = Sidecar(fingerprint: Fingerprint(fileSize: 1, modificationTime: 0, headHash: "h", tailHash: "t"),
                          analysis: analysis, nominalFrameRate: 30, cutsAdded: [6], cutsRemoved: [4])
    let plan = CorrectionPlan(transforms: Array(repeating: .identity, count: failures.count),
                              requiredCropPercent: 4, clampedFrames: [1, 2, 4])
    let report = AnalysisReport.text(sidecar: sidecar, plan: plan,
                                     settings: StabilizationSettings(cropPercent: 5))
    #expect(report.contains("frames 1–2: insufficient features"))
    #expect(report.contains("frame 3: blur"))
    #expect(report.contains("Effective cuts: 2, 6"))
    #expect(report.contains("Clamped frames: 1–2, 4"))
    #expect(report.contains("Effective resolution kept: 95.00%"))
}

@Test func reportStripsAnalyzerFramePrefixesBeforeGrouping() {
    let failures = [
        FrameMotion(time: 0, motion: .identity, residual: 0, cutScore: 0,
                    failed: true, failureReason: "frame 0: registration failed (degenerate homography); frame 0: residual 0.31 > 0.12"),
        FrameMotion(time: 1, motion: .identity, residual: 0, cutScore: 0,
                    failed: true, failureReason: "frame 1: registration failed (degenerate homography); frame 1: residual 0.31 > 0.12")
    ]
    let analysis = AnalysisResult(frames: failures, detectedCuts: [], analysisWidth: 10, analysisHeight: 10)
    let sidecar = Sidecar(fingerprint: Fingerprint(fileSize: 1, modificationTime: 0, headHash: "h", tailHash: "t"),
                          analysis: analysis, nominalFrameRate: 30)
    let plan = CorrectionPlan(transforms: [.identity, .identity], requiredCropPercent: 0, clampedFrames: [])
    let report = AnalysisReport.text(sidecar: sidecar, plan: plan, settings: StabilizationSettings())
    #expect(report.contains("frames 0–1: registration failed (degenerate homography); residual 0.31 > 0.12"))
    #expect(!report.contains("frame 0: frame 0:"))
}
