import Foundation
import Testing
import simd
@testable import StabCore

private let camera = Similarity(tx: 0.01, ty: -0.006, rotation: 0.004, logScale: 0.002)

/// Grid points moved by `camera`, except the left part of the frame, which moves on its own.
private func matches(foregroundShare: Double) -> (from: [SIMD2<Double>], to: [SIMD2<Double>]) {
    var from: [SIMD2<Double>] = [], to: [SIMD2<Double>] = []
    for row in 0..<18 {
        for column in 0..<32 {
            let p = SIMD2((Double(column) + 0.5) / 18 - 32.0 / 36, (Double(row) + 0.5) / 18 - 0.5)
            let isForeground = Double(column) < 32 * foregroundShare
            from.append(p)
            to.append(isForeground ? p + SIMD2(-0.03, 0.02 * sin(Double(row))) : camera.apply(p))
        }
    }
    return (from, to)
}

@Test func movingForegroundDoesNotBendTheCameraMotion() throws {
    let (from, to) = matches(foregroundShare: 0.4)
    let m = try #require(PointTracker.robustFit(from: from, to: to))
    #expect(abs(m.tx - camera.tx) < 1e-4)
    #expect(abs(m.ty - camera.ty) < 1e-4)
    #expect(abs(m.rotation - camera.rotation) < 1e-4)
    #expect(abs(m.logScale - camera.logScale) < 1e-4)
}

@Test func unrelatedPointsGiveNoMotion() {
    let (from, _) = matches(foregroundShare: 0)
    let scattered = from.indices.map { from[($0 * 211) % from.count] }
    #expect(PointTracker.robustFit(from: from, to: scattered) == nil)
}
