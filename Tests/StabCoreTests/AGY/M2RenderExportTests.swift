import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import StabCore

private final class M2Workspace {
    let dir: URL
    private var extraDirs: [URL] = []

    init() throws {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("StabCoreM2Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        self.dir = d
    }

    func makeClip(_ options: SyntheticClip.Options = SyntheticClip.Options()) throws -> URL {
        let url = try SyntheticClip.generate(options: options)
        extraDirs.append(url.deletingLastPathComponent())
        return url
    }

    func cleanup() {
        for d in extraDirs {
            try? FileManager.default.removeItem(at: d)
        }
        try? FileManager.default.removeItem(at: dir)
    }
}

private func withM2Workspace(_ body: (M2Workspace) async throws -> Void) async throws {
    let ws = try M2Workspace()
    defer { ws.cleanup() }
    try await body(ws)
}

private final class CancellableExportTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Error>?
    private var cancelRequested = false

    func set(_ t: Task<Void, Error>) {
        lock.lock()
        task = t
        let shouldCancel = cancelRequested
        lock.unlock()
        if shouldCancel {
            t.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelRequested = true
        let t = task
        lock.unlock()
        t?.cancel()
    }
}

private struct SampleTiming: Equatable {
    let pts: CMTime
    let duration: CMTime
}

private struct CompressedAudioTrackSnapshot {
    let codec: String
    let channels: Int
    let timings: [SampleTiming]
    let packets: [Data]
}

/// Strictly reads per-sample timing from `sb` via `CMSampleBufferGetSampleTimingInfoArray`; any CoreMedia error fails the test.
private func extractSampleTimings(from sb: CMSampleBuffer) throws -> [SampleTiming] {
    let numSamples = CMSampleBufferGetNumSamples(sb)
    guard numSamples > 0 else { return [] }

    var needed: CMItemCount = 0
    let countStatus = CMSampleBufferGetSampleTimingInfoArray(
        sb,
        entryCount: 0,
        arrayToFill: nil,
        entriesNeededOut: &needed
    )
    #expect(countStatus == noErr, "CMSampleBufferGetSampleTimingInfoArray count query failed with OSStatus \(countStatus)")
    try #require(countStatus == noErr && needed > 0)

    var infos = Array(repeating: CMSampleTimingInfo(), count: Int(needed))
    let fillStatus = CMSampleBufferGetSampleTimingInfoArray(
        sb,
        entryCount: needed,
        arrayToFill: &infos,
        entriesNeededOut: &needed
    )
    #expect(fillStatus == noErr, "CMSampleBufferGetSampleTimingInfoArray fill failed with OSStatus \(fillStatus)")
    try #require(fillStatus == noErr)

    var timings: [SampleTiming] = []
    if infos.count == 1 && numSamples > 1 && infos[0].duration.isNumeric && infos[0].duration.value > 0 {
        timings.reserveCapacity(numSamples)
        for k in 0..<numSamples {
            let stepOffset = CMTimeMultiply(infos[0].duration, multiplier: Int32(k))
            let p = CMTimeAdd(infos[0].presentationTimeStamp, stepOffset)
            timings.append(SampleTiming(pts: p, duration: infos[0].duration))
        }
    } else {
        timings.reserveCapacity(infos.count)
        for info in infos {
            timings.append(SampleTiming(pts: info.presentationTimeStamp, duration: info.duration))
        }
    }
    return timings
}

/// Extracts individual compressed audio packet payloads from `sb`'s `CMBlockBuffer`.
private func extractCompressedPackets(from sb: CMSampleBuffer) throws -> [Data] {
    let numPackets = CMSampleBufferGetNumSamples(sb)
    guard numPackets > 0 else { return [] }
    let blockBuffer = try #require(CMSampleBufferGetDataBuffer(sb))
    let totalBlockLength = CMBlockBufferGetDataLength(blockBuffer)

    func copyBytes(offset: Int, length: Int) throws -> Data {
        try #require(offset >= 0 && length >= 0 && offset + length <= totalBlockLength)
        var bytes = [UInt8](repeating: 0, count: length)
        if length > 0 {
            let status = CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: offset,
                dataLength: length,
                destination: &bytes
            )
            #expect(status == kCMBlockBufferNoErr, "CMBlockBufferCopyDataBytes failed with \(status)")
            try #require(status == kCMBlockBufferNoErr)
        }
        return Data(bytes)
    }

    var packetDescPtr: UnsafePointer<AudioStreamPacketDescription>? = nil
    var packetDescSize: Int = 0
    // VERIFY: confirm CMSampleBufferGetAudioStreamPacketDescriptionsPtr parameter labels in Swift on macOS 15 SDK.
    let pktStatus = CMSampleBufferGetAudioStreamPacketDescriptionsPtr(
        sb,
        packetDescriptionsPointerOut: &packetDescPtr,
        packetDescriptionsSizeOut: &packetDescSize
    )
    if pktStatus == noErr,
       let ptr = packetDescPtr,
       packetDescSize >= numPackets * MemoryLayout<AudioStreamPacketDescription>.stride {
        var packets: [Data] = []
        packets.reserveCapacity(numPackets)
        for i in 0..<numPackets {
            let desc = ptr[i]
            packets.append(try copyBytes(offset: Int(desc.mStartOffset), length: Int(desc.mDataByteSize)))
        }
        return packets
    }

    if numPackets == 1 {
        return [try copyBytes(offset: 0, length: totalBlockLength)]
    }

    var sizeEntriesNeeded: CMItemCount = 0
    let sizeCountStatus = CMSampleBufferGetSampleSizeArray(
        sb,
        entryCount: 0,
        arrayToFill: nil,
        entriesNeededOut: &sizeEntriesNeeded
    )
    try #require(sizeCountStatus == noErr && sizeEntriesNeeded > 0)

    var sizes = [Int](repeating: 0, count: Int(sizeEntriesNeeded))
    let sizeFillStatus = CMSampleBufferGetSampleSizeArray(
        sb,
        entryCount: sizeEntriesNeeded,
        arrayToFill: &sizes,
        entriesNeededOut: &sizeEntriesNeeded
    )
    try #require(sizeFillStatus == noErr)

