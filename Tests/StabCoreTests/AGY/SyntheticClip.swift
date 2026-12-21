import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
@testable import StabCore

enum SyntheticClip {
    enum ClipError: Error {
        case hevcMain10Unavailable(String)
    }

    enum AudioKind {
        case none
        case lpcm(channels: Int = 2)
        case aac(channels: Int = 2)
    }

    enum VideoFormat {
        case h264SDR
        case hevc10BitHLG
    }

    struct StoredCornerMarker {
        /// Rectangle in stored Core Image coordinates (origin bottom-left, `0..<size.width` by `0..<size.height`).
        var rect: CGRect
        var color: CIColor = CIColor(red: 0.0, green: 1.0, blue: 0.0, alpha: 1.0)
        /// Multiplier applied to the background texture RGB before compositing the marker so contrast is unambiguous.
        var backgroundDimFactor: CGFloat = 0.25
    }

    struct Options {
        /// Stored (encoded) pixel dimensions before `preferredTransform`.
        var size: CGSize = CGSize(width: 640, height: 360)
        var fps: Int32 = 30
        var frameCount: Int = 45
        /// Optional explicit per-frame presentation timestamps for VFR clips (strictly increasing).
        /// When non-nil, overrides `frameCount` and uniform `1 / fps` frame spacing.
        var framePTS: [CMTime]? = nil
        /// Motion in normalized DISPLAY coordinates from frame `i - 1` to frame `i` (`i >= 1`).
        var perFrameMotion: (Int) -> Similarity = { _ in .identity }
        var preferredTransform: CGAffineTransform = .identity
        /// Optional single frame index (`>= 1`) where the scene switches cleanly to an unrelated texture.
        var cutAtFrame: Int? = nil
        /// Optional set of frame indices (`>= 1`) where the scene switches cleanly to a new unrelated texture.
        var cutsAtFrames: Set<Int> = []
        var audio: AudioKind = .none
        /// When non-empty, writes multiple audio tracks in order (overrides single `audio`).
        var audioTracks: [AudioKind] = []
        var videoFormat: VideoFormat = .h264SDR
        /// Optional asymmetric marker drawn directly in stored-frame coordinates (before `preferredTransform`).
        var storedCornerMarker: StoredCornerMarker? = nil
    }

    /// Writes a synthetic `.mov` clip to a fresh unique file inside a fresh temporary directory and returns its URL.
    @discardableResult
    static func generate(options: Options = Options()) throws -> URL {
        let uniqueDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyntheticClip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: uniqueDir, withIntermediateDirectories: true)
        let url = uniqueDir.appendingPathComponent("clip-\(UUID().uuidString).mov")

