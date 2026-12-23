import Foundation
import Testing
@testable import StabCore

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func fingerprint() -> Fingerprint {
    Fingerprint(fileSize: 42, modificationTime: 123,
                headHash: UUID().uuidString, tailHash: "tail")
}

@Test func sidecarRoundTripAndEffectiveCuts() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let fingerprint = fingerprint()
    defer { try? FileManager.default.removeItem(at: SidecarStore.fallbackURL(for: fingerprint)) }
    let analysis = AnalysisResult(frames: [FrameMotion(time: 0, motion: .identity,
                                                       residual: 0, cutScore: 0)],
                                  detectedCuts: [4, 8], analysisWidth: 960, analysisHeight: 540)
    let sidecar = Sidecar(fingerprint: fingerprint, analysis: analysis, nominalFrameRate: 30,
                          cutsAdded: [12], cutsRemoved: [8])
    let video = directory.appendingPathComponent("clip.mov")
    let written = try SidecarStore.save(sidecar, for: video)

    #expect(written == SidecarStore.sidecarURL(for: video))
    #expect(written.lastPathComponent == "clip.mov.stabilize.json")
    #expect(SidecarStore.sidecarURL(for: directory.appendingPathComponent("clip.mp4")) != written)
    #expect(SidecarStore.load(for: video, expecting: fingerprint) == sidecar)
    var mismatched = fingerprint
    mismatched.fileSize = 1
    #expect(SidecarStore.load(for: video, expecting: mismatched) == nil)
    #expect(SidecarStore.load(for: video, expecting: fingerprint)?.effectiveCuts == [4, 12])

    let changed = Sidecar(fingerprint: fingerprint, analysis: analysis, nominalFrameRate: 30,
                          cutsAdded: [13], cutsRemoved: [4])
    _ = try SidecarStore.save(changed, for: video)
    #expect(SidecarStore.load(for: video, expecting: fingerprint) == changed)
    #expect(SidecarStore.load(for: video, expecting: fingerprint)?.effectiveCuts == [8, 13])
}

@Test func invalidSidecarsAreIgnored() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let fingerprint = fingerprint()
    defer { try? FileManager.default.removeItem(at: SidecarStore.fallbackURL(for: fingerprint)) }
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

@Test func loadPrefersTheNewerValidSidecar() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let fingerprint = fingerprint()
    let fallback = SidecarStore.fallbackURL(for: fingerprint)
    defer { try? FileManager.default.removeItem(at: fallback) }
    try FileManager.default.createDirectory(at: fallback.deletingLastPathComponent(), withIntermediateDirectories: true)

    let analysis = AnalysisResult(frames: [], detectedCuts: [], analysisWidth: 1, analysisHeight: 1)
    let adjacentSidecar = Sidecar(fingerprint: fingerprint, analysis: analysis, nominalFrameRate: 30,
                                  cutsAdded: [1])
    let fallbackSidecar = Sidecar(fingerprint: fingerprint, analysis: analysis, nominalFrameRate: 30,
                                  cutsAdded: [2])
    let video = directory.appendingPathComponent("clip.mov")
    try JSONEncoder().encode(adjacentSidecar).write(to: SidecarStore.sidecarURL(for: video))
    try JSONEncoder().encode(fallbackSidecar).write(to: fallback, options: .atomic)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)],
                                          ofItemAtPath: SidecarStore.sidecarURL(for: video).path)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 200)],
                                          ofItemAtPath: fallback.path)

    #expect(SidecarStore.load(for: video, expecting: fingerprint) == fallbackSidecar)
}

@Test func writableAdjacentSidecarRemovesStaleFallback() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let fingerprint = fingerprint()
    let fallback = SidecarStore.fallbackURL(for: fingerprint)
    defer { try? FileManager.default.removeItem(at: fallback) }
    try FileManager.default.createDirectory(at: fallback.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("stale".utf8).write(to: fallback)

    let analysis = AnalysisResult(frames: [], detectedCuts: [], analysisWidth: 1, analysisHeight: 1)
    let sidecar = Sidecar(fingerprint: fingerprint, analysis: analysis, nominalFrameRate: 30)
    let video = directory.appendingPathComponent("clip.mov")
    #expect(try SidecarStore.save(sidecar, for: video) == SidecarStore.sidecarURL(for: video))
    #expect(!FileManager.default.fileExists(atPath: fallback.path))
}

@Test func nonWritableVideoFolderFallsBackAndLoads() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let fingerprint = fingerprint()
    let fallback = SidecarStore.fallbackURL(for: fingerprint)
    defer { try? FileManager.default.removeItem(at: fallback) }
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }

    let analysis = AnalysisResult(frames: [], detectedCuts: [], analysisWidth: 1, analysisHeight: 1)
    let sidecar = Sidecar(fingerprint: fingerprint, analysis: analysis, nominalFrameRate: 30)
    let video = directory.appendingPathComponent("clip.mov")
    #expect(try SidecarStore.save(sidecar, for: video) == fallback)
    #expect(SidecarStore.load(for: video, expecting: fingerprint) == sidecar)
}

@Test func nonexistentVideoFolderDoesNotFallBack() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let fingerprint = fingerprint()
    defer { try? FileManager.default.removeItem(at: SidecarStore.fallbackURL(for: fingerprint)) }
    let missing = directory.appendingPathComponent("missing")
    let analysis = AnalysisResult(frames: [], detectedCuts: [], analysisWidth: 1, analysisHeight: 1)
    let sidecar = Sidecar(fingerprint: fingerprint, analysis: analysis, nominalFrameRate: 30)

    #expect(throws: Error.self) {
        try SidecarStore.save(sidecar, for: missing.appendingPathComponent("clip.mov"))
    }
}

@Test func manualCutsSurviveAFormatVersionChange() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let fingerprint = fingerprint()
    defer { try? FileManager.default.removeItem(at: SidecarStore.fallbackURL(for: fingerprint)) }
    let video = directory.appendingPathComponent("clip.mov")
    let analysis = AnalysisResult(frames: [], detectedCuts: [], analysisWidth: 1, analysisHeight: 1)
    var old = Sidecar(fingerprint: fingerprint, analysis: analysis, nominalFrameRate: 30,
                      cutsAdded: [5], cutsRemoved: [9])
    old.formatVersion = 1
    try JSONEncoder().encode(old).write(to: SidecarStore.sidecarURL(for: video), options: .atomic)

    #expect(SidecarStore.load(for: video, expecting: fingerprint) == nil)
    let manual = SidecarStore.manualCuts(for: video, expecting: fingerprint)
    #expect(manual.added == [5] && manual.removed == [9])
    let other = Fingerprint(fileSize: 1, modificationTime: 1, headHash: "other", tailHash: "tail")
    #expect(SidecarStore.manualCuts(for: video, expecting: other).added.isEmpty)
}