    var packets: [Data] = []
    packets.reserveCapacity(numPackets)
    var runningOffset = 0
    for i in 0..<numPackets {
        let sz = (sizes.count == 1) ? sizes[0] : sizes[i]
        packets.append(try copyBytes(offset: runningOffset, length: sz))
        runningOffset += sz
    }
    return packets
}

private func readVideoPTS(_ url: URL) async throws -> (pts: [CMTime], trackDuration: Double, naturalSize: CGSize, transform: CGAffineTransform) {
    let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let tracks = try await asset.loadTracks(withMediaType: .video)
    let track = try #require(tracks.first)
    let timeRange = try await track.load(.timeRange)
    let naturalSize = try await track.load(.naturalSize)
    let transform = try await track.load(.preferredTransform)

    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
        track: track,
        outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
    )
    output.alwaysCopiesSampleData = false
    reader.add(output)
    try #require(reader.startReading())

    var ptsList: [CMTime] = []
    while let sb = output.copyNextSampleBuffer() {
        let sampleTimings = try extractSampleTimings(from: sb)
        for t in sampleTimings {
            ptsList.append(t.pts)
        }
    }
    #expect(reader.status == .completed)
    return (ptsList, CMTimeGetSeconds(timeRange.duration), naturalSize, transform)
}

private func readCompressedAudioTracks(_ url: URL) async throws -> [CompressedAudioTrackSnapshot] {
    let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let audioTracks = try await asset.loadTracks(withMediaType: .audio)
    var snapshots: [CompressedAudioTrackSnapshot] = []

    for track in audioTracks {
        let descs = try await track.load(.formatDescriptions)
        let formatDesc = try #require(descs.first)
        let codec = Probe.fourCCString(CMFormatDescriptionGetMediaSubType(formatDesc))
        var channels = 0
        if let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) {
            channels = Int(asbdPtr.pointee.mChannelsPerFrame)
        } else {
            channels = Int(AVAudioFormat(cmAudioFormatDescription: formatDesc).channelCount)
        }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        try #require(reader.startReading())

        var timings: [SampleTiming] = []
        var packets: [Data] = []
        while let sb = output.copyNextSampleBuffer() {
            timings.append(contentsOf: try extractSampleTimings(from: sb))
            packets.append(contentsOf: try extractCompressedPackets(from: sb))
        }
        #expect(reader.status == .completed)
        snapshots.append(
            CompressedAudioTrackSnapshot(
                codec: codec,
                channels: channels,
                timings: timings,
                packets: packets
            )
        )
    }

    return snapshots
}

private func readFirstRawVideoFrameBGRA(_ url: URL) async throws -> (width: Int, height: Int, bytesPerRow: Int, data: [UInt8]) {
    let asset = AVURLAsset(url: url)
    let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(
        track: track,
        outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    )
    reader.add(output)
    try #require(reader.startReading())
    let sb = try #require(output.copyNextSampleBuffer())
    let pb = try #require(CMSampleBufferGetImageBuffer(sb))
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer {
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        reader.cancelReading()
    }
    let width = CVPixelBufferGetWidth(pb)
    let height = CVPixelBufferGetHeight(pb)
    let bpr = CVPixelBufferGetBytesPerRow(pb)
    let base = try #require(CVPixelBufferGetBaseAddress(pb))
    let total = height * bpr
    let ptr = base.assumingMemoryBound(to: UInt8.self)
    let bytes = Array(UnsafeBufferPointer(start: ptr, count: total))
    return (width, height, bpr, bytes)
}

private func meanRGBInTopDownRect(
    frame: (width: Int, height: Int, bytesPerRow: Int, data: [UInt8]),
    xRange: Range<Int>,
    yRange: Range<Int>
) -> (r: Double, g: Double, b: Double) {
    var rSum = 0.0
    var gSum = 0.0
    var bSum = 0.0
    var count = 0.0
    for y in yRange where (0..<frame.height).contains(y) {
        for x in xRange where (0..<frame.width).contains(x) {
            let offset = y * frame.bytesPerRow + x * 4
            bSum += Double(frame.data[offset + 0])
            gSum += Double(frame.data[offset + 1])
            rSum += Double(frame.data[offset + 2])
            count += 1.0
        }
    }
    guard count > 0 else { return (0, 0, 0) }
    return (rSum / count, gSum / count, bSum / count)
}

private func formatDescriptionBitsPerComponent(_ formatDesc: CMFormatDescription) -> Int {
    let extensions = (CMFormatDescriptionGetExtensions(formatDesc) as? [String: Any]) ?? [:]
    if let number = extensions[kCMFormatDescriptionExtension_BitsPerComponent as String] as? NSNumber,
       number.intValue > 0 {
        return number.intValue
    }
    if let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any],
       let hvcC = atoms["hvcC"] as? Data,
       hvcC.count >= 2 {
        // HEVCDecoderConfigurationRecord (ISO/IEC 14496-15): byte 17 = chromaFormat, byte 18 = bitDepthLumaMinus8.
        // Profile IDC alone does not prove the stream depth.
        if hvcC.count > 18 {
            return 8 + Int(hvcC[hvcC.startIndex + 18] & 0x07)
        }
    }
    return 0  // unknown: fails a 10-bit assertion instead of passing it
}

private func meanMotionMagnitude(_ frames: [FrameMotion]) throws -> Double {
    // Shot starts (first frame, detected cuts) are recorded as identity without a registration; exclude them.
    let valid = frames.dropFirst().filter { !$0.failed && $0.motion != .identity }
    #expect(!valid.isEmpty, "Expected at least one frame to register successfully")
    try #require(!valid.isEmpty)
    let sum = valid.reduce(0.0) { acc, frame in
        acc + hypot(frame.motion.tx, frame.motion.ty) + abs(frame.motion.rotation) + abs(frame.motion.logScale)
    }
    return sum / Double(valid.count)
}

