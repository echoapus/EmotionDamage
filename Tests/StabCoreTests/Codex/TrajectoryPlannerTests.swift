import Foundation
import Testing
@testable import StabCore

private let frameRate = 30.0
private let landscape = 16.0 / 9.0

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

private func borderless(_ transform: Similarity, aspectRatio: Double) -> Bool {
    let inverse = transform.inverse
    for x in [-aspectRatio / 2, aspectRatio / 2] {
        for y in [-0.5, 0.5] {
            let point = inverse.apply(SIMD2(x, y))
            if abs(point.x) > aspectRatio / 2 + 1e-9 || abs(point.y) > 0.5 + 1e-9 { return false }
        }
    }
    return true
}

@Test func smoothPreservesPanAndRemovesTranslationRotationAndScaleJitter() {
    let input = frames(count: 450)
    let plan = TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: frameRate,
                                      aspectRatio: landscape,
                                      settings: StabilizationSettings(smoothingSeconds: 1, cropPercent: 20))
    let corrected = path(plan, input)
    let interior = 150..<300 // the path eases into and out of a pan at the ends of a shot
    let txSteps = interior.dropLast().map { corrected[$0 + 1].tx - corrected[$0].tx }
    #expect(txSteps.reduce(0, +) / Double(txSteps.count) > 0.002375)
    #expect(txSteps.reduce(0, +) / Double(txSteps.count) < 0.002625)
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
                                      aspectRatio: landscape,
                                      settings: StabilizationSettings(mode: .lock, cropPercent: 20))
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
            let expected = Similarity(logScale: log(1.25)).composed(after: mean)
            #expect(abs(corrected[i].tx - expected.tx) < 1e-10)
            #expect(abs(corrected[i].ty - expected.ty) < 1e-10)
            #expect(abs(corrected[i].rotation - expected.rotation) < 1e-10)
            #expect(abs(corrected[i].logScale - expected.logScale) < 1e-10)
        }
    }
}

@Test func cutsPreventLaterFramesAffectingEarlierFrames() {
    let original = frames(count: 100, cut: 50)
    let changed = frames(count: 100, cut: 50, changedAfterCut: true)
    let settings = StabilizationSettings(smoothingSeconds: 1, cropPercent: 20)
    let first = TrajectoryPlanner.plan(frames: original, cuts: [50], frameRate: frameRate, aspectRatio: landscape, settings: settings)
    let second = TrajectoryPlanner.plan(frames: changed, cuts: [50], frameRate: frameRate, aspectRatio: landscape, settings: settings)
    for i in 0..<50 { #expect(first.transforms[i] == second.transforms[i]) }

    var changedBefore = original
    changedBefore[49].motion = Similarity(tx: 10)
    let third = TrajectoryPlanner.plan(frames: changedBefore, cuts: [50], frameRate: frameRate, aspectRatio: landscape, settings: settings)
    for i in 50..<100 { #expect(first.transforms[i] == third.transforms[i]) }

    var changedAtCut = original
    changedAtCut[50].motion = Similarity(tx: 10)
    let fourth = TrajectoryPlanner.plan(frames: changedAtCut, cuts: [50], frameRate: frameRate, aspectRatio: landscape, settings: settings)
    for i in 50..<100 { #expect(first.transforms[i] == fourth.transforms[i]) }
}

@Test func emptySingleAndCropCases() {
    let noCropSettings = StabilizationSettings(smoothingSeconds: 1, cropPercent: 0)
    #expect(TrajectoryPlanner.plan(frames: [], cuts: [], frameRate: 30, aspectRatio: landscape, settings: noCropSettings).transforms.isEmpty)
    let one = [FrameMotion(time: 0, motion: Similarity(tx: 1), residual: 0, cutScore: 0)]
    #expect(TrajectoryPlanner.plan(frames: one, cuts: [], frameRate: 30, aspectRatio: landscape, settings: noCropSettings).transforms == [.identity])

    let input = frames(count: 3)
    let lowCrop = TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: 30,
                                         aspectRatio: landscape,
                                         settings: StabilizationSettings(mode: .lock, cropPercent: 5))
    let crop = TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: 30,
                                      aspectRatio: landscape,
                                      settings: StabilizationSettings(mode: .lock, cropPercent: 10))
    // Both crops are above the required crop, so only the zoom differs: 10% vs 5% is a ratio of 0.95/0.9.
    #expect(lowCrop.clampedFrames.isEmpty && crop.clampedFrames.isEmpty)
    for i in input.indices {
        let zoom = Similarity(logScale: log(0.95 / 0.9)).composed(after: lowCrop.transforms[i])
        #expect(abs(crop.transforms[i].tx - zoom.tx) < 1e-12)
        #expect(abs(crop.transforms[i].ty - zoom.ty) < 1e-12)
        #expect(abs(crop.transforms[i].rotation - zoom.rotation) < 1e-12)
        #expect(abs(crop.transforms[i].logScale - zoom.logScale) < 1e-12)
    }
}

@Test func requiredCropForVerticalTranslationIsAnalytical() {
    let input = [
        // Frame 0's motion is ignored (shot start); frame 1 moves 0.06, so Lock corrections are ±0.03.
        FrameMotion(time: 0, motion: .identity, residual: 0, cutScore: 0),
        FrameMotion(time: 1, motion: Similarity(ty: 0.06), residual: 0, cutScore: 0)
    ]
    let plan = TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: 30,
                                      aspectRatio: landscape,
                                      settings: StabilizationSettings(mode: .lock, cropPercent: 6))
    #expect(abs(plan.requiredCropPercent - 6) < 0.05)
}

