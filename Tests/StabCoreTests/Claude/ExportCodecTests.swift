import CoreGraphics
import Foundation
import Testing
@testable import StabCore

@Test func h264FallsBackToHEVCOnlyWhenTheSourceNeedsIt() {
    var probe = ProbeResult(url: URL(fileURLWithPath: "/clip.mov"), naturalSize: .zero, displaySize: .zero,
                            preferredTransform: .identity, nominalFrameRate: 30, durationSeconds: 1,
                            videoCodec: "hvc1", bitsPerComponent: 8, isHDR: false, colorPrimaries: nil,
                            transferFunction: nil, yCbCrMatrix: nil, audioTracks: [])
    #expect(ExportCodec.h264.supported(for: probe) == .h264)
    probe.bitsPerComponent = 10
    #expect(ExportCodec.h264.supported(for: probe) == .hevc)
    #expect(ExportCodec.prores422.supported(for: probe) == .prores422)
    probe.bitsPerComponent = 8
    probe.isHDR = true
    #expect(ExportCodec.h264.supported(for: probe) == .hevc)
}