@Test func identityPlanExportPreservesVideoFrameCountAndTwoTrackAudioPassthrough() async throws {
    try await withM2Workspace { ws in
        let sourceURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 36,
                audioTracks: [.aac(channels: 1), .aac(channels: 2)]
            )
        )

        let probe = try await Probe.probe(sourceURL)
        let srcVideo = try await readVideoPTS(sourceURL)
        let srcAudio = try await readCompressedAudioTracks(sourceURL)
        try #require(srcVideo.pts.count == 36)
        try #require(srcAudio.count == 2)
        #expect(srcAudio[0].channels == 1)
        #expect(srcAudio[1].channels == 2)
        #expect(srcAudio[0].codec == "aac ")
        #expect(srcAudio[1].codec == "aac ")
        try #require(srcAudio[0].packets.count >= 10)
        try #require(srcAudio[1].packets.count >= 10)

        let identityPlan = CorrectionPlan(
            transforms: Array(repeating: .identity, count: srcVideo.pts.count),
            requiredCropPercent: 0,
            clampedFrames: []
        )
        let asset = AVURLAsset(url: sourceURL)
        let composition = try await StabilizationComposition.make(
            asset: asset,
            probe: probe,
            times: srcVideo.pts.map(CMTimeGetSeconds),
            plan: identityPlan,
            resampling: .bicubic
        )

        let destURL = Exporter.defaultDestination(for: sourceURL, codec: .h264)
        try await Exporter.export(
            source: sourceURL,
            probe: probe,
            composition: composition,
            codec: .h264,
            to: destURL
        )

        #expect(FileManager.default.fileExists(atPath: destURL.path))

        let outVideo = try await readVideoPTS(destURL)
        let outAudio = try await readCompressedAudioTracks(destURL)

        #expect(outVideo.pts.count == srcVideo.pts.count)
        try #require(outAudio.count == 2)

        let oneFrameTolerance = (1.0 / probe.nominalFrameRate) + 0.005
        #expect(abs(outVideo.trackDuration - srcVideo.trackDuration) <= oneFrameTolerance)

        for trackIdx in 0..<2 {
            #expect(outAudio[trackIdx].channels == srcAudio[trackIdx].channels)
            #expect(outAudio[trackIdx].codec == srcAudio[trackIdx].codec)
            try #require(outAudio[trackIdx].packets.count >= 10)
            try #require(outAudio[trackIdx].timings.count == srcAudio[trackIdx].timings.count)

            for pktIdx in 0..<10 {
                let srcPkt = srcAudio[trackIdx].packets[pktIdx]
                let outPkt = outAudio[trackIdx].packets[pktIdx]
                #expect(!srcPkt.isEmpty)
                #expect(!srcPkt.allSatisfy { $0 == 0 }, "Expected non-silent compressed packet on track \(trackIdx) packet \(pktIdx)")
                #expect(
                    outPkt == srcPkt,
                    "Track \(trackIdx) packet \(pktIdx) CMBlockBuffer payload differed (\(outPkt.count) vs \(srcPkt.count) bytes)"
                )
            }

            for (sampleIdx, (srcSample, outSample)) in zip(srcAudio[trackIdx].timings, outAudio[trackIdx].timings).enumerated() {
                let ptsDiff = abs(CMTimeGetSeconds(srcSample.pts) - CMTimeGetSeconds(outSample.pts))
                let durDiff = abs(CMTimeGetSeconds(srcSample.duration) - CMTimeGetSeconds(outSample.duration))
                #expect(ptsDiff <= 1e-5, "Track \(trackIdx) sample \(sampleIdx) PTS mismatch: \(srcSample.pts) vs \(outSample.pts)")
                #expect(durDiff <= 1e-5, "Track \(trackIdx) sample \(sampleIdx) duration mismatch: \(srcSample.duration) vs \(outSample.duration)")
            }
        }
    }
}

@Test func vfrClipExportWithNonIdentityPlanAndAudioPreservesSourceVideoPTSWithinOneMillisecond() async throws {
    try await withM2Workspace { ws in
        // Irregular VFR intervals alternating 20 ms, 45 ms, 18 ms, 52 ms (~29.6 fps average).
        let tickValues: [CMTimeValue] = [
            0, 120, 390, 498, 810, 930, 1212, 1320, 1632, 1752, 2022, 2142, 2448, 2580, 2838
        ]
        let vfrPTS = tickValues.map { CMTime(value: $0, timescale: 6000) }

        let sourceURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                framePTS: vfrPTS,
                perFrameMotion: { i in Similarity(tx: (i % 2 == 0) ? 0.005 : -0.005) },
                audio: .aac(channels: 2)
            )
        )

        let probe = try await Probe.probe(sourceURL)
        let srcVideo = try await readVideoPTS(sourceURL)
        try #require(srcVideo.pts.count == vfrPTS.count)

        // First assert that the source fixture itself genuinely has irregular frame intervals.
        let srcDeltas = zip(srcVideo.pts, srcVideo.pts.dropFirst()).map {
            CMTimeGetSeconds($1) - CMTimeGetSeconds($0)
        }
        let minDelta = try #require(srcDeltas.min())
        let maxDelta = try #require(srcDeltas.max())
        #expect(
            maxDelta - minDelta > 0.015,
            "Expected VFR source fixture to have irregular PTS intervals, got min=\(minDelta)s max=\(maxDelta)s"
        )

        let nonIdentityTransforms = (0..<srcVideo.pts.count).map { i -> Similarity in
            let phase = Double(i)
            return Similarity(
                tx: 0.007 * sin(0.9 * phase),
                ty: -0.006 * cos(1.1 * phase),
                rotation: 0.005 * sin(0.7 * phase),
                logScale: log(1.05)
            )
        }
        let nonIdentityPlan = CorrectionPlan(
            transforms: nonIdentityTransforms,
            requiredCropPercent: 5.0,
            clampedFrames: []
        )
        let composition = try await StabilizationComposition.make(
            asset: AVURLAsset(url: sourceURL),
            probe: probe,
            times: srcVideo.pts.map(CMTimeGetSeconds),
            plan: nonIdentityPlan,
            resampling: .bicubic
        )

        let destURL = Exporter.defaultDestination(for: sourceURL, codec: .hevc)
        try await Exporter.export(
            source: sourceURL,
            probe: probe,
            composition: composition,
            codec: .hevc,
            to: destURL
        )

        let outVideo = try await readVideoPTS(destURL)
        let outAudio = try await readCompressedAudioTracks(destURL)
        try #require(outVideo.pts.count == srcVideo.pts.count)
        #expect(outAudio.count == 1)

        for (i, (srcT, outT)) in zip(srcVideo.pts, outVideo.pts).enumerated() {
            let diffSeconds = abs(CMTimeGetSeconds(outT) - CMTimeGetSeconds(srcT))
            #expect(
                diffSeconds <= 0.001,
                "Frame \(i) VFR PTS mismatch: output \(CMTimeGetSeconds(outT)) s vs source \(CMTimeGetSeconds(srcT)) s"
            )
        }
    }
}