        let storedWidth = Int(options.size.width.rounded())
        let storedHeight = Int(options.size.height.rounded())
        let transformedRect = CGRect(origin: .zero, size: options.size).applying(options.preferredTransform)
        let displaySize = CGSize(width: abs(transformedRect.width), height: abs(transformedRect.height))

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let videoSettings: [String: Any]
        let bufferPixelFormat: OSType
        switch options.videoFormat {
        case .h264SDR:
            videoSettings = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: storedWidth,
                AVVideoHeightKey: storedHeight,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: max(storedWidth * storedHeight * 12, 4_000_000)
                ]
            ]
            bufferPixelFormat = kCVPixelFormatType_32BGRA
        case .hevc10BitHLG:
            videoSettings = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: storedWidth,
                AVVideoHeightKey: storedHeight,
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
                ],
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: max(storedWidth * storedHeight * 16, 6_000_000),
                    AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String
                ]
            ]
            bufferPixelFormat = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        }

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = options.preferredTransform
        guard writer.canAdd(videoInput) else {
            if options.videoFormat == .hevc10BitHLG {
                throw ClipError.hevcMain10Unavailable("AVAssetWriter cannot add HEVC Main10 video input on this machine.")
            }
            throw NSError(domain: "SyntheticClip", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot add video input"])
        }
        writer.add(videoInput)

        let sourceBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: bufferPixelFormat,
            kCVPixelBufferWidthKey as String: storedWidth,
            kCVPixelBufferHeightKey as String: storedHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: sourceBufferAttributes
        )

        let totalVideoFrames = options.framePTS?.count ?? options.frameCount
        let nominalStep = 1.0 / Double(max(1, options.fps))
        let clipDurationSeconds: Double
        if let ptsList = options.framePTS, let lastPTS = ptsList.last {
            clipDurationSeconds = max(nominalStep, CMTimeGetSeconds(lastPTS) + nominalStep)
        } else {
            clipDurationSeconds = Double(totalVideoFrames) * nominalStep
        }

        let requestedAudioKinds: [AudioKind]
        if !options.audioTracks.isEmpty {
            requestedAudioKinds = options.audioTracks
        } else {
            switch options.audio {
            case .none:
                requestedAudioKinds = []
            default:
                requestedAudioKinds = [options.audio]
            }
        }

        var audioStates: [AudioWriterState] = []
        audioStates.reserveCapacity(requestedAudioKinds.count)
        for (idx, kind) in requestedAudioKinds.enumerated() {
            if let state = try makeAudioWriterState(
                kind: kind,
                trackIndex: idx,
                writer: writer,
                durationSeconds: clipDurationSeconds
            ) {
                audioStates.append(state)
            }
        }

        guard writer.startWriting() else {
            let errDesc = writer.error?.localizedDescription ?? "AVAssetWriter.startWriting() failed"
            if options.videoFormat == .hevc10BitHLG {
                throw ClipError.hevcMain10Unavailable("AVAssetWriter failed starting HEVC Main10 encode: \(errDesc)")
            }
            throw writer.error ?? NSError(
                domain: "SyntheticClip",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: errDesc]
            )
        }
        let initialSessionTime = options.framePTS?.first.map { CMTimeMinimum(.zero, $0) } ?? .zero
        writer.startSession(atSourceTime: initialSessionTime)

        var cutFrames = options.cutsAtFrames
        if let singleCut = options.cutAtFrame {
            cutFrames.insert(singleCut)
        }

        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        // VERIFY: confirm CGColorSpace.itur_2100_HLG name constant is available on macOS 15 for rendering 10-bit HLG CVPixelBuffers.
        let hlgColorSpace = CGColorSpace(name: CGColorSpace.itur_2100_HLG) ?? CGColorSpace(name: CGColorSpace.itur_2020)

        var scenesBySeed: [Int: CIImage] = [0: makeTexturedScene(seed: 0)]
        let displayToStored = ciDisplayToStoredTransform(
            storedSize: options.size,
            displaySize: displaySize,
            preferredTransform: options.preferredTransform
        )
        let storedBounds = CGRect(origin: .zero, size: options.size)

        var cumulative = Similarity.identity
        var currentSceneSeed = 0
        var videoIndex = 0
        var videoDone = totalVideoFrames <= 0
        if videoDone {
            videoInput.markAsFinished()
        }

        let audioChunkFrames = 1024
        let waitDeadline = Date().addingTimeInterval(30.0)

        while !videoDone || audioStates.contains(where: { !$0.done }) {
            try checkWriterHealthy(writer)

            let videoReady = !videoDone && videoInput.isReadyForMoreMediaData
            var earliestReadyAudioIndex: Int? = nil
            var earliestReadyAudioTime = Double.greatestFiniteMagnitude
            for i in audioStates.indices {
                if !audioStates[i].done && audioStates[i].input.isReadyForMoreMediaData {
                    let t = Double(audioStates[i].framesWritten) / audioStates[i].sampleRate
                    if t < earliestReadyAudioTime {
                        earliestReadyAudioTime = t
                        earliestReadyAudioIndex = i
                    }
                }
            }

            if !videoReady && earliestReadyAudioIndex == nil {
                try checkWriterHealthy(writer)
                if Date() > waitDeadline {
                    writer.cancelWriting()
                    throw NSError(
                        domain: "SyntheticClip",
                        code: 7,
                        userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for AVAssetWriter inputs to become ready"]
                    )
                }
                Thread.sleep(forTimeInterval: 0.001)
                continue
            }

            let writeVideoNext: Bool
            if videoReady, let _ = earliestReadyAudioIndex {
                let nextVideoTime: Double
                if let ptsList = options.framePTS {
                    nextVideoTime = CMTimeGetSeconds(ptsList[videoIndex])
                } else {
                    nextVideoTime = Double(videoIndex) / Double(max(1, options.fps))
                }
                writeVideoNext = nextVideoTime <= earliestReadyAudioTime
            } else {
                writeVideoNext = videoReady
            }

            if writeVideoNext {
                if videoIndex > 0 && cutFrames.contains(videoIndex) {
                    currentSceneSeed += 1
                    if scenesBySeed[currentSceneSeed] == nil {
                        scenesBySeed[currentSceneSeed] = makeTexturedScene(seed: currentSceneSeed)
                    }
                    cumulative = .identity
                } else if videoIndex > 0 {
                    cumulative = options.perFrameMotion(videoIndex).composed(after: cumulative)
                }

                guard let pool = adaptor.pixelBufferPool else {
                    try checkWriterHealthy(writer)
                    throw NSError(
                        domain: "SyntheticClip",
                        code: 3,
                        userInfo: [NSLocalizedDescriptionKey: "Missing AVAssetWriterInputPixelBufferAdaptor pool"]
                    )
                }
                var pixelBufferOut: CVPixelBuffer?
                let cvStatus = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBufferOut)
                guard cvStatus == kCVReturnSuccess, let pixelBuffer = pixelBufferOut else {
                    throw NSError(
                        domain: "SyntheticClip",
                        code: Int(cvStatus),
                        userInfo: [NSLocalizedDescriptionKey: "CVPixelBuffer allocation failed (\(cvStatus))"]
                    )
                }

                let baseScene = scenesBySeed[currentSceneSeed] ?? makeTexturedScene(seed: currentSceneSeed)
                let displayImage = baseScene
                    .transformed(by: cumulative.ciTransform(size: displaySize))
                    .cropped(to: CGRect(origin: .zero, size: displaySize))
                var storedImage = displayImage
                    .transformed(by: displayToStored)
                    .cropped(to: storedBounds)

                if let marker = options.storedCornerMarker {
                    let dim = marker.backgroundDimFactor
                    storedImage = storedImage.applyingFilter("CIColorMatrix", parameters: [
                        "inputRVector": CIVector(x: dim, y: 0, z: 0, w: 0),
                        "inputGVector": CIVector(x: 0, y: dim, z: 0, w: 0),
                        "inputBVector": CIVector(x: 0, y: 0, z: dim, w: 0),
                        "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)
                    ])
                    let patch = CIImage(color: marker.color).cropped(to: marker.rect.intersection(storedBounds))
                    storedImage = patch.composited(over: storedImage).cropped(to: storedBounds)
                }

                switch options.videoFormat {
                case .h264SDR:
                    ciContext.render(storedImage, to: pixelBuffer)
                case .hevc10BitHLG:
                    CVBufferSetAttachment(
                        pixelBuffer,
                        kCVImageBufferColorPrimariesKey,
                        kCVImageBufferColorPrimaries_ITU_R_2020,
                        .shouldPropagate
                    )
                    CVBufferSetAttachment(
                        pixelBuffer,
                        kCVImageBufferTransferFunctionKey,
                        kCVImageBufferTransferFunction_ITU_R_2100_HLG,
                        .shouldPropagate
                    )
                    CVBufferSetAttachment(
                        pixelBuffer,
                        kCVImageBufferYCbCrMatrixKey,
                        kCVImageBufferYCbCrMatrix_ITU_R_2020,
                        .shouldPropagate
                    )
                    ciContext.render(storedImage, to: pixelBuffer, bounds: storedBounds, colorSpace: hlgColorSpace)
                }

                let pts: CMTime
                if let ptsList = options.framePTS {
                    pts = ptsList[videoIndex]
                } else {
                    pts = CMTime(value: CMTimeValue(videoIndex), timescale: options.fps)
                }
                guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
                    let errDesc = writer.error?.localizedDescription
                        ?? "Failed appending video frame \(videoIndex) (writer status \(writer.status.rawValue))"
                    if options.videoFormat == .hevc10BitHLG && videoIndex == 0 {
                        writer.cancelWriting()
                        throw ClipError.hevcMain10Unavailable("HEVC Main10 encoder rejected initial frame: \(errDesc)")
                    }
                    throw writer.error ?? NSError(
                        domain: "SyntheticClip",
                        code: 4,
                        userInfo: [NSLocalizedDescriptionKey: errDesc]
                    )
                }

                videoIndex += 1
                if videoIndex >= totalVideoFrames {
                    videoInput.markAsFinished()
                    videoDone = true
                }
            } else if let audioIdx = earliestReadyAudioIndex {
                let remaining = audioStates[audioIdx].totalFrames - audioStates[audioIdx].framesWritten
                if remaining <= 0 {
                    audioStates[audioIdx].input.markAsFinished()
                    audioStates[audioIdx].done = true
                } else {
                    let chunkCount = min(audioChunkFrames, remaining)
                    let sampleBuffer = try makeSineAudioSampleBuffer(
                        formatDesc: audioStates[audioIdx].formatDesc,
                        channels: audioStates[audioIdx].channels,
                        sampleRate: Int32(audioStates[audioIdx].sampleRate),
                        baseFrequencyHz: audioStates[audioIdx].baseFrequencyHz,
                        startFrame: audioStates[audioIdx].framesWritten,
                        frameCount: chunkCount
                    )
                    guard audioStates[audioIdx].input.append(sampleBuffer) else {
                        throw writer.error ?? NSError(
                            domain: "SyntheticClip",
                            code: 6,
                            userInfo: [NSLocalizedDescriptionKey: "Failed appending audio on track \(audioIdx) at frame \(audioStates[audioIdx].framesWritten) (writer status \(writer.status.rawValue))"]
                        )
                    }
                    audioStates[audioIdx].framesWritten += chunkCount
                    if audioStates[audioIdx].framesWritten >= audioStates[audioIdx].totalFrames {
                        audioStates[audioIdx].input.markAsFinished()
                        audioStates[audioIdx].done = true
                    }
                }
            }
        }

        try checkWriterHealthy(writer)
        if let ptsList = options.framePTS, let lastPTS = ptsList.last {
            let tailDuration = CMTime(value: 1, timescale: max(1, options.fps))
            writer.endSession(atSourceTime: CMTimeAdd(lastPTS, tailDuration))
        }
        if let finishError = try finishWritingSync(writer) {
            throw finishError
        }
        return url
    }

    // MARK: - Helpers

    private struct AudioWriterState {
        let input: AVAssetWriterInput
        let formatDesc: CMAudioFormatDescription
        let channels: UInt32
        let sampleRate: Float64
        let baseFrequencyHz: Double
        let totalFrames: Int
        var framesWritten: Int = 0
        var done: Bool = false
    }

    private static func checkWriterHealthy(_ writer: AVAssetWriter) throws {
        switch writer.status {
        case .writing:
            return
        case .failed:
            throw writer.error ?? NSError(
                domain: "SyntheticClip",
                code: 8,
                userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter entered .failed state"]
            )
        case .cancelled:
            throw writer.error ?? NSError(
                domain: "SyntheticClip",
                code: 9,
                userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter was cancelled"]
            )
        default:
            throw writer.error ?? NSError(
                domain: "SyntheticClip",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "Unexpected AVAssetWriter status \(writer.status.rawValue)"]
            )
        }
    }

    /// Builds a rich multi-scale infinite texture distinct for every `seed` (`0, 1, 2, ...`).
    private static func makeTexturedScene(seed: Int) -> CIImage {
        let palettes: [(CIColor, CIColor, CIColor, CIColor)] = [
            (
                CIColor(red: 0.86, green: 0.86, blue: 0.86),
                CIColor(red: 0.14, green: 0.14, blue: 0.14),
                CIColor(red: 0.72, green: 0.40, blue: 0.20, alpha: 0.45),
                CIColor(red: 0.20, green: 0.50, blue: 0.82, alpha: 0.45)
            ),
            (
                CIColor(red: 0.20, green: 0.78, blue: 0.34),
                CIColor(red: 0.86, green: 0.18, blue: 0.56),
                CIColor(red: 0.92, green: 0.88, blue: 0.18, alpha: 0.50),
                CIColor(red: 0.12, green: 0.22, blue: 0.65, alpha: 0.50)
            ),
            (
                CIColor(red: 0.12, green: 0.34, blue: 0.90),
                CIColor(red: 0.95, green: 0.68, blue: 0.12),
                CIColor(red: 0.15, green: 0.85, blue: 0.82, alpha: 0.48),
                CIColor(red: 0.78, green: 0.14, blue: 0.18, alpha: 0.48)
            ),
            (
                CIColor(red: 0.68, green: 0.22, blue: 0.88),
                CIColor(red: 0.22, green: 0.85, blue: 0.74),
                CIColor(red: 0.95, green: 0.42, blue: 0.25, alpha: 0.46),
                CIColor(red: 0.18, green: 0.18, blue: 0.24, alpha: 0.46)
            )
        ]

        let idx = ((seed % palettes.count) + palettes.count) % palettes.count
        let (primaryA, primaryB, accentA, accentB) = palettes[idx]

        let largeWidths: [Double] = [48.0, 84.0, 30.0, 108.0]
        let fineWidths: [Double] = [19.0, 13.0, 25.0, 11.0]
        let angles: [CGFloat] = [0.37, -0.81, 1.18, -0.44]
        let blurRadii: [Double] = [3.5, 6.5, 1.8, 9.0]

        let s = CGFloat(seed)
        let checkerLarge = CIFilter(
            name: "CICheckerboardGenerator",
            parameters: [
                "inputCenter": CIVector(x: 17.0 + s * 61.0, y: 29.0 - s * 47.0),
                "inputColor0": primaryA,
                "inputColor1": primaryB,
                "inputWidth": largeWidths[idx],
                "inputSharpness": 0.85
            ]
        )!.outputImage!.transformed(by: CGAffineTransform(rotationAngle: CGFloat(idx) * 0.29))

        let checkerFine = CIFilter(
            name: "CICheckerboardGenerator",
            parameters: [
                "inputCenter": CIVector(x: -11.0 + s * 37.0, y: 7.0 + s * 53.0),
                "inputColor0": accentA,
                "inputColor1": accentB,
                "inputWidth": fineWidths[idx],
                "inputSharpness": 0.8
            ]
        )!.outputImage!.transformed(by: CGAffineTransform(rotationAngle: angles[idx] + s * 0.13))

        var composed = checkerFine.composited(over: checkerLarge)

        if let random = CIFilter(name: "CIRandomGenerator")?.outputImage {
            let shifted = random.transformed(by: CGAffineTransform(
                translationX: s * 512.0,
                y: s * 377.0
            ))
            let blurred = shifted.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blurRadii[idx]])
            let translucent = blurred.applyingFilter("CIColorMatrix", parameters: [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.55)
            ])
            composed = translucent.composited(over: composed)
        }
        return composed
    }

    /// Maps Core Image display space (bottom-left origin, `0..<displaySize`) back to stored pixel space (`0..<storedSize`).
    private static func ciDisplayToStoredTransform(
        storedSize: CGSize,
        displaySize: CGSize,
        preferredTransform: CGAffineTransform
    ) -> CGAffineTransform {
        // Convert CI stored (y-up) -> QuickTime stored (y-down) -> preferredTransform -> normalize origin -> CI display (y-up).
        let storedToTopLeft = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: storedSize.height)
        let box = CGRect(origin: .zero, size: storedSize).applying(preferredTransform)
        let normalizeOrigin = CGAffineTransform(translationX: -box.minX, y: -box.minY)
        let topLeftToDisplayCI = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: displaySize.height)

        let storedCIToDisplayCI = storedToTopLeft
            .concatenating(preferredTransform)
            .concatenating(normalizeOrigin)
            .concatenating(topLeftToDisplayCI)
        return storedCIToDisplayCI.inverted()
    }

    private static func makeAudioWriterState(
        kind: AudioKind,
        trackIndex: Int,
        writer: AVAssetWriter,
        durationSeconds: Double
    ) throws -> AudioWriterState? {
        let sampleRate: Float64 = 48_000.0
        let channelsInt: Int
        let settings: [String: Any]
        switch kind {
        case .none:
            return nil
        case .lpcm(let ch):
            channelsInt = ch
            settings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: ch,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        case .aac(let ch):
            channelsInt = ch
            settings = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: ch,
                AVEncoderBitRateKey: max(64_000, 64_000 * ch)
            ]
        }

        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw NSError(domain: "SyntheticClip", code: 5, userInfo: [NSLocalizedDescriptionKey: "Cannot add audio input"])
        }
        writer.add(input)

        let channels = UInt32(max(1, channelsInt))
        let bytesPerFrame = Int(channels) * 2
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: UInt32(bytesPerFrame),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(bytesPerFrame),
            mChannelsPerFrame: channels,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        guard fmtStatus == noErr, let formatDesc else {
            throw NSError(
                domain: "SyntheticClip",
                code: Int(fmtStatus),
                userInfo: [NSLocalizedDescriptionKey: "CMAudioFormatDescriptionCreate failed (\(fmtStatus))"]
            )
        }

        let totalFrames = max(1, Int((durationSeconds * sampleRate).rounded()))
        let baseFrequencyHz = 330.0 + Double(trackIndex) * 220.0
        return AudioWriterState(
            input: input,
            formatDesc: formatDesc,
            channels: channels,
            sampleRate: sampleRate,
            baseFrequencyHz: baseFrequencyHz,
            totalFrames: totalFrames
        )
    }

    private static func makeSineAudioSampleBuffer(
        formatDesc: CMAudioFormatDescription,
        channels: UInt32,
        sampleRate: Int32,
        baseFrequencyHz: Double,
        startFrame: Int,
        frameCount: Int
    ) throws -> CMSampleBuffer {
        let chCount = Int(channels)
        let totalSamples = frameCount * chCount
        let totalBytes = totalSamples * MemoryLayout<Int16>.size

        var pcmSamples = [Int16](repeating: 0, count: totalSamples)
        let sr = Double(sampleRate)
        let twoPi = 2.0 * Double.pi
        for f in 0..<frameCount {
            let t = Double(startFrame + f) / sr
            for ch in 0..<chCount {
                let freq = baseFrequencyHz * (1.0 + 0.25 * Double(ch))
                let phase = Double(ch) * 0.7
                let val = sin(twoPi * freq * t + phase) * 14_000.0
                pcmSamples[f * chCount + ch] = Int16(clamping: Int(val.rounded())).littleEndian
            }
        }

        var blockBuffer: CMBlockBuffer?
        let blkStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalBytes,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalBytes,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard blkStatus == kCMBlockBufferNoErr, let blockBuffer else {
            throw NSError(
                domain: "SyntheticClip",
                code: Int(blkStatus),
                userInfo: [NSLocalizedDescriptionKey: "CMBlockBufferCreateWithMemoryBlock failed (\(blkStatus))"]
            )
        }

        let replaceStatus = pcmSamples.withUnsafeBytes { rawBuf -> OSStatus in
            guard let baseAddr = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddr,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: totalBytes
            )
        }
        guard replaceStatus == kCMBlockBufferNoErr else {
            throw NSError(
                domain: "SyntheticClip",
                code: Int(replaceStatus),
                userInfo: [NSLocalizedDescriptionKey: "CMBlockBufferReplaceDataBytes failed (\(replaceStatus))"]
            )
        }

        let pts = CMTime(value: CMTimeValue(startFrame), timescale: sampleRate)
        var sampleBuffer: CMSampleBuffer?
        let smpStatus = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: CMItemCount(frameCount),
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        ) // VERIFY: confirm CMAudioSampleBufferCreateWithPacketDescriptions parameter labels in Swift on macOS 15 SDK.
        guard smpStatus == noErr, let sampleBuffer else {
            throw NSError(
                domain: "SyntheticClip",
                code: Int(smpStatus),
                userInfo: [NSLocalizedDescriptionKey: "CMAudioSampleBufferCreateWithPacketDescriptions failed (\(smpStatus))"]
            )
        }
        return sampleBuffer
    }

    private static func finishWritingSync(_ writer: AVAssetWriter) throws -> Error? {
        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting {
            semaphore.signal()
        }
        semaphore.wait()
        if writer.status == .completed {
            return nil
        }
        return writer.error ?? NSError(
            domain: "SyntheticClip",
            code: 11,
            userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter finishWriting ended with status \(writer.status.rawValue)"]
        )
    }
}
