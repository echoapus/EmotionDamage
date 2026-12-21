import Foundation
import Testing
@testable import StabCore

private let frameRate = 30.0

private func frames(count: Int, cut: Int? = nil, changedAfterCut: Bool = false) -> [FrameMotion] {
    (0..<count).map { i in
        let previous = Double(i - 1)
        let jitter = 0.01 * sin(2 * .pi * 2 * Double(i) / frameRate)
        let previousJitter = i == 0 ? 0 : 0.01 * sin(2 * .pi * 2 * previous / frameRate)
        let rotation = 0.02 * sin(2 * .pi * 2 * Double(i) / frameRate)
        let previousRotation = i == 0 ? 0 : 0.02 * sin(2 * .pi * 2 * previous / frameRate)
        let scale = 0.03 * sin(2 * .pi * 2 * Double(i) / frameRate)
        let previousScale = i == 0 ? 0 : 0.03 * sin(2 * .pi * 2 * previous / frameRate)
        let altered = changedAfterCut && cut.map { i >= $0 } == true ? 0.5 : 0
        return FrameMotion(time: Double(i) / frameRate,
                           motion: Similarity(tx: 0.002, ty: jitter - previousJitter,
                                              rotation: rotation - previousRotation,
                                              logScale: scale - previousScale + altered),
                           residual: 0, cutScore: 0)
    }
}

private func path(_ plan: CorrectionPlan, _ raw: [FrameMotion], _ cuts: [Int] = []) -> [Similarity] {
    var result = [Similarity](repeating: .identity, count: raw.count)
    var camera = [Similarity](repeating: .identity, count: raw.count)
    var start = 0
    let boundaries = Set(cuts.filter { $0 > 0 && $0 < raw.count })
    for end in (1...raw.count).filter({ $0 == raw.count || boundaries.contains($0) }) {
        for i in start..<end {
            camera[i] = i == start ? .identity : raw[i].motion.composed(after: camera[i - 1])
            result[i] = plan.transforms[i].composed(after: camera[i])
        }
        start = end
    }
    return result
}

private func detrendedAmplitude(_ values: [Double]) -> Double {
    let center = Double(values.count - 1) / 2
    let x = values.indices.map { Double($0) - center }
    let mean = values.reduce(0, +) / Double(values.count)
    let slope = zip(x, values).reduce(0) { $0 + $1.0 * ($1.1 - mean) }
        / x.reduce(0) { $0 + $1 * $1 }
    let residuals = zip(x, values).map { $1 - (mean + slope * $0) }
    return residuals.max()! - residuals.min()!
}

@Test func smoothPreservesPanAndRemovesTranslationRotationAndScaleJitter() {
    let input = frames(count: 300)
    let plan = TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: frameRate,
                                      settings: StabilizationSettings(smoothingSeconds: 1, cropPercent: 0))
    let corrected = path(plan, input)
    let interior = 60..<240
    let txSteps = interior.dropLast().map { corrected[$0 + 1].tx - corrected[$0].tx }
    #expect(txSteps.reduce(0, +) / Double(txSteps.count) > 0.0019)
    #expect(txSteps.reduce(0, +) / Double(txSteps.count) < 0.0021)
    let txAmplitude = detrendedAmplitude(interior.map { corrected[$0].tx })
    let tyAmplitude = detrendedAmplitude(interior.map { corrected[$0].ty })
    let rotationAmplitude = detrendedAmplitude(interior.map { corrected[$0].rotation })
    let scaleAmplitude = detrendedAmplitude(interior.map { corrected[$0].logScale })
    #expect(txAmplitude < 0.002)
    #expect(tyAmplitude < 0.002)
    #expect(rotationAmplitude < 0.004)
    #expect(scaleAmplitude < 0.006)
}

@Test func lockMakesEachShotConstant() {
    let input = frames(count: 80)
    let cuts = [40]
    let plan = TrajectoryPlanner.plan(frames: input, cuts: cuts, frameRate: frameRate,
                                      settings: StabilizationSettings(mode: .lock, cropPercent: 0))
    let corrected = path(plan, input, cuts)
    for (start, end) in zip([0] + cuts, cuts + [input.count]) {
        var raw = [Similarity](repeating: .identity, count: end - start)
        for i in 1..<raw.count {
            raw[i] = input[start + i].motion.composed(after: raw[i - 1])
        }
        let mean = Similarity(tx: raw.reduce(0) { $0 + $1.tx } / Double(raw.count),
                              ty: raw.reduce(0) { $0 + $1.ty } / Double(raw.count),
                              rotation: raw.reduce(0) { $0 + $1.rotation } / Double(raw.count),
                              logScale: raw.reduce(0) { $0 + $1.logScale } / Double(raw.count))
        for i in start..<end {
            #expect(abs(corrected[i].tx - mean.tx) < 1e-10)
            #expect(abs(corrected[i].ty - mean.ty) < 1e-10)
            #expect(abs(corrected[i].rotation - mean.rotation) < 1e-10)
            #expect(abs(corrected[i].logScale - mean.logScale) < 1e-10)
        }
    }
}

@Test func cutsPreventLaterFramesAffectingEarlierFrames() {
    let original = frames(count: 100, cut: 50)
    let changed = frames(count: 100, cut: 50, changedAfterCut: true)
    let settings = StabilizationSettings(smoothingSeconds: 1, cropPercent: 0)
    let first = TrajectoryPlanner.plan(frames: original, cuts: [50], frameRate: frameRate, settings: settings)
    let second = TrajectoryPlanner.plan(frames: changed, cuts: [50], frameRate: frameRate, settings: settings)
    for i in 0..<50 { #expect(first.transforms[i] == second.transforms[i]) }

    var changedBefore = original
    changedBefore[49].motion = Similarity(tx: 10)
    let third = TrajectoryPlanner.plan(frames: changedBefore, cuts: [50], frameRate: frameRate, settings: settings)
    for i in 50..<100 { #expect(first.transforms[i] == third.transforms[i]) }

    var changedAtCut = original
    changedAtCut[50].motion = Similarity(tx: 10)
    let fourth = TrajectoryPlanner.plan(frames: changedAtCut, cuts: [50], frameRate: frameRate, settings: settings)
    for i in 50..<100 { #expect(first.transforms[i] == fourth.transforms[i]) }
}

@Test func emptySingleAndCropCases() {
    let settings = StabilizationSettings(smoothingSeconds: 1, cropPercent: 0)
    #expect(TrajectoryPlanner.plan(frames: [], cuts: [], frameRate: 30, settings: settings).transforms.isEmpty)
    let one = [FrameMotion(time: 0, motion: Similarity(tx: 1), residual: 0, cutScore: 0)]
    #expect(TrajectoryPlanner.plan(frames: one, cuts: [], frameRate: 30, settings: settings).transforms == [.identity])

    let input = frames(count: 3)
    let noCrop = TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: 30, settings: settings)
    let crop = TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: 30,
                                      settings: StabilizationSettings(smoothingSeconds: 1, cropPercent: 10))
    for i in input.indices {
        let zoom = Similarity(logScale: log(1 / 0.9)).composed(after: noCrop.transforms[i])
        #expect(abs(crop.transforms[i].tx - zoom.tx) < 1e-12)
        #expect(abs(crop.transforms[i].ty - zoom.ty) < 1e-12)
        #expect(abs(crop.transforms[i].rotation - zoom.rotation) < 1e-12)
        #expect(abs(crop.transforms[i].logScale - zoom.logScale) < 1e-12)
    }
}