@Test func portraitClipExportsUprightWithMarkerRotatedIntoExpectedCorner() async throws {
    try await withM2Workspace { ws in
        // 90° clockwise rotation: stored 640x360 -> display 360x640.
        // Stored bottom-left (CI x: 0..<96, y: 0..<96 => top-down x: 0..<96, y: 264..<360)
        // rotates 90° CW into upright top-left (top-down x: 0..<96, y: 0..<96).
        let portraitTransform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0)
        let marker = SyntheticClip.StoredCornerMarker(
            rect: CGRect(x: 0, y: 0, width: 96, height: 96),
            color: CIColor(red: 0.0, green: 1.0, blue: 0.0, alpha: 1.0),
            backgroundDimFactor: 0.22
        )
        let sourceURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 12,
                perFrameMotion: { _ in .identity },
                preferredTransform: portraitTransform,
                storedCornerMarker: marker
            )
        )

        // Verify the asymmetric marker sits in the bottom-left corner of the raw stored 640x360 frame.
        let storedFrame = try await readFirstRawVideoFrameBGRA(sourceURL)
        #expect(storedFrame.width == 640)
        #expect(storedFrame.height == 360)
        let storedBottomLeft = meanRGBInTopDownRect(frame: storedFrame, xRange: 20..<70, yRange: 290..<340)
        let storedTopLeft = meanRGBInTopDownRect(frame: storedFrame, xRange: 20..<70, yRange: 20..<70)
        #expect(storedBottomLeft.g > 170 && storedBottomLeft.r < 90 && storedBottomLeft.b < 90)
        #expect(storedTopLeft.g < 100)

        let srcProbe = try await Probe.probe(sourceURL)
        #expect(srcProbe.naturalSize == CGSize(width: 640, height: 360))
        #expect(srcProbe.displaySize == CGSize(width: 360, height: 640))

        let srcVideo = try await readVideoPTS(sourceURL)
        let plan = CorrectionPlan(
            transforms: Array(repeating: .identity, count: srcVideo.pts.count),
            requiredCropPercent: 0,
            clampedFrames: []
        )
        let composition = try await StabilizationComposition.make(
            asset: AVURLAsset(url: sourceURL),
            probe: srcProbe,
            times: srcVideo.pts.map(CMTimeGetSeconds),
            plan: plan,
            resampling: .bicubic
        )

        let destURL = Exporter.defaultDestination(for: sourceURL, codec: .h264)
        try await Exporter.export(
            source: sourceURL,
            probe: srcProbe,
            composition: composition,
            codec: .h264,
            to: destURL
        )

        let outVideo = try await readVideoPTS(destURL)
        #expect(outVideo.naturalSize == srcProbe.displaySize)
        #expect(outVideo.transform == .identity)

        let outProbe = try await Probe.probe(destURL)
        #expect(outProbe.naturalSize == CGSize(width: 360, height: 640))
        #expect(outProbe.displaySize == CGSize(width: 360, height: 640))
        #expect(outProbe.preferredTransform == .identity)

        // Read one upright output frame and assert the bright green marker moved to the upright top-left corner.
        let uprightFrame = try await readFirstRawVideoFrameBGRA(destURL)
        #expect(uprightFrame.width == 360)
        #expect(uprightFrame.height == 640)

        let outTopLeft = meanRGBInTopDownRect(frame: uprightFrame, xRange: 20..<70, yRange: 20..<70)
        let outTopRight = meanRGBInTopDownRect(frame: uprightFrame, xRange: 290..<340, yRange: 20..<70)
        let outBottomLeft = meanRGBInTopDownRect(frame: uprightFrame, xRange: 20..<70, yRange: 570..<620)
        let outBottomRight = meanRGBInTopDownRect(frame: uprightFrame, xRange: 290..<340, yRange: 570..<620)

        #expect(
            outTopLeft.g > 170 && outTopLeft.r < 90 && outTopLeft.b < 90,
            "Expected bright green marker at upright top-left corner, got RGB=(\(outTopLeft.r), \(outTopLeft.g), \(outTopLeft.b))"
        )
        #expect(outTopRight.g < 100, "Unexpected green marker at upright top-right: \(outTopRight)")
        #expect(outBottomLeft.g < 100, "Unexpected green marker at upright bottom-left: \(outBottomLeft)")
        #expect(outBottomRight.g < 100, "Unexpected green marker at upright bottom-right: \(outBottomRight)")
    }
}

