import Foundation
import CoreGraphics
import Testing
@testable import StabCore

private func close(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ eps: Double = 1e-9) -> Bool {
    abs(a.x - b.x) < eps && abs(a.y - b.y) < eps
}

private let sample = Similarity(tx: 0.03, ty: -0.02, rotation: 0.05, logScale: log(1.04))
private let points: [SIMD2<Double>] = [[0, 0], [0.4, 0.2], [-0.7, 0.5], [0.2, -0.45]]

@Test func composeMatchesSequentialApply() {
    let other = Similarity(tx: -0.1, ty: 0.07, rotation: -0.2, logScale: log(0.9))
    for p in points {
        #expect(close(sample.composed(after: other).apply(p), sample.apply(other.apply(p))))
    }
}

@Test func inverseRoundTrips() {
    for p in points {
        #expect(close(sample.inverse.apply(sample.apply(p)), p))
    }
}

@Test func ciTransformMatchesNormalizedApply() {
    let size = CGSize(width: 1920, height: 1080)
    let t = sample.ciTransform(size: size)
    for p in points {
        // normalized -> pixel (origin bottom-left, y up)
        let px = CGPoint(x: p.x * 1080 + 960, y: p.y * 1080 + 540)
        let q = sample.apply(p)
        let expected = CGPoint(x: q.x * 1080 + 960, y: q.y * 1080 + 540)
        let got = px.applying(t)
        #expect(abs(got.x - expected.x) < 1e-6 && abs(got.y - expected.y) < 1e-6)
    }
}

@Test func fitRecoversKnownSimilarity() throws {
    let dst = points.map(sample.apply)
    let fit = try #require(SimilarityFit.fit(from: points, to: dst))
    #expect(abs(fit.tx - sample.tx) < 1e-9)
    #expect(abs(fit.ty - sample.ty) < 1e-9)
    #expect(abs(fit.rotation - sample.rotation) < 1e-9)
    #expect(abs(fit.logScale - sample.logScale) < 1e-9)
}

@Test func fitRejectsDegenerateInput() {
    #expect(SimilarityFit.fit(from: [[1, 1], [1, 1]], to: [[0, 0], [2, 2]]) == nil)
    #expect(SimilarityFit.fit(from: [[1, 1]], to: [[0, 0]]) == nil)
}

@Test func effectiveCutsApplyManualEdits() {
    let fp = Fingerprint(fileSize: 1, modificationTime: 0, headHash: "", tailHash: "")
    let analysis = AnalysisResult(frames: [], detectedCuts: [10, 50], analysisWidth: 960, analysisHeight: 540)
    let sidecar = Sidecar(fingerprint: fp, analysis: analysis, nominalFrameRate: 30,
                          cutsAdded: [30], cutsRemoved: [50])
    #expect(sidecar.effectiveCuts == [10, 30])
}
