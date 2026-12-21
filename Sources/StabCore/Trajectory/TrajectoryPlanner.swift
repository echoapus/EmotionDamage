import Accelerate
import Foundation

public enum TrajectoryPlanner {
    public static func plan(frames: [FrameMotion], cuts: [Int], frameRate: Double,
                            settings: StabilizationSettings) -> CorrectionPlan {
        guard !frames.isEmpty else {
            return CorrectionPlan(transforms: [], requiredCropPercent: 0, clampedFrames: [])
        }

        let boundaries = Set(cuts.filter { $0 > 0 && $0 < frames.count })
        let crop = min(max(settings.cropPercent, StabilizationSettings.cropRange.lowerBound),
                       StabilizationSettings.cropRange.upperBound)
        let zoom = 1 / (1 - crop / 100)
        var transforms = [Similarity](repeating: .identity, count: frames.count)
        var start = 0

        for end in (1...frames.count).filter({ $0 == frames.count || boundaries.contains($0) }) {
            let shot = Array(frames[start..<end])
            let raw = trajectory(for: shot)
            let smoothed: [Similarity]
            if shot.count == 1 {
                smoothed = [.identity]
            } else if settings.mode == .lock {
                let mean = mean(of: raw)
                smoothed = Array(repeating: mean, count: shot.count)
            } else {
                let seconds = min(max(settings.smoothingSeconds, StabilizationSettings.smoothingRange.lowerBound),
                                  StabilizationSettings.smoothingRange.upperBound)
                let sigma = max(0.5, seconds / 2 * frameRate)
                smoothed = smooth(raw, sigma: sigma)
            }

            for i in shot.indices {
                let correction = smoothed[i].composed(after: raw[i].inverse)
                transforms[start + i] = Similarity(logScale: log(zoom)).composed(after: correction)
            }
            start = end
        }

        // M2: compute required crop and clamp transforms that exceed it.
        return CorrectionPlan(transforms: transforms, requiredCropPercent: 0, clampedFrames: [])
    }

    private static func trajectory(for shot: [FrameMotion]) -> [Similarity] {
        var result = [Similarity](repeating: .identity, count: shot.count)
        guard shot.count > 1 else { return result }
        for i in 1..<shot.count {
            result[i] = shot[i].motion.composed(after: result[i - 1])
            var rotation = result[i].rotation
            while rotation - result[i - 1].rotation > .pi { rotation -= 2 * .pi }
            while rotation - result[i - 1].rotation < -.pi { rotation += 2 * .pi }
            result[i].rotation = rotation
        }
        return result
    }

    private static func mean(of values: [Similarity]) -> Similarity {
        let count = Double(values.count)
        return Similarity(tx: values.reduce(0) { $0 + $1.tx } / count,
                          ty: values.reduce(0) { $0 + $1.ty } / count,
                          rotation: values.reduce(0) { $0 + $1.rotation } / count,
                          logScale: values.reduce(0) { $0 + $1.logScale } / count)
    }

    private static func smooth(_ values: [Similarity], sigma: Double) -> [Similarity] {
        let radius = Int(ceil(3 * sigma))
        let kernel = (-radius...radius).map { exp(-0.5 * pow(Double($0) / sigma, 2)) }
        let kernelSum = kernel.reduce(0, +)
        let normalized = kernel.map { $0 / kernelSum }

        func filter(_ value: (Similarity) -> Double) -> [Double] {
            let padded = (0..<(values.count + 2 * radius)).map { index in
                value(values[reflect(index - radius, count: values.count)])
            }
            var output = [Double](repeating: 0, count: values.count)
            vDSP.convolve(padded, withKernel: normalized, result: &output)
            return output
        }

        let tx = filter { $0.tx }, ty = filter { $0.ty }
        let rotation = filter { $0.rotation }, scale = filter { $0.logScale }
        return values.indices.map {
            Similarity(tx: tx[$0], ty: ty[$0], rotation: rotation[$0], logScale: scale[$0])
        }
    }

    private static func reflect(_ index: Int, count: Int) -> Int {
        guard count > 1 else { return 0 }
        var index = index
        while index < 0 || index >= count {
            index = index < 0 ? -index : 2 * count - 2 - index
        }
        return index
    }
}