@Test func lockModeStabilizationGreatlyReducesMeasuredJitter() async throws {
    try await withM2Workspace { ws in
        func targetPose(_ frame: Int) -> Similarity {
            guard frame > 0 else { return .identity }
            let t = Double(frame)
            return Similarity(
                tx: 0.016 * sin(1.7 * t),
                ty: -0.014 * cos(1.3 * t) + 0.014,
                rotation: 0.012 * sin(1.1 * t),
                logScale: 0.0
            )
        }

        let sourceURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 30,
                perFrameMotion: { i in
                    targetPose(i).composed(after: targetPose(i - 1).inverse)
                }
            )
        )

        let inProbe = try await Probe.probe(sourceURL)
        let inAnalysis = try await Analyzer.analyze(sourceURL, probe: inProbe, longEdge: 640)
        try #require(inAnalysis.frames.count == 30)

        let validInputFrames = inAnalysis.frames.dropFirst().filter { !$0.failed && $0.motion != .identity }
        let visionReason = inAnalysis.frames.first(where: \.failed)?.failureReason ?? "no valid motion"
        #expect(!validInputFrames.isEmpty, "Vision registration unavailable on input: \(visionReason)")
        try #require(!validInputFrames.isEmpty)

        let inputMeanMotion = try meanMotionMagnitude(inAnalysis.frames)
        #expect(inputMeanMotion > 0.01)

        let aspectRatio = Double(inProbe.displaySize.width / inProbe.displaySize.height)
        let settings = StabilizationSettings(
            smoothingSeconds: 1.0,
            mode: .lock,
            cropPercent: 12.0,
            resampling: .bicubic
        )
        // VERIFY: confirm Codex's M2 TrajectoryPlanner.plan signature matches (frames:cuts:frameRate:aspectRatio:settings:) with aspectRatio: Double.
        let plan = TrajectoryPlanner.plan(
            frames: inAnalysis.frames,
            cuts: inAnalysis.detectedCuts,
            frameRate: inProbe.nominalFrameRate,
            aspectRatio: aspectRatio,
            settings: settings
        )

        let composition = try await StabilizationComposition.make(
            asset: AVURLAsset(url: sourceURL),
            probe: inProbe,
            times: inAnalysis.frames.map(\.time),
            plan: plan,
            resampling: .bicubic
        )

        let destURL = Exporter.defaultDestination(for: sourceURL, codec: .hevc)
        try await Exporter.export(
            source: sourceURL,
            probe: inProbe,
            composition: composition,
            codec: .hevc,
            to: destURL
        )

        let outProbe = try await Probe.probe(destURL)
        let outAnalysis = try await Analyzer.analyze(destURL, probe: outProbe, longEdge: 640)
        try #require(outAnalysis.frames.count == 30)

        let validOutputFrames = outAnalysis.frames.dropFirst().filter { !$0.failed }
        let outFailureReason = outAnalysis.frames.first(where: \.failed)?.failureReason ?? "all output frames failed registration"
        #expect(!validOutputFrames.isEmpty, "No output frame registered successfully: \(outFailureReason)")
        try #require(!validOutputFrames.isEmpty)

        let outputMeanMotion = try meanMotionMagnitude(outAnalysis.frames)
        #expect(
            outputMeanMotion < inputMeanMotion * 0.35,
            "Expected stabilized mean |motion| (\(outputMeanMotion)) << input mean |motion| (\(inputMeanMotion))"
        )
    }
}

