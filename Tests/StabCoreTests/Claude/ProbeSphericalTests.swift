import CoreMedia
import Foundation
import Testing
@testable import StabCore

private func formatDescription(atoms: [String: Any]?) throws -> CMFormatDescription {
    var extensions: [String: Any] = [:]
    if let atoms { extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] = atoms }
    var description: CMFormatDescription?
    let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_H264,
                                                width: 3840, height: 1920,
                                                extensions: extensions as CFDictionary,
                                                formatDescriptionOut: &description)
    #expect(status == noErr)
    return try #require(description)
}

@Test func sphericalV2MetadataIsDetectedAndPlainVideoIsNot() throws {
    #expect(Probe.isSphericalOrFisheye(try formatDescription(atoms: ["sv3d": Data([0, 0, 0, 8])])))
    #expect(Probe.isSphericalOrFisheye(try formatDescription(atoms: ["st3d": Data([0, 0, 0, 8])])))
    #expect(!Probe.isSphericalOrFisheye(try formatDescription(atoms: ["avcC": Data([1, 100, 0, 40])])))
    #expect(!Probe.isSphericalOrFisheye(try formatDescription(atoms: nil)))
}