@Test func rotationRequiresCrop() {
    let input = (0..<3).map {
        FrameMotion(time: Double($0), motion: Similarity(rotation: 2 * .pi / 180), residual: 0, cutScore: 0)
    }
    let plan = TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: 30,
                                      aspectRatio: landscape,
                                      settings: StabilizationSettings(mode: .lock, cropPercent: 0))
    #expect(plan.requiredCropPercent > 5)
    #expect(plan.requiredCropPercent < 7)
}

@Test func insufficientCropClampsAndKeepsCornersInside() {
    let input = (0..<3).map { FrameMotion(time: Double($0), motion: Similarity(tx: 0.1), residual: 0, cutScore: 0) }
    let noCrop = TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: 30,
                                        aspectRatio: landscape,
                                        settings: StabilizationSettings(mode: .lock, cropPercent: 0))
    #expect(noCrop.clampedFrames == [0, 2])
    for transform in noCrop.transforms { #expect(borderless(transform, aspectRatio: landscape)) }

    let enoughCrop = TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: 30,
                                            aspectRatio: landscape,
                                            settings: StabilizationSettings(mode: .lock, cropPercent: 20))
    #expect(enoughCrop.clampedFrames.isEmpty)

    let partialCrop = TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: 30,
                                             aspectRatio: landscape,
                                             settings: StabilizationSettings(mode: .lock, cropPercent: 5))
    #expect(partialCrop.clampedFrames == [0, 2])
    #expect(abs(partialCrop.transforms[0].tx) > 1e-6)
    #expect(abs(partialCrop.transforms[0].tx) < abs(enoughCrop.transforms[0].tx))
}

@Test func portraitAndLandscapeNeedDifferentCrop() {
    let input = [
        // Frame 0's motion is ignored (shot start); frame 1 moves 0.06, so Lock corrections are ±0.03.
        FrameMotion(time: 0, motion: .identity, residual: 0, cutScore: 0),
        FrameMotion(time: 1, motion: Similarity(tx: 0.06), residual: 0, cutScore: 0)
    ]
    let landscapePlan = TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: 30,
                                               aspectRatio: landscape,
                                               settings: StabilizationSettings(mode: .lock))
    let portraitPlan = TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: 30,
                                              aspectRatio: 9.0 / 16.0,
                                              settings: StabilizationSettings(mode: .lock))
    #expect(portraitPlan.requiredCropPercent > landscapePlan.requiredCropPercent)
}

@Test func smoothStaysInsideATightCropWithoutClampingOrJumps() {
    // A 4 s sway of ±0.06 does not fit in a 5% crop (±0.044): the path must follow part of it, gently.
    func sway(_ i: Int) -> Double { 0.06 * sin(2 * .pi * Double(i) / (4 * frameRate)) }
    let input = (0..<360).map {
        FrameMotion(time: Double($0) / frameRate, motion: Similarity(tx: $0 == 0 ? 0 : sway($0) - sway($0 - 1)),
                    residual: 0, cutScore: 0)
    }
    func plan(_ seconds: Double, crop: Double) -> CorrectionPlan {
        TrajectoryPlanner.plan(frames: input, cuts: [], frameRate: frameRate, aspectRatio: landscape,
                               settings: StabilizationSettings(smoothingSeconds: seconds, cropPercent: crop))
    }
    func travel(_ plan: CorrectionPlan) -> Double {
        let x = path(plan, input).map(\.tx)
        return zip(x, x.dropFirst()).reduce(0) { $0 + abs($1.1 - $1.0) }
    }
    let tight = plan(3, crop: 5)
    #expect(tight.clampedFrames.isEmpty)
    for transform in tight.transforms { #expect(borderless(transform, aspectRatio: landscape)) }
    let x = path(tight, input).map(\.tx)
    for i in 2..<x.count { #expect(abs(x[i] - 2 * x[i - 1] + x[i - 2]) < 0.001) }

    #expect(travel(plan(3, crop: 15)) < 0.01)  // enough crop and smoothing: completely still
    #expect(travel(plan(0.1, crop: 15)) > 0.5) // little smoothing: the sway (0.72 in all) is followed
    #expect(plan(3, crop: 0).transforms.allSatisfy { $0 == .identity })
}