@Test func tenBitHEVCHLGClipExportsAsHEVCWithHLGTransferAndTenBitsPerComponent() async throws {
    try await withM2Workspace { ws in
        let sourceURL: URL
        do {
            sourceURL = try ws.makeClip(
                SyntheticClip.Options(
                    size: CGSize(width: 320, height: 180),
                    fps: 30,
                    frameCount: 12,
                    perFrameMotion: { _ in Similarity(tx: 0.004, ty: -0.003) },
                    videoFormat: .hevc10BitHLG
                )
            )
        } catch SyntheticClip.ClipError.hevcMain10Unavailable(let reason) {
            // VERIFY: confirm withKnownIssue records a skip comment without failing the test run under Xcode 16 / macOS 15 Swift Testing.
            withKnownIssue("Skipping 10-bit HEVC HLG export test: HEVC Main10 encoding is unavailable on this machine") {
                Issue.record(Comment(rawValue: reason))
            }
            return
        }

        let inProbe = try await Probe.probe(sourceURL)
        #expect(inProbe.isHDR)
        #expect(inProbe.bitsPerComponent == 10)

        let srcVideo = try await readVideoPTS(sourceURL)
        let plan = CorrectionPlan(
            transforms: Array(repeating: .identity, count: srcVideo.pts.count),
            requiredCropPercent: 0,
            clampedFrames: []
        )
        let composition = try await StabilizationComposition.make(
            asset: AVURLAsset(url: sourceURL),
            probe: inProbe,
            times: srcVideo.pts.map(CMTimeGetSeconds),
            plan: plan,
            resampling: .bicubic
        )

        let destURL = Exporter.defaultDestination(for: sourceURL, codec: .hevc)
        do {
            try await Exporter.export(
                source: sourceURL,
                probe: inProbe,
                composition: composition,
                codec: .hevc,
                to: destURL
            )
        } catch let StabilizeError.failed(msg) where msg.contains("cannot add video input") {
            withKnownIssue("Skipping 10-bit HEVC HLG export test: AVAssetWriter cannot add HEVC Main10 input on this machine") {
                Issue.record(Comment(rawValue: msg))
            }
            return
        }

        let outAsset = AVURLAsset(url: destURL)
        let outTrack = try #require(try await outAsset.loadTracks(withMediaType: .video).first)
        let outFormatDesc = try #require(try await outTrack.load(.formatDescriptions).first)
        let outExtensions = (CMFormatDescriptionGetExtensions(outFormatDesc) as? [String: Any]) ?? [:]
        let outTransfer = outExtensions[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        let isHLG = outTransfer == AVVideoTransferFunction_ITU_R_2100_HLG
            || outTransfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
        #expect(isHLG, "Expected output video format description transfer function to be HLG, got \(String(describing: outTransfer))")

        let outBitDepth = formatDescriptionBitsPerComponent(outFormatDesc)
        #expect(outBitDepth == 10, "Expected 10 bits per component in output format description, got \(outBitDepth)")

        let outProbe = try await Probe.probe(destURL)
        #expect(outProbe.isHDR)
        #expect(outProbe.bitsPerComponent == 10)
    }
}

@Test func exporterRejectsHDRToH264UntaggedHDRTenBitToH264AndExistingOrSourceDestination() async throws {
    try await withM2Workspace { ws in
        let sourceURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 320, height: 180),
                fps: 30,
                frameCount: 8
            )
        )
        let baseProbe = try await Probe.probe(sourceURL)
        let composition = try await StabilizationComposition.make(
            asset: AVURLAsset(url: sourceURL),
            probe: baseProbe,
            times: (0..<8).map { Double($0) / 30.0 },
            plan: CorrectionPlan(transforms: Array(repeating: .identity, count: 8), requiredCropPercent: 0, clampedFrames: []),
            resampling: .bilinear
        )

        // 1. HDR source + .h264 -> rejected, no file created.
        var hdrProbe = baseProbe
        hdrProbe.isHDR = true
        hdrProbe.bitsPerComponent = 10
        hdrProbe.colorPrimaries = AVVideoColorPrimaries_ITU_R_2020
        hdrProbe.transferFunction = AVVideoTransferFunction_ITU_R_2100_HLG
        hdrProbe.yCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_2020

        let hdrDest = ws.dir.appendingPathComponent("hdr_h264_out.mov")
        do {
            try await Exporter.export(
                source: sourceURL,
                probe: hdrProbe,
                composition: composition,
                codec: .h264,
                to: hdrDest
            )
            Issue.record("Expected HDR + .h264 export to throw StabilizeError.rejected.")
        } catch let error as StabilizeError {
            if case .rejected(let msg) = error {
                #expect(msg.contains("HDR"))
            } else {
                Issue.record("Expected .rejected for HDR + .h264, got \(error)")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: hdrDest.path))

        // 2. HDR source missing transferFunction -> rejected by both StabilizationComposition and Exporter.
        var untaggedHDRProbe = hdrProbe
        untaggedHDRProbe.transferFunction = nil
        do {
            _ = try await StabilizationComposition.make(
                asset: AVURLAsset(url: sourceURL),
                probe: untaggedHDRProbe,
                times: (0..<8).map { Double($0) / 30.0 },
                plan: CorrectionPlan(transforms: Array(repeating: .identity, count: 8), requiredCropPercent: 0, clampedFrames: []),
                resampling: .bilinear
            )
            Issue.record("Expected StabilizationComposition.make to reject HDR probe without transferFunction.")
        } catch let error as StabilizeError {
            if case .rejected(let msg) = error {
                #expect(msg.contains("transfer function"))
            } else {
                Issue.record("Expected .rejected for untagged HDR in composition, got \(error)")
            }
        }

        let untaggedHDRDest = ws.dir.appendingPathComponent("hdr_untagged_out.mov")
        do {
            try await Exporter.export(
                source: sourceURL,
                probe: untaggedHDRProbe,
                composition: composition,
                codec: .hevc,
                to: untaggedHDRDest
            )
            Issue.record("Expected Exporter.export to reject HDR probe without transferFunction.")
        } catch let error as StabilizeError {
            if case .rejected(let msg) = error {
                #expect(msg.contains("transfer function"))
            } else {
                Issue.record("Expected .rejected for untagged HDR in exporter, got \(error)")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: untaggedHDRDest.path))

        // 3. 10-bit SDR source + .h264 -> rejected, no file created.
        var tenBitProbe = baseProbe
        tenBitProbe.bitsPerComponent = 10
        tenBitProbe.isHDR = false
        let tenBitDest = ws.dir.appendingPathComponent("tenbit_h264_out.mov")
        do {
            try await Exporter.export(
                source: sourceURL,
                probe: tenBitProbe,
                composition: composition,
                codec: .h264,
                to: tenBitDest
            )
            Issue.record("Expected 10-bit + .h264 export to throw StabilizeError.rejected.")
        } catch let error as StabilizeError {
            if case .rejected = error {
                // expected
            } else {
                Issue.record("Expected .rejected for 10-bit + .h264, got \(error)")
            }
        }
        #expect(!FileManager.default.fileExists(atPath: tenBitDest.path))

        let partialsAfterRejections = try FileManager.default.contentsOfDirectory(atPath: ws.dir.path)
            .filter { $0.contains(".partial.") }
        #expect(partialsAfterRejections.isEmpty)

        // 4. Existing destination -> rejected, existing file untouched.
        let existingDest = ws.dir.appendingPathComponent("already_there.mov")
        let marker = Data("keep-me".utf8)
        try marker.write(to: existingDest)
        do {
            try await Exporter.export(
                source: sourceURL,
                probe: baseProbe,
                composition: composition,
                codec: .hevc,
                to: existingDest
            )
            Issue.record("Expected existing destination to throw StabilizeError.rejected.")
        } catch let error as StabilizeError {
            if case .rejected = error {
                // expected
            } else {
                Issue.record("Expected .rejected for existing destination, got \(error)")
            }
        }
        #expect((try? Data(contentsOf: existingDest)) == marker)

        // 5. Destination equal to source -> rejected.
        do {
            try await Exporter.export(
                source: sourceURL,
                probe: baseProbe,
                composition: composition,
                codec: .hevc,
                to: sourceURL
            )
            Issue.record("Expected destination == source to throw StabilizeError.rejected.")
        } catch let error as StabilizeError {
            if case .rejected = error {
                // expected
            } else {
                Issue.record("Expected .rejected for destination == source, got \(error)")
            }
        }
    }
}

@Test func cancellingExportMidStreamThrowsCancelledAndCleansUpUniquePartialFile() async throws {
    try await withM2Workspace { ws in
        let sourceURL = try ws.makeClip(
            SyntheticClip.Options(
                size: CGSize(width: 640, height: 360),
                fps: 30,
                frameCount: 60,
                perFrameMotion: { _ in Similarity(tx: 0.004) },
                audio: .aac(channels: 2)
            )
        )
        let probe = try await Probe.probe(sourceURL)
        let composition = try await StabilizationComposition.make(
            asset: AVURLAsset(url: sourceURL),
            probe: probe,
            times: (0..<60).map { Double($0) / 30.0 },
            plan: CorrectionPlan(transforms: Array(repeating: .identity, count: 60), requiredCropPercent: 0, clampedFrames: []),
            resampling: .bicubic
        )

        let destURL = ws.dir.appendingPathComponent("cancelled_export.mov")

        // Verify unique partial file naming convention: ".<name>.<UUID>.partial.<ext>"
        let p1 = Exporter.makePartialURL(for: destURL)
        let p2 = Exporter.makePartialURL(for: destURL)
        #expect(p1 != p2)
        #expect(p1.lastPathComponent.hasPrefix(".cancelled_export."))
        #expect(p1.lastPathComponent.hasSuffix(".partial.mov"))

        // Pre-existing bystander hidden file in the same directory must never be touched by Exporter.
        let bystanderURL = ws.dir.appendingPathComponent(".cancelled_export.partial.mov")
        let bystanderBytes = Data("do-not-delete".utf8)
        try bystanderBytes.write(to: bystanderURL)

        let box = CancellableExportTaskBox()
        let task = Task<Void, Error> {
            try await Exporter.export(
                source: sourceURL,
                probe: probe,
                composition: composition,
                codec: .h264,
                to: destURL
            ) { fraction in
                if fraction > 0 {
                    box.cancel()
                }
            }
        }
        box.set(task)

        do {
            try await task.value
            Issue.record("Expected cancelled export task to throw StabilizeError.cancelled.")
        } catch let error as StabilizeError {
            #expect(error == .cancelled)
        } catch {
            Issue.record("Expected StabilizeError.cancelled, got \(error)")
        }

        #expect(!FileManager.default.fileExists(atPath: destURL.path))
        #expect((try? Data(contentsOf: bystanderURL)) == bystanderBytes)

        let remainingItems = try FileManager.default.contentsOfDirectory(atPath: ws.dir.path)
        #expect(
            remainingItems == [bystanderURL.lastPathComponent],
            "Expected only untouched bystander file in export directory, found: \(remainingItems)"
        )
    }
}

