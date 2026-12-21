import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
@testable import StabCore

enum SyntheticClip {
    enum AudioKind {
        case none
        case lpcm(channels: Int = 2)
        case aac(channels: Int = 2)
    }

    struct Options {
        /// Stored (encoded) pixel dimensions before `preferredTransform`.
        var size: CGSize = CGSize(width: 640, height: 360)
        var fps: Int32 = 30
        var frameCount: Int = 45
        /// Motion in normalized DISPLAY coordinates from frame `i - 1` to frame `i` (`i >= 1`).
        var perFrameMotion: (Int) -> Similarity = { _ in .identity }
        var preferredTransform: CGAffineTransform = .identity
        /// Optional frame index (`>= 1`) where the scene switches cleanly to an unrelated texture.
        var cutAtFrame: Int? = nil
        var audio: AudioKind = .none
    }

    /// Writes a synthetic H.264 `.mov` clip to `url` (or a new temporary `.mov` URL if nil) and returns the URL.
    @discardableResult
    static func generate(at targetURL: URL? = nil, options: Options = Options()) throws -> URL {
        let url = targetURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("synthetic-\(UUID().uuidString).mov")
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }

        let storedWidth = Int(options.size.width.rounded())
        let storedHeight = Int(options.size.height.rounded())
        let transformedRect = CGRect(origin: .zero, size: options.size).applying(options.preferredTransform)
        let displaySize = CGSize(width: abs(transformedRect.width), height: abs(transformedRect.height))

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: storedWidth,
            AVVideoHeightKey: storedHeight,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(storedWidth * storedHeight * 12, 4_000_000)
            ]
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = options.preferredTransform
        guard writer.canAdd(videoInput) else {
            throw NSError(domain: "SyntheticClip", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot add video input"])
        }
        writer.add(videoInput)

        let sourceBufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: storedWidth,
            kCVPixelBufferHeightKey as String: storedHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: sourceBufferAttributes
        )

        let audioInput = try makeAudioInput(kind: options.audio, writer: writer)

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "SyntheticClip", code: 2, userInfo: [NSLocalizedDescriptionKey: "startWriting failed"])
        }
        writer.startSession(atSourceTime: .zero)

        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let sceneA = makeTexturedScene(seed: 0)
        let sceneB = makeTexturedScene(seed: 1)
        let displayToStored = ciDisplayToStoredTransform(
            storedSize: options.size,
            displaySize: displaySize,
            preferredTransform: options.preferredTransform
        )

        var cumulative = Similarity.identity
        var useSecondScene = false

        for index in 0..<options.frameCount {
            if let cut = options.cutAtFrame, index == cut {
                useSecondScene = true
                cumulative = .identity
            } else if index > 0 {
                cumulative = options.perFrameMotion(index).composed(after: cumulative)
            }

            while !videoInput.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.002)
            }

            guard let pool = adaptor.pixelBufferPool else {
                throw NSError(domain: "SyntheticClip", code: 3, userInfo: [NSLocalizedDescriptionKey: "Missing pixelBufferPool"])
            }
            var pixelBufferOut: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBufferOut)
            guard status == kCVReturnSuccess, let pixelBuffer = pixelBufferOut else {
                throw NSError(domain: "SyntheticClip", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "CVPixelBuffer allocation failed"])
            }

            let baseScene = useSecondScene ? sceneB : sceneA
            let displayImage = baseScene
                .transformed(by: cumulative.ciTransform(size: displaySize))
                .cropped(to: CGRect(origin: .zero, size: displaySize))
            let storedImage = displayImage
                .transformed(by: displayToStored)
                .cropped(to: CGRect(origin: .zero, size: options.size))

            ciContext.render(storedImage, to: pixelBuffer)

            let pts = CMTime(value: CMTimeValue(index), timescale: options.fps)
            guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
                throw writer.error ?? NSError(domain: "SyntheticClip", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed appending frame \(index)"])
            }
        }
        videoInput.markAsFinished()

        if let audioInput {
            try writeSilentAudio(
                to: audioInput,
                kind: options.audio,
                durationSeconds: Double(options.frameCount) / Double(options.fps)
            )
            audioInput.markAsFinished()
        }

        let finishError = try finishWritingSync(writer)
        if let finishError {
            throw finishError
        }
        return url
    }

    // MARK: - Helpers

    /// Builds a rich multi-scale infinite texture so features survive H.264 compression and downscaling.
    private static func makeTexturedScene(seed: Int) -> CIImage {
        let primaryA = seed == 0 ? CIColor(red: 0.85, green: 0.85, blue: 0.85) : CIColor(red: 0.25, green: 0.75, blue: 0.35)
        let primaryB = seed == 0 ? CIColor(red: 0.15, green: 0.15, blue: 0.15) : CIColor(red: 0.85, green: 0.20, blue: 0.55)

        let checkerLarge = CIFilter(
            name: "CICheckerboardGenerator",
            parameters: [
                "inputCenter": CIVector(x: seed == 0 ? 17 : -43, y: seed == 0 ? 29 : 61),
                "inputColor0": primaryA,
                "inputColor1": primaryB,
                "inputWidth": seed == 0 ? 48.0 : 84.0,
                "inputSharpness": 0.85
            ]
        )!.outputImage!

        let checkerFine = CIFilter(
            name: "CICheckerboardGenerator",
            parameters: [
                "inputCenter": CIVector(x: seed == 0 ? -11 : 33, y: seed == 0 ? 7 : -19),
                "inputColor0": CIColor(red: 0.7, green: 0.4, blue: 0.2, alpha: 0.45),
                "inputColor1": CIColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 0.45),
                "inputWidth": seed == 0 ? 19.0 : 13.0,
                "inputSharpness": 0.8
            ]
        )!.outputImage!.transformed(by: CGAffineTransform(rotationAngle: seed == 0 ? 0.37 : -0.81))

        var composed = checkerFine.composited(over: checkerLarge)

        if let random = CIFilter(name: "CIRandomGenerator")?.outputImage {
            let shifted = random.transformed(by: CGAffineTransform(
                translationX: seed == 0 ? 0 : 512,
                y: seed == 0 ? 0 : 377
            ))
            let blurred = shifted.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: seed == 0 ? 3.5 : 6.0])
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

    private static func makeAudioInput(kind: AudioKind, writer: AVAssetWriter) throws -> AVAssetWriterInput? {
        let sampleRate = 48_000.0
        let settings: [String: Any]
        switch kind {
        case .none:
            return nil
        case .lpcm(let channels):
            settings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        case .aac(let channels):
            settings = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: 128_000
            ]
        }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw NSError(domain: "SyntheticClip", code: 5, userInfo: [NSLocalizedDescriptionKey: "Cannot add audio input"])
        }
        writer.add(input)
        return input
    }

    private static func writeSilentAudio(to input: AVAssetWriterInput, kind: AudioKind, durationSeconds: Double) throws {
        let channels: UInt32
        switch kind {
        case .none:
            return
        case .lpcm(let ch), .aac(let ch):
            channels = UInt32(ch)
        }

        let sampleRate: Float64 = 48_000
        let totalFrames = max(1, Int((durationSeconds * sampleRate).rounded()))
        let bytesPerFrame = Int(channels) * 2
        let totalBytes = totalFrames * bytesPerFrame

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
            throw NSError(domain: "SyntheticClip", code: Int(fmtStatus), userInfo: [NSLocalizedDescriptionKey: "CMAudioFormatDescriptionCreate failed"])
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
            throw NSError(domain: "SyntheticClip", code: Int(blkStatus), userInfo: [NSLocalizedDescriptionKey: "CMBlockBufferCreateWithMemoryBlock failed"])
        }
        var dataPtr: UnsafeMutablePointer<CChar>?
        var lengthAtOffset = 0
        var totalLengthOut = 0
        if CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLengthOut,
            dataPointerOut: &dataPtr
        ) == kCMBlockBufferNoErr, let dataPtr {
            memset(dataPtr, 0, lengthAtOffset)
        }

        var sampleBuffer: CMSampleBuffer?
        let smpStatus = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: CMItemCount(totalFrames),
            presentationTimeStamp: .zero,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        ) // VERIFY: confirm CMAudioSampleBufferCreateWithPacketDescriptions parameter labels in Swift on macOS 15 SDK.
        guard smpStatus == noErr, let sampleBuffer else {
            throw NSError(domain: "SyntheticClip", code: Int(smpStatus), userInfo: [NSLocalizedDescriptionKey: "CMAudioSampleBufferCreateWithPacketDescriptions failed"])
        }

        while !input.isReadyForMoreMediaData {
            Thread.sleep(forTimeInterval: 0.002)
        }
        guard input.append(sampleBuffer) else {
            throw NSError(domain: "SyntheticClip", code: 6, userInfo: [NSLocalizedDescriptionKey: "Failed appending silent audio"])
        }
    }

    private static func finishWritingSync(_ writer: AVAssetWriter) throws -> Error? {
        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting {
            semaphore.signal()
        }
        semaphore.wait()
        return writer.status == .completed ? nil : writer.error
    }
}
