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

        if probe.isHDR && (probe.transferFunction == nil || probe.transferFunction?.isEmpty == true) {
            throw StabilizeError.rejected("HDR source has no transfer function tag; cannot preserve HDR")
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
        var destDirIsDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destDir.path, isDirectory: &destDirIsDirectory),
              destDirIsDirectory.boolValue else {
            throw StabilizeError.rejected("Destination folder does not exist: \(destDir.path)")
        }

        let colorProperties = try resolvedColorProperties(from: probe)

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
            let descs: [CMFormatDescription]
            do {
                descs = try await audioTrack.load(.formatDescriptions)
            } catch {
                if Task.isCancelled { throw StabilizeError.cancelled }
                throw StabilizeError.failed(
                    "Failed loading format description for audio track \(audioTrack.trackID): \(error.localizedDescription)"
                )
            }
            if descs.first == nil && fileType != .mov {
                throw StabilizeError.rejected(
                    "Audio track \(audioTrack.trackID) has no format description and cannot be passed through into \(fileType.rawValue) container."
                )
            }
            audioFormatHints.append(descs.first)
        }

        if Task.isCancelled {
            throw StabilizeError.cancelled
        }

        let partialURL = makePartialURL(for: destination)
        guard !pathExists(partialURL) else {
            throw StabilizeError.failed("Temporary partial export path already exists: \(partialURL.path)")
        }

        var didCreatePartialFile = false

        do {
            let reader: AVAssetReader
            do {
                reader = try AVAssetReader(asset: asset)
            } catch {
                throw StabilizeError.failed("Could not create AVAssetReader: \(error.localizedDescription)")
            }

            let pixelFormat: OSType
            if codec == .prores422 {
                // VERIFY: confirm kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange is accepted by AVAssetReaderVideoCompositionOutput on macOS 15.
                pixelFormat = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            } else if probe.bitsPerComponent > 8 || probe.isHDR {
                pixelFormat = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            } else {
                pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            }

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

            let videoWriterSettings = buildVideoWriterSettings(
                codec: codec,
                probe: probe,
                sourceVideoFormat: sourceVideoFormat,
                colorProperties: colorProperties
            )

            let writer: AVAssetWriter
            do {
                writer = try AVAssetWriter(outputURL: partialURL, fileType: fileType)
            } catch {
                throw StabilizeError.failed("Could not create AVAssetWriter: \(error.localizedDescription)")
            }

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

            // startWriting() creates partialURL on disk; mark didCreatePartialFile immediately before calling it
            // so even a partial creation failure cleans up only this unique file.
            didCreatePartialFile = true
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

            // Composition output timeline starts at .zero (do not shift session start to negative audio priming PTS).
            writer.startSession(atSourceTime: .zero)

            var channels: [PumpChannel] = []
            channels.reserveCapacity(1 + audioTracks.count)
            channels.append(
                PumpChannel(
                    label: "video",
                    isVideo: true,
                    output: videoReaderOutput,
                    input: videoWriterInput
                )
            )
            for (index, audioOutput) in audioReaderOutputs.enumerated() {
                channels.append(
                    PumpChannel(
                        label: "audio track \(audioTracks[index].trackID)",
                        isVideo: false,
                        output: audioOutput,
                        input: audioWriterInputs[index]
                    )
                )
            }

            try await runStreamingPump(
                reader: reader,
                writer: writer,
                channels: channels,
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

            if writer.status == .failed {
                let msg = writer.error?.localizedDescription ?? "unknown writer failure"
                throw StabilizeError.failed("Asset writer failed during export: \(msg)")
            }

            // VERIFY: confirm native async AVAssetWriter.finishWriting() is available without deprecation warnings on macOS 15.
            await writer.finishWriting()

            if Task.isCancelled {
                throw StabilizeError.cancelled
            }

            guard writer.status == .completed else {
                let msg = writer.error?.localizedDescription ?? "writer ended in status \(writer.status.rawValue)"
                throw StabilizeError.failed("Asset writer failed finalizing export: \(msg)")
            }

            do {
                try FileManager.default.moveItem(at: partialURL, to: destination)
                didCreatePartialFile = false
            } catch {
                throw StabilizeError.failed("Failed moving completed export to destination: \(error.localizedDescription)")
            }

            progress(1.0)
        } catch {
            if didCreatePartialFile {
                removeCreatedPartialFile(at: partialURL)
            }
            throw error
        }
    }

    // MARK: - Video Settings & Presets

    private static func buildVideoWriterSettings(
        codec: ExportCodec,
        probe: ProbeResult,
        sourceVideoFormat: CMFormatDescription?,
        colorProperties: [String: Any]
    ) -> [String: Any] {
        let outWidth = max(2, Int(probe.displaySize.width.rounded()))
        let outHeight = max(2, Int(probe.displaySize.height.rounded()))

        var settings: [String: Any]
        if let preset = selectOutputSettingsPreset(for: codec),
           let assistant = AVOutputSettingsAssistant(preset: preset) {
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

    private static func resolvedColorProperties(from probe: ProbeResult) throws -> [String: Any] {
        if probe.isHDR {
            guard let transfer = probe.transferFunction, !transfer.isEmpty else {
                throw StabilizeError.rejected("HDR source has no transfer function tag; cannot preserve HDR")
            }
            let primaries = probe.colorPrimaries ?? AVVideoColorPrimaries_ITU_R_2020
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

        let primaries = probe.colorPrimaries ?? AVVideoColorPrimaries_ITU_R_709_2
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
        var finished: Bool = false

        init(
            label: String,
            isVideo: Bool,
            output: AVAssetReaderOutput,
            input: AVAssetWriterInput
        ) {
            self.label = label
            self.isVideo = isVideo
            self.output = output
            self.input = input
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
        private let durationSeconds: Double
        private let frameStep: Double
        private let progress: @Sendable (Double) -> Void
        private let cancelFlag: CancelFlag
        private let queue: DispatchQueue

        private var continuation: CheckedContinuation<Void, Error>?
        private var remainingChannels: Int
        private var videoSamplesRead: Int = 0
        private var terminated: Bool = false
        private var watchdog: DispatchSourceTimer?

        init(
            reader: AVAssetReader,
            writer: AVAssetWriter,
            channels: [PumpChannel],
            durationSeconds: Double,
            nominalFrameRate: Double,
            progress: @escaping @Sendable (Double) -> Void,
            cancelFlag: CancelFlag,
            queue: DispatchQueue
        ) {
            self.reader = reader
            self.writer = writer
            self.channels = channels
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
                    self.finishOnce(throwing: StabilizeError.cancelled)
                    return
                }
                if let failure = self.currentFailureMessage(channelLabel: "startup") {
                    self.finishOnce(throwing: StabilizeError.failed(failure))
                    return
                }
                if self.channels.isEmpty {
                    self.finishOnce(throwing: StabilizeError.failed("no video frames were read"))
                    return
                }
                for channel in self.channels {
                    channel.input.requestMediaDataWhenReady(on: self.queue) { [weak self] in
                        self?.pump(channel)
                    }
                }
                // Readiness callbacks may never come again after an asynchronous writer/reader failure
                // while every input is backpressured; poll status so the export cannot hang.
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
                timer.setEventHandler { [weak self] in
                    guard let self, !self.terminated else { return }
                    if let failure = self.currentFailureMessage(channelLabel: "watchdog") {
                        self.finishOnce(throwing: StabilizeError.failed(failure))
                    }
                }
                self.watchdog = timer
                timer.resume()
            }
        }

        func notifyTaskCancelled() {
            cancelFlag.markCancelled()
            // Cancel directly from the cancellation handler rather than queueing behind reads on `queue`.
            reader.cancelReading()
            writer.cancelWriting()
            queue.async {
                guard self.continuation != nil else { return }
                self.finishOnce(throwing: StabilizeError.cancelled)
            }
        }

        private func currentFailureMessage(channelLabel: String) -> String? {
            if writer.status == .failed {
                let msg = writer.error?.localizedDescription ?? "unknown writer error"
                return "Asset writer failed on \(channelLabel): \(msg)"
            }
            if reader.status == .failed {
                let msg = reader.error?.localizedDescription ?? "unknown reader error"
                return "Asset reader failed on \(channelLabel): \(msg)"
            }
            if !cancelFlag.isCancelled {
                if writer.status == .cancelled {
                    let msg = writer.error?.localizedDescription ?? "writer cancelled unexpectedly"
                    return "Asset writer failed on \(channelLabel): \(msg)"
                }
                if reader.status == .cancelled {
                    let msg = reader.error?.localizedDescription ?? "reader cancelled unexpectedly"
                    return "Asset reader failed on \(channelLabel): \(msg)"
                }
            }
            return nil
        }

        private func pump(_ channel: PumpChannel) {
            guard !terminated else { return }

            if cancelFlag.isCancelled {
                finishOnce(throwing: StabilizeError.cancelled)
                return
            }
            if let failure = currentFailureMessage(channelLabel: channel.label) {
                finishOnce(throwing: StabilizeError.failed(failure))
                return
            }
            guard !channel.finished else { return }

            while channel.input.isReadyForMoreMediaData {
                if cancelFlag.isCancelled {
                    finishOnce(throwing: StabilizeError.cancelled)
                    return
                }
                if let failure = currentFailureMessage(channelLabel: channel.label) {
                    finishOnce(throwing: StabilizeError.failed(failure))
                    return
                }

                var shouldStopLoop = false
                autoreleasepool {
                    let nextSample = channel.output.copyNextSampleBuffer()

                    if cancelFlag.isCancelled {
                        finishOnce(throwing: StabilizeError.cancelled)
                        shouldStopLoop = true
                        return
                    }
                    if let failure = currentFailureMessage(channelLabel: channel.label) {
                        finishOnce(throwing: StabilizeError.failed(failure))
                        shouldStopLoop = true
                        return
                    }

                    guard let sampleBuffer = nextSample else {
                        if channel.isVideo && videoSamplesRead == 0 {
                            finishOnce(throwing: StabilizeError.failed("no video frames were read"))
                        } else {
                            markChannelFinished(channel)
                        }
                        shouldStopLoop = true
                        return
                    }

                    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                    let appended = channel.input.append(sampleBuffer)

                    if cancelFlag.isCancelled {
                        finishOnce(throwing: StabilizeError.cancelled)
                        shouldStopLoop = true
                        return
                    }
                    if !appended {
                        let ptsDesc = pts.isNumeric ? String(format: "%.3f s", CMTimeGetSeconds(pts)) : "invalid PTS"
                        let reason = writer.error?.localizedDescription
                            ?? reader.error?.localizedDescription
                            ?? "writer status \(writer.status.rawValue), reader status \(reader.status.rawValue)"
                        finishOnce(
                            throwing: StabilizeError.failed("Failed appending \(channel.label) sample at \(ptsDesc): \(reason)")
                        )
                        shouldStopLoop = true
                        return
                    }
                    if let failure = currentFailureMessage(channelLabel: channel.label) {
                        finishOnce(throwing: StabilizeError.failed(failure))
                        shouldStopLoop = true
                        return
                    }

                    if channel.isVideo {
                        videoSamplesRead += 1
                        if durationSeconds > 0, pts.isNumeric {
                            let t = CMTimeGetSeconds(pts)
                            if t.isFinite {
                                let fraction = min(0.99, max(0.0, (t + frameStep) / durationSeconds))
                                progress(fraction)
                            }
                        }
                    }
                }

                if shouldStopLoop || terminated || channel.finished {
                    return
                }
            }

            if !terminated {
                if cancelFlag.isCancelled {
                    finishOnce(throwing: StabilizeError.cancelled)
                } else if let failure = currentFailureMessage(channelLabel: channel.label) {
                    finishOnce(throwing: StabilizeError.failed(failure))
                }
            }
        }

        private func markChannelFinished(_ channel: PumpChannel) {
            guard !terminated, !channel.finished else { return }
            if let failure = currentFailureMessage(channelLabel: channel.label) {
                finishOnce(throwing: StabilizeError.failed(failure))
                return
            }
            channel.finished = true
            if writer.status == .writing {
                channel.input.markAsFinished()
            }
            remainingChannels -= 1
            if remainingChannels <= 0 {
                if videoSamplesRead == 0 {
                    finishOnce(throwing: StabilizeError.failed("no video frames were read"))
                } else {
                    finishOnce(throwing: nil)
                }
            }
        }

        private func finishOnce(throwing error: Error?) {
            dispatchPrecondition(condition: .onQueue(queue))
            guard !terminated else { return }
            terminated = true
            watchdog?.cancel()
            watchdog = nil

            for ch in channels {
                let wasFinished = ch.finished
                ch.finished = true
                if !wasFinished && writer.status == .writing {
                    // VERIFY: confirm AVAssetWriterInput.markAsFinished() is safe while writer.status == .writing and must be skipped once writer.status is .failed or .cancelled to avoid NSInternalInconsistencyException.
                    ch.input.markAsFinished()
                }
            }

            if error != nil {
                reader.cancelReading()
                writer.cancelWriting()
            }

            let cont = continuation
            continuation = nil
            if let error {
                cont?.resume(throwing: error)
            } else {
                cont?.resume(returning: ())
            }
        }
    }

    private static func runStreamingPump(
        reader: AVAssetReader,
        writer: AVAssetWriter,
        channels: [PumpChannel],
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

    // MARK: - Path & FileType Helpers

    /// Unique temporary path per export: `.<name>.<UUID>.partial.<ext>` in the destination folder.
    static func makePartialURL(for destination: URL) -> URL {
        let dir = destination.deletingLastPathComponent()
        let stem = destination.deletingPathExtension().lastPathComponent
        let ext = destination.pathExtension.isEmpty ? "mov" : destination.pathExtension
        return dir.appendingPathComponent(".\(stem).\(UUID().uuidString).partial.\(ext)", isDirectory: false)
    }

    private static func removeCreatedPartialFile(at url: URL) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let fileType = attrs[.type] as? FileAttributeType,
           fileType == .typeDirectory {
            return
        }
        try? FileManager.default.removeItem(at: url)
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