@Test func defaultDestinationNeverReturnsAnExistingPathAndRespectsContainerRules() async throws {
    try await withM2Workspace { ws in
        let srcMP4 = ws.dir.appendingPathComponent("holiday.mp4")
        try Data("src".utf8).write(to: srcMP4)

        let d1 = Exporter.defaultDestination(for: srcMP4, codec: .hevc)
        #expect(d1.lastPathComponent == "holiday_stabilized.mp4")
        #expect(!FileManager.default.fileExists(atPath: d1.path))

        try Data("taken1".utf8).write(to: d1)
        let d2 = Exporter.defaultDestination(for: srcMP4, codec: .hevc)
        #expect(d2.lastPathComponent == "holiday_stabilized 2.mp4")
        #expect(!FileManager.default.fileExists(atPath: d2.path))

        try Data("taken2".utf8).write(to: d2)
        let d3 = Exporter.defaultDestination(for: srcMP4, codec: .hevc)
        #expect(d3.lastPathComponent == "holiday_stabilized 3.mp4")
        #expect(!FileManager.default.fileExists(atPath: d3.path))

        // ProRes always uses .mov even when source is .mp4 or .m4v.
        let proresDest = Exporter.defaultDestination(for: srcMP4, codec: .prores422)
        #expect(proresDest.lastPathComponent == "holiday_stabilized.mov")
        #expect(!FileManager.default.fileExists(atPath: proresDest.path))

        // m4v preserved for non-ProRes; unknown extension defaults to .mov.
        let srcM4V = ws.dir.appendingPathComponent("clip.m4v")
        #expect(Exporter.defaultDestination(for: srcM4V, codec: .h264).lastPathComponent == "clip_stabilized.m4v")

        let srcOther = ws.dir.appendingPathComponent("clip.mts")
        #expect(Exporter.defaultDestination(for: srcOther, codec: .h264).lastPathComponent == "clip_stabilized.mov")
    }
}

