public enum CutEditor {
    public static func markCut(at frame: Int, in sidecar: inout Sidecar) {
        guard frame > 0, frame < sidecar.frames.count else { return }

        if sidecar.detectedCuts.contains(frame) {
            sidecar.cutsRemoved.removeAll { $0 == frame }
        } else if !sidecar.cutsAdded.contains(frame) {
            sidecar.cutsAdded.append(frame)
        }
        sidecar.cutsAdded.sort()
        sidecar.cutsRemoved.sort()
    }

    public static func removeCut(at frame: Int, in sidecar: inout Sidecar) {
        guard frame > 0, frame < sidecar.frames.count else { return }

        sidecar.cutsAdded.removeAll { $0 == frame }
        if sidecar.detectedCuts.contains(frame) && !sidecar.cutsRemoved.contains(frame) {
            sidecar.cutsRemoved.append(frame)
        }
        sidecar.cutsAdded.sort()
        sidecar.cutsRemoved.sort()
    }

    public static func frameIndex(nearest seconds: Double, in sidecar: Sidecar) -> Int? {
        guard !sidecar.frames.isEmpty else { return nil }
        var nearestIndex = 0
        var nearestDistance = abs(sidecar.frames[0].time - seconds)
        for index in sidecar.frames.indices.dropFirst() {
            let distance = abs(sidecar.frames[index].time - seconds)
            if distance < nearestDistance {
                nearestIndex = index
                nearestDistance = distance
            }
        }
        return nearestIndex
    }
}
