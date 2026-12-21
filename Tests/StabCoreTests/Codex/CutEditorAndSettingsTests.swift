import Foundation
import Testing
@testable import StabCore

private func cutSidecar(frames: Int = 10, detectedCuts: [Int] = [2, 6],
                        cutsAdded: [Int] = [], cutsRemoved: [Int] = [], times: [Double]? = nil) -> Sidecar {
    let analysis = AnalysisResult(
        frames: (0..<frames).map { FrameMotion(time: times?[$0] ?? Double($0), motion: .identity, residual: 0, cutScore: 0) },
        detectedCuts: detectedCuts, analysisWidth: 1, analysisHeight: 1)
    return Sidecar(fingerprint: Fingerprint(fileSize: 1, modificationTime: 0, headHash: "h", tailHash: "t"),
                   analysis: analysis, nominalFrameRate: 30,
                   cutsAdded: cutsAdded, cutsRemoved: cutsRemoved)
}

@Test func cutEditsKeepCorrectionsSortedAndEffective() {
    var sidecar = cutSidecar(detectedCuts: [6, 2], cutsAdded: [9])

    CutEditor.removeCut(at: 6, in: &sidecar)
    #expect(sidecar.cutsRemoved == [6])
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

    var externallyEdited = cutSidecar(detectedCuts: [2], cutsRemoved: [4])
    CutEditor.markCut(at: 4, in: &externallyEdited)
    #expect(externallyEdited.cutsAdded == [4])
    #expect(externallyEdited.cutsRemoved.isEmpty)

    var duplicateCorrections = cutSidecar(detectedCuts: [2, 5], cutsAdded: [7])
    CutEditor.removeCut(at: 7, in: &duplicateCorrections)
    CutEditor.removeCut(at: 5, in: &duplicateCorrections)
    CutEditor.removeCut(at: 2, in: &duplicateCorrections)
    CutEditor.removeCut(at: 5, in: &duplicateCorrections)
    #expect(duplicateCorrections.cutsAdded.isEmpty)
    #expect(duplicateCorrections.cutsRemoved == [2, 5])  // sorted, no duplicates
    #expect(duplicateCorrections.effectiveCuts.isEmpty)

    let unchanged = sidecar
    CutEditor.markCut(at: 0, in: &sidecar)
    CutEditor.markCut(at: -1, in: &sidecar)
    CutEditor.markCut(at: 10, in: &sidecar)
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
    #expect(sidecar.cutsAdded == [4])
    #expect(sidecar.cutsRemoved == [2])
    #expect(sidecar.effectiveCuts == [4, 6])
    let video = directory.appendingPathComponent("clip.mov")
    try SidecarStore.save(sidecar, for: video)
    let loaded = SidecarStore.load(for: video, expecting: sidecar.fingerprint)
    #expect(loaded?.cutsAdded == [4])
    #expect(loaded?.cutsRemoved == [2])
    #expect(loaded?.effectiveCuts == [4, 6])
    #expect(loaded == sidecar)
}

@Test func nearestFrameIndexHandlesBoundsAndEmptySidecar() {
    let sidecar = cutSidecar()
    #expect(CutEditor.frameIndex(nearest: -1, in: sidecar) == 0)
    #expect(CutEditor.frameIndex(nearest: 2.4, in: sidecar) == 2)
    #expect(CutEditor.frameIndex(nearest: 2.6, in: sidecar) == 3)
    #expect(CutEditor.frameIndex(nearest: 99, in: sidecar) == 9)
    #expect(CutEditor.frameIndex(nearest: .nan, in: sidecar) == nil)
    #expect(CutEditor.frameIndex(nearest: .infinity, in: sidecar) == nil)
    let vfrSidecar = cutSidecar(frames: 4, detectedCuts: [2], times: [0, 0.9, 2.7, 5.1])
    #expect(CutEditor.frameIndex(nearest: 3.8, in: vfrSidecar) == 2)
    #expect(CutEditor.frameIndex(nearest: 1.5, in: cutSidecar(frames: 0)) == nil)
}

@Test func settingsStoreRoundTripsClampsAndDefaultsGarbage() {
    let suiteName = UUID().uuidString
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let store = SettingsStore(defaults: defaults)
    #expect(store.load() == StabilizationSettings())
    #expect(store.loadCodec() == .h264)
    let settings = StabilizationSettings(smoothingSeconds: 2, mode: .lock, cropPercent: 12, resampling: .lanczos)
    store.save(settings)
    #expect(store.load() == settings)

    let outOfRange = StabilizationSettings(smoothingSeconds: 99, cropPercent: -4)
    store.save(outOfRange)
    #expect(store.load().smoothingSeconds == StabilizationSettings.smoothingRange.upperBound)
    #expect(store.load().cropPercent == StabilizationSettings.cropRange.lowerBound)
    let otherOutOfRange = StabilizationSettings(smoothingSeconds: -4, cropPercent: 99)
    store.save(otherOutOfRange)
    #expect(store.load().smoothingSeconds == StabilizationSettings.smoothingRange.lowerBound)
    #expect(store.load().cropPercent == StabilizationSettings.cropRange.upperBound)

    defaults.set(Data("garbage".utf8), forKey: "stabilizationSettings")
    #expect(store.load() == StabilizationSettings())
    store.saveCodec(.prores422)
    #expect(store.loadCodec() == .prores422)
    defaults.set(Data("garbage".utf8), forKey: "exportCodec")
    #expect(store.loadCodec() == .h264)
}