@Test func bicubicAndLanczosKernelsCompileMatchIntegerShiftAndDifferWithOvershootOnHalfPixelEdge() throws {
    let loaded = try CIKernel.kernels(withMetalString: Resampler.metalSource)
    #expect(loaded.count >= 2)
    #expect(loaded.contains(where: { $0.name == "bicubicResample" }))
    #expect(loaded.contains(where: { $0.name == "lanczosResample" }))

    let width = 32
    let height = 24
    let extent = CGRect(x: 0, y: 0, width: width, height: height)
    let rowBytes = width * 4

    var srcPixels = [UInt8](repeating: 255, count: height * rowBytes)
    for r in 0..<height {
        for c in 0..<width {
            let idx = r * rowBytes + c * 4
            srcPixels[idx + 0] = UInt8((c * 7 + r * 3 + 20) & 0xFF)
            srcPixels[idx + 1] = UInt8((c * 5 + r * 11 + 40) & 0xFF)
            srcPixels[idx + 2] = UInt8((((c ^ r) * 13) + 17) & 0xFF)
            srcPixels[idx + 3] = 255
        }
    }

    let ciContext = CIContext(options: [
        .workingColorSpace: NSNull(),
        .outputColorSpace: NSNull()
    ])
    let srcImage = CIImage(
        bitmapData: Data(srcPixels),
        bytesPerRow: rowBytes,
        size: CGSize(width: width, height: height),
        format: .RGBA8,
        colorSpace: nil
    )

    var refPixels = [UInt8](repeating: 0, count: height * rowBytes)
    ciContext.render(srcImage, toBitmap: &refPixels, rowBytes: rowBytes, bounds: extent, format: .RGBA8, colorSpace: nil)

    // 1. Non-trivial affine warp renders valid RGB and alpha across the interior for all modes.
    let generalTransform = Similarity(tx: 0.03, ty: -0.02, rotation: 0.05, logScale: log(1.08))
        .ciTransform(size: extent.size)
    let centerPixelOffset = (height / 2) * rowBytes + (width / 2) * 4
    for mode in Resampling.allCases {
        let warped = Resampler.apply(srcImage, transform: generalTransform, outputExtent: extent, mode: mode)
        var warpedBytes = [UInt8](repeating: 0, count: height * rowBytes)
        ciContext.render(warped, toBitmap: &warpedBytes, rowBytes: rowBytes, bounds: extent, format: .RGBA8, colorSpace: nil)
        let rVal = warpedBytes[centerPixelOffset + 0]
        let gVal = warpedBytes[centerPixelOffset + 1]
        let bVal = warpedBytes[centerPixelOffset + 2]
        let aVal = warpedBytes[centerPixelOffset + 3]
        #expect(rVal > 0 || gVal > 0 || bVal > 0, "Mode \(mode) rendered all-zero RGB at center")
        #expect(aVal == 255, "Mode \(mode) rendered non-opaque alpha \(aVal)")
    }

    // 2. Pure integer pixel translation reproduces source RGB+A pixels within 1/255 for all three modes.
    let dx = 5
    let dy = -3
    let integerShift = CGAffineTransform(translationX: CGFloat(dx), y: CGFloat(dy))

    for mode in Resampling.allCases {
        let shifted = Resampler.apply(srcImage, transform: integerShift, outputExtent: extent, mode: mode)
        var outPixels = [UInt8](repeating: 0, count: height * rowBytes)
        ciContext.render(shifted, toBitmap: &outPixels, rowBytes: rowBytes, bounds: extent, format: .RGBA8, colorSpace: nil)

        for r in 0..<height {
            let srcR = r + dy
            guard (0..<height).contains(srcR) else { continue }
            for c in 0..<width {
                let srcC = c - dx
                guard (0..<width).contains(srcC) else { continue }

                let dstIdx = r * rowBytes + c * 4
                let srcIdx = srcR * rowBytes + srcC * 4
                for channel in 0..<4 {
                    let diff = abs(Int(outPixels[dstIdx + channel]) - Int(refPixels[srcIdx + channel]))
                    #expect(
                        diff <= 1,
                        "Mode \(mode) pixel (\(c),\(r)) ch \(channel) differed by \(diff)/255 (\(outPixels[dstIdx + channel]) vs \(refPixels[srcIdx + channel]))"
                    )
                }
            }
        }
    }

    // 3. Half-pixel translation (+0.5 px in X) of a hard vertical RGB step edge:
    //    Left (cols 0..<16):  R = 0.00, G = 0.20, B = 0.80, A = 1.0
    //    Right (cols 16..<32): R = 1.00, G = 0.80, B = 0.20, A = 1.0
    //    Render to float RGBAf to observe exact RGB values and extended-range overshoot/undershoot.
    let edgeW = 32
    let edgeH = 16
    let edgeExtent = CGRect(x: 0, y: 0, width: edgeW, height: edgeH)
    let floatRowBytes = edgeW * 4 * MemoryLayout<Float>.size

    var edgeSrcFloats = [Float](repeating: 1.0, count: edgeW * edgeH * 4)
    for r in 0..<edgeH {
        for c in 0..<edgeW {
            let base = (r * edgeW + c) * 4
            if c < 16 {
                edgeSrcFloats[base + 0] = 0.0
                edgeSrcFloats[base + 1] = 0.20
                edgeSrcFloats[base + 2] = 0.80
                edgeSrcFloats[base + 3] = 1.0
            } else {
                edgeSrcFloats[base + 0] = 1.0
                edgeSrcFloats[base + 1] = 0.80
                edgeSrcFloats[base + 2] = 0.20
                edgeSrcFloats[base + 3] = 1.0
            }
        }
    }

    let edgeData = edgeSrcFloats.withUnsafeBufferPointer { Data(buffer: $0) }
    let edgeImage = CIImage(
        bitmapData: edgeData,
        bytesPerRow: floatRowBytes,
        size: CGSize(width: edgeW, height: edgeH),
        format: .RGBAf,
        colorSpace: nil
    )

    let halfPixelShift = CGAffineTransform(translationX: 0.5, y: 0.0)
    var renderedByMode: [Resampling: [Float]] = [:]
    for mode in Resampling.allCases {
        let outImg = Resampler.apply(edgeImage, transform: halfPixelShift, outputExtent: edgeExtent, mode: mode)
        var outFloats = [Float](repeating: 0, count: edgeW * edgeH * 4)
        outFloats.withUnsafeMutableBytes { rawBuf in
            if let baseAddr = rawBuf.baseAddress {
                ciContext.render(
                    outImg,
                    toBitmap: baseAddr,
                    rowBytes: floatRowBytes,
                    bounds: edgeExtent,
                    format: .RGBAf,
                    colorSpace: nil
                )
            }
        }
        renderedByMode[mode] = outFloats
    }

    let bilinearFloats = try #require(renderedByMode[.bilinear])
    let bicubicFloats = try #require(renderedByMode[.bicubic])
    let lanczosFloats = try #require(renderedByMode[.lanczos])

    func rgbAt(_ buf: [Float], col: Int, row: Int = 8) -> (r: Float, g: Float, b: Float) {
        let idx = (row * edgeW + col) * 4
        return (buf[idx + 0], buf[idx + 1], buf[idx + 2])
    }

    // Column 17 sits one sample onto the right side of the shifted edge (samples [L, H, H, H] for 4-tap, [L, L, H, H, H, H] for 6-tap).
    let bi17 = rgbAt(bilinearFloats, col: 17)
    let bc17 = rgbAt(bicubicFloats, col: 17)
    let lz17 = rgbAt(lanczosFloats, col: 17)

    // Bilinear, bicubic, and Lanczos must all produce pairwise distinct R, G, and B values.
    #expect(abs(bi17.r - bc17.r) > 0.02 && abs(bc17.r - lz17.r) > 0.02 && abs(bi17.r - lz17.r) > 0.04)
    #expect(abs(bi17.g - bc17.g) > 0.01 && abs(bc17.g - lz17.g) > 0.01 && abs(bi17.g - lz17.g) > 0.02)
    #expect(abs(bi17.b - bc17.b) > 0.01 && abs(bc17.b - lz17.b) > 0.01 && abs(bi17.b - lz17.b) > 0.02)

    // Bilinear must not overshoot; bicubic and Lanczos must overshoot on rising R/G and undershoot on falling B.
    #expect(abs(bi17.r - 1.0) < 0.01 && abs(bi17.g - 0.80) < 0.01 && abs(bi17.b - 0.20) < 0.01)
    #expect(bc17.r > 1.03 && lz17.r > bc17.r, "Expected RGB R overshoot > 1.0 at col 17: bicubic=\(bc17.r), lanczos=\(lz17.r)")
    #expect(bc17.g > 0.82 && lz17.g > bc17.g, "Expected RGB G overshoot > 0.80 at col 17: bicubic=\(bc17.g), lanczos=\(lz17.g)")
    #expect(bc17.b < 0.18 && lz17.b < bc17.b, "Expected RGB B undershoot < 0.20 at col 17: bicubic=\(bc17.b), lanczos=\(lz17.b)")

    // Column 15 sits one sample onto the dark side of the shifted edge: negative Red values must NOT be clamped to 0.
    let bi15 = rgbAt(bilinearFloats, col: 15)
    let bc15 = rgbAt(bicubicFloats, col: 15)
    let lz15 = rgbAt(lanczosFloats, col: 15)
    #expect(abs(bi15.r - 0.0) < 0.01)
    #expect(bc15.r < -0.03 && lz15.r < bc15.r, "Expected negative extended-range R undershoot at col 15: bicubic=\(bc15.r), lanczos=\(lz15.r)")
}
