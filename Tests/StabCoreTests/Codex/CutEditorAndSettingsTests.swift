import Foundation
import Testing
@testable import StabCore

private func cutSidecar(frames: Int = 10, detectedCuts: [Int] = [2, 6],
                        cutsAdded: [Int] = [], cutsRemoved: [Int] = []) -> Sidecar {
    let analysis = AnalysisResult(
        frames: (0..<frames).map { FrameMotion(time: Double($0), motion: .identity, residual: 0, cutScore: 0) },
        detectedCuts: detectedCuts, analysisWidth: 1, analysisHeight: 1)
    return Sidecar(fingerprint: Fingerprint(fileSize: 1, modificationTime: 0, headHash: "h", tailHash: "t"),
                   analysis: analysis, nominalFrameRate: 30,
                   cutsAdded: cutsAdded, cutsRemoved: cutsRemoved)
}

@Test func cutEditsKeepCorrectionsSortedAndEffective() {
    var sidecar = cutSidecar(detectedCuts: [6, 2], cutsAdded: [9], cutsRemoved: [6])

    CutEditor.markCut(at: 6, in: &sidecar)
    #expect(sidecar.cutsAdded == [9])
    #expect(sidecar.cutsRemoved.isEmpty)
    #expect(sidecar.effectiveCuts == [2, 6, 9])

    CutEditor.markCut(at: 4, in: &sidecar)
    CutEditor.markCut(at: 4, in: &sidecar)
    #expect(sidecar.cutsAdded == [4, 9])
    CutEditor.removeCut(at: 4, in: &sidecar)
    #expect(sidecar.cutsAdded == [9])
    #expect(sidecar.cutsRemoved.isEmpty)
    #expect(sidecar.effectiveCuts == [2, 6, 9])

    let unchanged = sidecar
    CutEditor.markCut(at: 0, in: &sidecar)
    CutEditor.removeCut(at: 10, in: &sidecar)
    #expect(sidecar == unchanged)
}

@Test func cutEditsSurviveSidecarSaveAndLoad() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    var sidecar = cutSidecar()
    CutEditor.removeCut(at: 2, in: &sidecar)
    CutEditor.markCut(at: 4, in: &sidecar)
    let video = directory.appendingPathComponent("clip.mov")
    try SidecarStore.save(sidecar, for: video)
    #expect(SidecarStore.load(for: video, expecting: sidecar.fingerprint) == sidecar)
}

@Test func nearestFrameIndexHandlesBoundsAndEmptySidecar() {
    let sidecar = cutSidecar()
    #expect(CutEditor.frameIndex(nearest: -1, in: sidecar) == 0)
    #expect(CutEditor.frameIndex(nearest: 2.4, in: sidecar) == 2)
    #expect(CutEditor.frameIndex(nearest: 99, in: sidecar) == 9)
    #expect(CutEditor.frameIndex(nearest: 1.5, in: cutSidecar(frames: 0)) == nil)
}

@Test func settingsStoreRoundTripsClampsAndDefaultsGarbage() {
    let suiteName = UUID().uuidString
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let store = SettingsStore(defaults: defaults)
    let settings = StabilizationSettings(smoothingSeconds: 2, mode: .lock, cropPercent: 12, resampling: .lanczos)
    store.save(settings)
    #expect(store.load() == settings)

    let outOfRange = StabilizationSettings(smoothingSeconds: 99, cropPercent: -4)
    store.save(outOfRange)
    #expect(store.load().smoothingSeconds == StabilizationSettings.smoothingRange.upperBound)
    #expect(store.load().cropPercent == StabilizationSettings.cropRange.lowerBound)

    defaults.set(Data("garbage".utf8), forKey: "stabilizationSettings")
    #expect(store.load() == StabilizationSettings())
    store.saveCodec(.prores422)
    #expect(store.loadCodec() == .prores422)
}
