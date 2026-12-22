import Foundation

public enum AnalysisReport {
    public static func text(sidecar: Sidecar, plan: CorrectionPlan,
                            settings: StabilizationSettings) -> String {
        let failures = sidecar.frames.enumerated().compactMap { index, frame -> (Int, String)? in
            guard frame.failed else { return nil }
            return (index, normalize(frame.failureReason ?? "no reason recorded"))
        }
        var lines = [
            "Frame count: \(sidecar.frames.count)",
            "Analysis size: \(sidecar.analysisWidth)x\(sidecar.analysisHeight)",
            "Failed frames: \(failures.count)"
        ]
        lines.append(contentsOf: groupedFailures(failures))
        lines.append("Effective cuts: \(format(sidecar.effectiveCuts)) (manual additions: \(format(sidecar.cutsAdded)); manual removals: \(format(sidecar.cutsRemoved)))")
        lines.append(String(format: "%@: %.2f%%", settings.mode == .lock ? "Required crop" : "Crop used", plan.requiredCropPercent))
        lines.append(String(format: "Chosen crop: %.2f%%", clamped(settings.cropPercent)))
        lines.append(String(format: "Effective resolution kept: %.2f%%", 100 - clamped(settings.cropPercent)))
        lines.append("Clamped frames: \(format(plan.clampedFrames))")
        return lines.joined(separator: "\n")
    }

    private static func groupedFailures(_ failures: [(Int, String)]) -> [String] {
        guard !failures.isEmpty else { return [] }
        var groups: [[(Int, String)]] = []
        for failure in failures {
            if let last = groups.last, last.last!.0 + 1 == failure.0, last.last!.1 == failure.1 {
                groups[groups.count - 1].append(failure)
            } else {
                groups.append([failure])
            }
        }
        return groups.map { group in
            let first = group[0].0
            let last = group[group.count - 1].0
            let frames = first == last ? "frame \(first)" : "frames \(first)–\(last)"
            return "\(frames): \(group[0].1)"
        }
    }

    private static func normalize(_ reason: String) -> String {
        reason.split(separator: ";", omittingEmptySubsequences: false).map { part in
            let part = part.trimmingCharacters(in: .whitespaces)
            if let range = part.range(of: #"^frame [0-9]+: "#, options: .regularExpression) {
                return String(part[range.upperBound...])
            }
            return part
        }.joined(separator: "; ")
    }

    private static func format(_ frames: [Int]) -> String {
        guard !frames.isEmpty else { return "none" }
        var ranges: [(Int, Int)] = []
        for frame in frames.sorted() {
            if let last = ranges.last, frame <= last.1 + 1 {
                ranges[ranges.count - 1].1 = max(last.1, frame)
            } else {
                ranges.append((frame, frame))
            }
        }
        return ranges.map { $0.0 == $0.1 ? "\($0.0)" : "\($0.0)–\($0.1)" }.joined(separator: ", ")
    }

    private static func clamped(_ value: Double) -> Double {
        min(max(value, StabilizationSettings.cropRange.lowerBound),
            StabilizationSettings.cropRange.upperBound)
    }
}
