import Foundation
import Testing
@testable import StabCore

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let fingerprint = Fingerprint(fileSize: 42, modificationTime: 123,
                                      headHash: "head", tailHash: "tail")

@Test func sidecarRoundTripAndEffectiveCuts() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let analysis = AnalysisResult(frames: [FrameMotion(time: 0, motion: .identity,
                                                       residual: 0, cutScore: 0)],
                                  detectedCuts: [4, 8], analysisWidth: 960, analysisHeight: 540)
    let sidecar = Sidecar(fingerprint: fingerprint, analysis: analysis, nominalFrameRate: 30,
                          cutsAdded: [12], cutsRemoved: [8])
    let video = directory.appendingPathComponent("clip.mov")
    let written = try SidecarStore.save(sidecar, for: video)

    #expect(written == SidecarStore.sidecarURL(for: video))
    #expect(SidecarStore.load(for: video, expecting: fingerprint) == sidecar)
    #expect(SidecarStore.load(for: video, expecting: Fingerprint(fileSize: 1, modificationTime: 123,
                                                                  headHash: "head", tailHash: "tail")) == nil)
    #expect(SidecarStore.load(for: video, expecting: fingerprint)?.effectiveCuts == [4, 12])
}

@Test func invalidSidecarsAreIgnored() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let video = directory.appendingPathComponent("clip.mov")
    let url = SidecarStore.sidecarURL(for: video)

    try Data("not json".utf8).write(to: url)
    #expect(SidecarStore.load(for: video, expecting: fingerprint) == nil)

    let analysis = AnalysisResult(frames: [], detectedCuts: [], analysisWidth: 1, analysisHeight: 1)
    var invalid = Sidecar(fingerprint: fingerprint, analysis: analysis, nominalFrameRate: 30)
    invalid.formatVersion += 1
    let data = try JSONEncoder().encode(invalid)
    try data.write(to: url, options: .atomic)
    #expect(SidecarStore.load(for: video, expecting: fingerprint) == nil)
}
