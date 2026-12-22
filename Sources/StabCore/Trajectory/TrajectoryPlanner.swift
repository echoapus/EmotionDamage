import Foundation

public enum TrajectoryPlanner {
    public static func plan(frames: [FrameMotion], cuts: [Int], frameRate: Double,
                            aspectRatio: Double,
                            settings: StabilizationSettings) -> CorrectionPlan {
        guard !frames.isEmpty else {
            return CorrectionPlan(transforms: [], requiredCropPercent: 0, clampedFrames: [])
        }

        let boundaries = Set(cuts.filter { $0 > 0 && $0 < frames.count })
        let crop = min(max(settings.cropPercent, StabilizationSettings.cropRange.lowerBound),
                       StabilizationSettings.cropRange.upperBound)
        let zoom = 1 / (1 - crop / 100)
        var corrections = [Similarity](repeating: .identity, count: frames.count)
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
                // ×4 is tuned on handheld clips: the default 1 s holds still through sways of up to 4 s.
                smoothed = L1Path.solve(raw, crop: crop / 100, aspectRatio: aspectRatio,
                                        frameRate: frameRate, holdSeconds: 4 * seconds)
            }

            for i in shot.indices {
                corrections[start + i] = smoothed[i].composed(after: raw[i].inverse)
            }
            start = end
        }

        let neededCrop = corrections.map { requiredCrop(for: $0, aspectRatio: aspectRatio) }.max() ?? 0
        var clampedFrames: [Int] = []
        for i in corrections.indices where !borderless(corrections[i], crop: crop, aspectRatio: aspectRatio) {
            var lower = 0.0
            var upper = 1.0
            for _ in 0..<40 {
                let alpha = (lower + upper) / 2
                if borderless(scaled(corrections[i], by: alpha), crop: crop, aspectRatio: aspectRatio) {
                    lower = alpha
                } else {
                    upper = alpha
                }
            }
            corrections[i] = scaled(corrections[i], by: lower)
            clampedFrames.append(i)
        }

        let transforms = corrections.map { Similarity(logScale: log(zoom)).composed(after: $0) }
        return CorrectionPlan(transforms: transforms, requiredCropPercent: neededCrop,
                              clampedFrames: clampedFrames)
    }

    private static func requiredCrop(for correction: Similarity, aspectRatio: Double) -> Double {
        guard !borderless(correction, crop: 0, aspectRatio: aspectRatio) else { return 0 }
        guard borderless(correction, crop: 20, aspectRatio: aspectRatio) else { return 20 }
        var lower = 0.0
        var upper = 20.0
        for _ in 0..<40 {
            let crop = (lower + upper) / 2
            if borderless(correction, crop: crop, aspectRatio: aspectRatio) {
                upper = crop
            } else {
                lower = crop
            }
        }
        return upper
    }

    private static func borderless(_ correction: Similarity, crop: Double, aspectRatio: Double) -> Bool {
        let zoom = 1 / (1 - crop / 100)
        let transform = Similarity(logScale: log(zoom)).composed(after: correction).inverse
        let halfWidth = aspectRatio / 2
        for x in [-halfWidth, halfWidth] {
            for y in [-0.5, 0.5] {
                let point = transform.apply(SIMD2(x, y))
                if abs(point.x) > halfWidth + 1e-9 || abs(point.y) > 0.5 + 1e-9 {
                    return false
                }
            }
        }
        return true
    }

    private static func scaled(_ value: Similarity, by alpha: Double) -> Similarity {
        Similarity(tx: alpha * value.tx, ty: alpha * value.ty,
                   rotation: alpha * value.rotation, logScale: alpha * value.logScale)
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
}
