import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum Exporter {
    /// "<name>_stabilized.<ext>" next to the source; if taken, "<name>_stabilized 2.<ext>", " 3", …
    /// (never an existing file). ext = "mov" for ProRes, else the source extension if mov/mp4/m4v, else "mov".
    public static func defaultDestination(for source: URL, codec: ExportCodec) -> URL {
        let dir = source.deletingLastPathComponent()
        let stem = source.deletingPathExtension().lastPathComponent
        let srcExt = source.pathExtension.lowercased()
        let ext: String
        if codec == .prores422 {
            ext = "mov"
        } else if srcExt == "mov" || srcExt == "mp4" || srcExt == "m4v" {
            ext = srcExt
        } else {
            ext = "mov"
        }

        let first = dir.appendingPathComponent("\(stem)_stabilized.\(ext)", isDirectory: false)
        if !pathExists(first) {
            return first
        }

        var suffix = 2
        while true {
            let candidate = dir.appendingPathComponent("\(stem)_stabilized \(suffix).\(ext)", isDirectory: false)
            if !pathExists(candidate) {
                return candidate
            }
            suffix += 1
        }
    }

    /// Throws StabilizeError.rejected BEFORE reading anything when: destination exists or equals the source;
    /// probe.isHDR && !codec.carriesHDR ("HDR source cannot be exported as H.264 without converting to SDR;
    /// choose HEVC or ProRes"); probe.bitsPerComponent > 8 && codec == .h264 (same idea, 10-bit).
    public static func export(
        source: URL,
        probe: ProbeResult,
        composition: AVVideoComposition,
        codec: ExportCodec,
        to destination: URL,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        if Task.isCancelled {
            throw StabilizeError.cancelled
        }

        guard source.isFileURL, destination.isFileURL else {
            throw StabilizeError.rejected("Source and destination must be local file URLs.")
        }

        if urlsReferToSamePath(source, destination) {
            throw StabilizeError.rejected("Destination cannot overwrite the source file.")
        }

        if pathExists(destination) {
            throw StabilizeError.rejected("Destination file already exists: \(destination.path)")
        }

        if probe.isHDR && !codec.carriesHDR {
            throw StabilizeError.rejected(
                "HDR source cannot be exported as H.264 without converting to SDR; choose HEVC or ProRes"
            )
        }

        if probe.bitsPerComponent > 8 && codec == .h264 {
            throw StabilizeError.rejected(
                "10-bit source cannot be exported as H.264 without converting to 8-bit; choose HEVC or ProRes"
            )
        }

        if let unpassable = probe.audioTracks.first(where: { !$0.canPassThrough }) {
            throw StabilizeError.rejected(
                unpassable.note ?? "Audio track \(unpassable.trackID) (\(unpassable.codec)) cannot be passed through unaltered."
            )
        }

        let fileType = try resolveOutputFileType(for: destination, codec: codec)
        let destDir = destination.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: destDir.path) else {
            throw StabilizeError.rejected("Destination folder does not exist: \(destDir.path)")
        }

        let partialURL = makePartialURL(for: destination)

        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let videoTracks: [AVAssetTrack]
        let audioTracks: [AVAssetTrack]
        let sourceMetadata: [AVMetadataItem]
        do {
            async let vLoad = asset.loadTracks(withMediaType: .video)
            async let aLoad = asset.loadTracks(withMediaType: .audio)
            async let mLoad = asset.load(.metadata)
            videoTracks = try await vLoad
            audioTracks = try await aLoad
            sourceMetadata = try await mLoad
        } catch {
            if Task.isCancelled { throw StabilizeError.cancelled }
            throw StabilizeError.failed("Failed loading tracks or metadata for export: \(error.localizedDescription)")
        }

        if Task.isCancelled {
            throw StabilizeError.cancelled
        }

        guard let videoTrack = videoTracks.first else {
            throw StabilizeError.rejected("Source file contains no video track.")
        }

        let videoFormatDescriptions: [CMFormatDescription]
        do {
            videoFormatDescriptions = try await videoTrack.load(.formatDescriptions)
        } catch {
            if Task.isCancelled { throw StabilizeError.cancelled }
            throw StabilizeError.failed("Failed loading source video format description: \(error.localizedDescription)")
        }
        let sourceVideoFormat = videoFormatDescriptions.first

        var audioFormatHints: [CMFormatDescription?] = []
        audioFormatHints.reserveCapacity(audioTracks.count)
        for audioTrack in audioTracks {
            do {
                let descs = try await audioTrack.load(.formatDescriptions)
                audioFormatHints.append(descs.first)
            } catch {
                if Task.isCancelled { throw StabilizeError.cancelled }
                throw StabilizeError.failed(
                    "Failed loading format description for audio track \(audioTrack.trackID): \(error.localizedDescription)"
                )
            }
        }

        if Task.isCancelled {
            throw StabilizeError.cancelled
        }

        // Remove any leftover stale partial file from a prior crashed process (never touches destination).
        if pathExists(partialURL) {
            try? FileManager.default.removeItem(at: partialURL)
        }

        do {
            let reader: AVAssetReader
            do {
                reader = try AVAssetReader(asset: asset)
            } catch {
                throw StabilizeError.failed("Could not create AVAssetReader: \(error.localizedDescription)")
            }

            let pixelFormat: OSType = (probe.bitsPerComponent > 8 || probe.isHDR)
                ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

            let videoReaderOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [videoTrack],
                videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
            )
            videoReaderOutput.videoComposition = composition
            videoReaderOutput.alwaysCopiesSampleData = false
            guard reader.canAdd(videoReaderOutput) else {
                throw StabilizeError.failed("AVAssetReader cannot attach video composition output.")
            }
            reader.add(videoReaderOutput)

            var audioReaderOutputs: [AVAssetReaderTrackOutput] = []
            audioReaderOutputs.reserveCapacity(audioTracks.count)
            for audioTrack in audioTracks {
                let audioOutput = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
                audioOutput.alwaysCopiesSampleData = false
                guard reader.canAdd(audioOutput) else {
                    throw StabilizeError.failed(
                        "AVAssetReader cannot attach passthrough output for audio track \(audioTrack.trackID)."
                    )
                }
                reader.add(audioOutput)
                audioReaderOutputs.append(audioOutput)
            }

            let writer: AVAssetWriter
            do {
                writer = try AVAssetWriter(outputURL: partialURL, fileType: fileType)
            } catch {
                throw StabilizeError.failed("Could not create AVAssetWriter: \(error.localizedDescription)")
            }

            let videoWriterSettings = try buildVideoWriterSettings(
                codec: codec,
                probe: probe,
                sourceVideoFormat: sourceVideoFormat,
                fileType: fileType
            )

            let videoWriterInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoWriterSettings)
            videoWriterInput.expectsMediaDataInRealTime = false
            videoWriterInput.transform = .identity
            guard writer.canAdd(videoWriterInput) else {
                throw StabilizeError.failed(
                    "AVAssetWriter cannot add video input for codec \(codec.rawValue) (\(Int(probe.displaySize.width))x\(Int(probe.displaySize.height)))."
                )
            }
            writer.add(videoWriterInput)

            var audioWriterInputs: [AVAssetWriterInput] = []
            audioWriterInputs.reserveCapacity(audioTracks.count)
            for (index, audioTrack) in audioTracks.enumerated() {
                let hint = audioFormatHints[index]
                let audioInput = AVAssetWriterInput(
                    mediaType: .audio,
                    outputSettings: nil,
                    sourceFormatHint: hint
                )
                audioInput.expectsMediaDataInRealTime = false
                guard writer.canAdd(audioInput) else {
                    throw StabilizeError.rejected(
                        "Audio track \(audioTrack.trackID) cannot be passed through unaltered into \(fileType.rawValue) container."
                    )
                }
                writer.add(audioInput)
                audioWriterInputs.append(audioInput)
            }

            writer.metadata = sourceMetadata

            progress(0.0)

            guard writer.startWriting() else {
                let msg = writer.error?.localizedDescription ?? "unknown writer error"
                throw StabilizeError.failed("AVAssetWriter failed to start writing: \(msg)")
            }

            guard reader.startReading() else {
                writer.cancelWriting()
                let msg = reader.error?.localizedDescription ?? "unknown reader error"
                throw StabilizeError.failed("AVAssetReader failed to start reading: \(msg)")
            }

            if Task.isCancelled {
                reader.cancelReading()
                writer.cancelWriting()
                throw StabilizeError.cancelled
            }

            // Prefetch at most one initial sample per stream so session start time handles any negative priming PTS
            // while defaulting to .zero to preserve exact source presentation timestamps.
            var channels: [PumpChannel] = []
            channels.reserveCapacity(1 + audioTracks.count)

            let firstVideoSample = videoReaderOutput.copyNextSampleBuffer()
            if firstVideoSample == nil && reader.status == .failed {
                reader.cancelReading()
                writer.cancelWriting()
                let msg = reader.error?.localizedDescription ?? "unknown reader failure"
                throw StabilizeError.failed("Video composition reader failed on initial frame: \(msg)")
            }
            channels.append(
                PumpChannel(
                    label: "video",
                    isVideo: true,
                    output: videoReaderOutput,
                    input: videoWriterInput,
                    prefetchedSample: firstVideoSample
                )
            )

            for (index, audioOutput) in audioReaderOutputs.enumerated() {
                if Task.isCancelled {
                    channels.removeAll()
                    reader.cancelReading()
                    writer.cancelWriting()
                    throw StabilizeError.cancelled
                }
                let firstAudioSample = audioOutput.copyNextSampleBuffer()
                if firstAudioSample == nil && reader.status == .failed {
                    channels.removeAll()
                    reader.cancelReading()
                    writer.cancelWriting()
                    let msg = reader.error?.localizedDescription ?? "unknown reader failure"
                    throw StabilizeError.failed(
                        "Audio reader failed on track \(audioTracks[index].trackID): \(msg)"
                    )
                }
                channels.append(
                    PumpChannel(
                        label: "audio track \(audioTracks[index].trackID)",
                        isVideo: false,
                        output: audioOutput,
                        input: audioWriterInputs[index],
                        prefetchedSample: firstAudioSample
                    )
                )
            }

            var sessionStart: CMTime = .zero
            for ch in channels {
                if let sample = ch.prefetchedSample {
                    let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                    if pts.isNumeric && CMTimeCompare(pts, sessionStart) < 0 {
                        sessionStart = pts
                    }
                }
            }
            writer.startSession(atSourceTime: sessionStart)

            try await runStreamingPump(
                reader: reader,
                writer: writer,
                channels: channels,
                partialURL: partialURL,
                durationSeconds: probe.durationSeconds,
                nominalFrameRate: probe.nominalFrameRate,
                progress: progress
            )

            if Task.isCancelled {
                reader.cancelReading()
                writer.cancelWriting()
                throw StabilizeError.cancelled
            }

            if reader.status == .failed {
                writer.cancelWriting()
                let msg = reader.error?.localizedDescription ?? "unknown reader failure"
                throw StabilizeError.failed("Asset reader failed during export: \(msg)")
            }

            await finishWriter(writer)

            if Task.isCancelled {
                throw StabilizeError.cancelled
            }

            guard writer.status == .completed else {
                let msg = writer.error?.localizedDescription ?? "writer ended in status \(writer.status.rawValue)"
                throw StabilizeError.failed("Asset writer failed finalizing export: \(msg)")
            }

            do {
                try FileManager.default.moveItem(at: partialURL, to: destination)
            } catch {
                throw StabilizeError.failed("Failed moving completed export to destination: \(error.localizedDescription)")
            }

            progress(1.0)
        } catch {
            if pathExists(partialURL) {
                try? FileManager.default.removeItem(at: partialURL)
            }
            throw error
        }
    }

    // MARK: - Video Settings & Presets

    private static func buildVideoWriterSettings(
        codec: ExportCodec,
        probe: ProbeResult,
        sourceVideoFormat: CMFormatDescription?,
        fileType: AVFileType
    ) throws -> [String: Any] {
        let outWidth = max(2, Int(probe.displaySize.width.rounded()))
        let outHeight = max(2, Int(probe.displaySize.height.rounded()))
        let colorProperties = resolvedColorProperties(from: probe)

        var settings: [String: Any]
        if let preset = selectOutputSettingsPreset(for: codec),
           let assistant = AVOutputSettingsAssistant(preset: preset) {
            assistant.outputFileType = fileType
            if let sourceVideoFormat {
                assistant.sourceVideoFormat = sourceVideoFormat
            }
            if probe.nominalFrameRate > 0 {
                let frameDuration = CMTime(
                    value: 1000,
                    timescale: CMTimeScale(max(1, Int32((probe.nominalFrameRate * 1000.0).rounded())))
                )
                assistant.sourceVideoAverageFrameDuration = frameDuration
                assistant.sourceVideoMinFrameDuration = frameDuration
            }
            // Requery videoSettings after setting sourceVideoFormat / frame durations (Apple docs §2).
            settings = assistant.videoSettings ?? [:]
        } else {
            settings = [:]
        }

        switch codec {
        case .h264:
            settings[AVVideoCodecKey] = AVVideoCodecType.h264
        case .hevc:
            settings[AVVideoCodecKey] = AVVideoCodecType.hevc
            if probe.bitsPerComponent > 8 || probe.isHDR {
                var compression = (settings[AVVideoCompressionPropertiesKey] as? [String: Any]) ?? [:]
                let existingProfile = compression[AVVideoProfileLevelKey] as? String
                if existingProfile == nil || existingProfile?.contains("Main10") == false {
                    // VERIFY: confirm kVTProfileLevel_HEVC_Main10_AutoLevel is exported via VideoToolbox for 10-bit/HDR HEVC AVAssetWriterInput settings on macOS 15.
                    compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
                }
                settings[AVVideoCompressionPropertiesKey] = compression
            }
        case .prores422:
            // ProRes 422 rejects H.264/HEVC compression keys if no native ProRes preset existed on AVOutputSettingsAssistant.
            if (settings[AVVideoCodecKey] as? String) != AVVideoCodecType.proRes422.rawValue {
                settings = [AVVideoCodecKey: AVVideoCodecType.proRes422]
            }
        }

        settings[AVVideoWidthKey] = outWidth
        settings[AVVideoHeightKey] = outHeight
        settings[AVVideoColorPropertiesKey] = colorProperties

        // If sourceVideoFormat had pre-rotation dimensions (e.g. portrait 90° clip), assistant clean-aperture
        // dimensions can exceed rotated outWidth/outHeight and raise an Objective-C exception in AVAssetWriterInput.
        if let cleanAperture = settings[AVVideoCleanApertureKey] as? [String: Any] {
            let caW = (cleanAperture[AVVideoCleanApertureWidthKey] as? NSNumber)?.intValue
            let caH = (cleanAperture[AVVideoCleanApertureHeightKey] as? NSNumber)?.intValue
            if caW != outWidth || caH != outHeight {
                settings.removeValue(forKey: AVVideoCleanApertureKey)
            }
        }

        return settings
    }

    private static func selectOutputSettingsPreset(for codec: ExportCodec) -> AVOutputSettingsPreset? {
        let targetCodecRaw: String
        switch codec {
        case .h264:
            targetCodecRaw = AVVideoCodecType.h264.rawValue
        case .hevc:
            targetCodecRaw = AVVideoCodecType.hevc.rawValue
        case .prores422:
            targetCodecRaw = AVVideoCodecType.proRes422.rawValue
        }

        // VERIFY: confirm AVOutputSettingsAssistant.availableOutputSettingsPresets() returns presets covering H.264 and HEVC (and ProRes if supported) on macOS 15.
        let presets = AVOutputSettingsAssistant.availableOutputSettingsPresets()
        var bestPreset: AVOutputSettingsPreset? = nil
        var bestArea = -1

        for preset in presets {
            let lowerName = preset.rawValue.lowercased()
            if lowerName.contains("alpha") || lowerName.contains("mvhevc") {
                continue
            }
            guard let assistant = AVOutputSettingsAssistant(preset: preset),
                  let vs = assistant.videoSettings else {
                continue
            }
            let presetCodec: String?
            if let type = vs[AVVideoCodecKey] as? AVVideoCodecType {
                presetCodec = type.rawValue
            } else {
                presetCodec = vs[AVVideoCodecKey] as? String
            }
            guard presetCodec == targetCodecRaw else {
                continue
            }
            let w = (vs[AVVideoWidthKey] as? NSNumber)?.intValue ?? 0
            let h = (vs[AVVideoHeightKey] as? NSNumber)?.intValue ?? 0
            let area = w * h
            if area > bestArea {
                bestArea = area
                bestPreset = preset
            }
        }

        return bestPreset
    }

    private static func resolvedColorProperties(from probe: ProbeResult) -> [String: Any] {
        let primaries = probe.colorPrimaries
            ?? (probe.isHDR ? AVVideoColorPrimaries_ITU_R_2020 : AVVideoColorPrimaries_ITU_R_709_2)
        let transfer = probe.transferFunction ?? AVVideoTransferFunction_ITU_R_709_2
        let matrix = probe.yCbCrMatrix
            ?? (primaries == AVVideoColorPrimaries_ITU_R_2020
                ? AVVideoYCbCrMatrix_ITU_R_2020
                : AVVideoYCbCrMatrix_ITU_R_709_2)

        return [
            AVVideoColorPrimariesKey: primaries,
            AVVideoTransferFunctionKey: transfer,
            AVVideoYCbCrMatrixKey: matrix
        ]
    }

    // MARK: - Streaming Pump

    private final class PumpChannel: @unchecked Sendable {
        let label: String
        let isVideo: Bool
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
        var prefetchedSample: CMSampleBuffer?
        var finished: Bool = false

        init(
            label: String,
            isVideo: Bool,
            output: AVAssetReaderOutput,
            input: AVAssetWriterInput,
            prefetchedSample: CMSampleBuffer?
        ) {
            self.label = label
            self.isVideo = isVideo
            self.output = output
            self.input = input
            self.prefetchedSample = prefetchedSample
        }
    }

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled: Bool

        init(initiallyCancelled: Bool) {
            self.cancelled = initiallyCancelled
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func markCancelled() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    private final class PumpCoordinator: @unchecked Sendable {
        private let reader: AVAssetReader
        private let writer: AVAssetWriter
        private let channels: [PumpChannel]
        private let partialURL: URL
        private let durationSeconds: Double
        private let frameStep: Double
        private let progress: @Sendable (Double) -> Void
        private let cancelFlag: CancelFlag
        private let queue: DispatchQueue

        private var continuation: CheckedContinuation<Void, Error>?
        private var remainingChannels: Int
        private var terminated = false

        init(
            reader: AVAssetReader,
            writer: AVAssetWriter,
            channels: [PumpChannel],
            partialURL: URL,
            durationSeconds: Double,
            nominalFrameRate: Double,
            progress: @escaping @Sendable (Double) -> Void,
            cancelFlag: CancelFlag,
            queue: DispatchQueue
        ) {
            self.reader = reader
            self.writer = writer
            self.channels = channels
            self.partialURL = partialURL
            self.durationSeconds = durationSeconds
            self.frameStep = 1.0 / max(1.0, nominalFrameRate)
            self.progress = progress
            self.cancelFlag = cancelFlag
            self.queue = queue
            self.remainingChannels = channels.count
        }

        func start(with continuation: CheckedContinuation<Void, Error>) {
            queue.async {
                self.continuation = continuation
                if self.cancelFlag.isCancelled {
                    self.terminateWithCancel()
                    return
                }
                if self.channels.isEmpty {
                    self.terminated = true
                    self.continuation = nil
                    continuation.resume(returning: ())
                    return
                }
                for channel in self.channels {
                    channel.input.requestMediaDataWhenReady(on: self.queue) { [weak self] in
                        self?.pump(channel)
                    }
                }
            }
        }

        func notifyTaskCancelled() {
            cancelFlag.markCancelled()
            queue.async {
                guard self.continuation != nil else { return }
                self.terminateWithCancel()
            }
        }

        private func pump(_ channel: PumpChannel) {
            guard !terminated, !channel.finished else { return }

            while channel.input.isReadyForMoreMediaData {
                if cancelFlag.isCancelled {
                    terminateWithCancel()
                    return
                }

                var shouldStopLoop = false
                autoreleasepool {
                    let nextSample: CMSampleBuffer?
                    if let prefetched = channel.prefetchedSample {
                        channel.prefetchedSample = nil
                        nextSample = prefetched
                    } else {
                        nextSample = channel.output.copyNextSampleBuffer()
                    }

                    if cancelFlag.isCancelled {
                        terminateWithCancel()
                        shouldStopLoop = true
                        return
                    }

                    guard let sampleBuffer = nextSample else {
                        if reader.status == .failed {
                            let msg = reader.error?.localizedDescription ?? "unknown reader error"
                            terminateWithFailure("Asset reader failed on \(channel.label): \(msg)")
                        } else if writer.status == .failed {
                            let msg = writer.error?.localizedDescription ?? "unknown writer error"
                            terminateWithFailure("Asset writer failed on \(channel.label): \(msg)")
                        } else {
                            markChannelFinished(channel)
                        }
                        shouldStopLoop = true
                        return
                    }

                    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                    guard channel.input.append(sampleBuffer) else {
                        if cancelFlag.isCancelled {
                            terminateWithCancel()
                        } else {
                            let ptsDesc = pts.isNumeric ? String(format: "%.3f s", CMTimeGetSeconds(pts)) : "invalid PTS"
                            let reason = writer.error?.localizedDescription
                                ?? reader.error?.localizedDescription
                                ?? "writer status \(writer.status.rawValue)"
                            terminateWithFailure("Failed appending \(channel.label) sample at \(ptsDesc): \(reason)")
                        }
                        shouldStopLoop = true
                        return
                    }

                    if channel.isVideo, durationSeconds > 0, pts.isNumeric {
                        let t = CMTimeGetSeconds(pts)
                        if t.isFinite {
                            let fraction = min(0.99, max(0.0, (t + frameStep) / durationSeconds))
                            progress(fraction)
                        }
                    }

                    if cancelFlag.isCancelled {
                        terminateWithCancel()
                        shouldStopLoop = true
                        return
                    }
                }

                if shouldStopLoop || terminated || channel.finished {
                    return
                }
            }
        }

        private func markChannelFinished(_ channel: PumpChannel) {
            guard !channel.finished else { return }
            channel.finished = true
            channel.prefetchedSample = nil
            channel.input.markAsFinished()
            remainingChannels -= 1
            if remainingChannels <= 0 && !terminated {
                terminated = true
                let cont = continuation
                continuation = nil
                cont?.resume(returning: ())
            }
        }

        private func terminateWithCancel() {
            guard !terminated else { return }
            terminated = true
            for ch in channels {
                ch.finished = true
                ch.prefetchedSample = nil
            }
            reader.cancelReading()
            writer.cancelWriting()
            if Exporter.pathExists(partialURL) {
                try? FileManager.default.removeItem(at: partialURL)
            }
            let cont = continuation
            continuation = nil
            cont?.resume(throwing: StabilizeError.cancelled)
        }

        private func terminateWithFailure(_ message: String) {
            guard !terminated else { return }
            terminated = true
            for ch in channels {
                ch.finished = true
                ch.prefetchedSample = nil
            }
            reader.cancelReading()
            writer.cancelWriting()
            if Exporter.pathExists(partialURL) {
                try? FileManager.default.removeItem(at: partialURL)
            }
            let cont = continuation
            continuation = nil
            cont?.resume(throwing: StabilizeError.failed(message))
        }
    }

    private static func runStreamingPump(
        reader: AVAssetReader,
        writer: AVAssetWriter,
        channels: [PumpChannel],
        partialURL: URL,
        durationSeconds: Double,
        nominalFrameRate: Double,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let queue = DispatchQueue(label: "StabCore.Exporter.pump")
        let cancelFlag = CancelFlag(initiallyCancelled: Task.isCancelled)
        let coordinator = PumpCoordinator(
            reader: reader,
            writer: writer,
            channels: channels,
            partialURL: partialURL,
            durationSeconds: durationSeconds,
            nominalFrameRate: nominalFrameRate,
            progress: progress,
            cancelFlag: cancelFlag,
            queue: queue
        )

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                coordinator.start(with: continuation)
            }
        } onCancel: {
            coordinator.notifyTaskCancelled()
        }
    }

    private static func finishWriter(_ writer: AVAssetWriter) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                continuation.resume()
            }
        }
    }

    // MARK: - Path & FileType Helpers

    static func makePartialURL(for destination: URL) -> URL {
        let dir = destination.deletingLastPathComponent()
        let stem = destination.deletingPathExtension().lastPathComponent
        let ext = destination.pathExtension.isEmpty ? "mov" : destination.pathExtension
        return dir.appendingPathComponent(".\(stem).partial.\(ext)", isDirectory: false)
    }

    private static func resolveOutputFileType(for destination: URL, codec: ExportCodec) throws -> AVFileType {
        let ext = destination.pathExtension.lowercased()
        let fileType: AVFileType
        switch ext {
        case "mov", "":
            fileType = .mov
        case "mp4":
            fileType = .mp4
        case "m4v":
            fileType = .m4v
        default:
            throw StabilizeError.rejected(
                "Unsupported destination file extension '.\(ext)'; expected .mov, .mp4, or .m4v."
            )
        }

        if codec == .prores422 && fileType != .mov {
            throw StabilizeError.rejected("ProRes 422 export requires a .mov destination file.")
        }
        return fileType
    }

    private static func urlsReferToSamePath(_ a: URL, _ b: URL) -> Bool {
        let stdA = a.standardizedFileURL.path
        let stdB = b.standardizedFileURL.path
        if stdA == stdB {
            return true
        }
        let resA = a.standardizedFileURL.resolvingSymlinksInPath().path
        let resB = b.standardizedFileURL.resolvingSymlinksInPath().path
        return resA == resB
    }

    private static func pathExists(_ url: URL) -> Bool {
        if FileManager.default.fileExists(atPath: url.path) {
            return true
        }
        return (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }
}
