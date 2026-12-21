import AVFoundation
import CoreMedia
import CryptoKit
import Foundation

public enum Fingerprinter {
    public static func fingerprint(_ url: URL) async throws -> Fingerprint {
        if Task.isCancelled {
            throw StabilizeError.cancelled
        }

        var freshURL = url
        freshURL.removeAllCachedResourceValues()

        let resourceValues: URLResourceValues
        do {
            resourceValues = try freshURL.resourceValues(forKeys: [
                .fileSizeKey,
                .totalFileSizeKey,
                .contentModificationDateKey
            ])
        } catch {
            throw StabilizeError.failed("Could not read file attributes for '\(url.lastPathComponent)': \(error.localizedDescription)")
        }

        let rawSize = resourceValues.fileSize ?? resourceValues.totalFileSize ?? 0
        let fileSize = Int64(rawSize)
        let modificationTime = resourceValues.contentModificationDate?.timeIntervalSince1970 ?? 0

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let videoTracks: [AVAssetTrack]
        do {
            videoTracks = try await asset.loadTracks(withMediaType: .video)
        } catch {
            throw StabilizeError.failed("Failed loading video tracks for fingerprint: \(error.localizedDescription)")
        }
        guard let videoTrack = videoTracks.first else {
            throw StabilizeError.rejected("Cannot fingerprint file without a video track.")
        }

        let trackTimeRange: CMTimeRange
        let assetDuration: CMTime
        do {
            async let rangeLoad = videoTrack.load(.timeRange)
            async let durationLoad = asset.load(.duration)
            trackTimeRange = try await rangeLoad
            assetDuration = try await durationLoad
        } catch {
            throw StabilizeError.failed("Failed loading timing metadata for fingerprint: \(error.localizedDescription)")
        }

        let start = trackTimeRange.start.isNumeric ? trackTimeRange.start : .zero
        let duration: CMTime
        if trackTimeRange.duration.isNumeric && CMTimeGetSeconds(trackTimeRange.duration) > 0 {
            duration = trackTimeRange.duration
        } else {
            duration = assetDuration
        }

        let threeSeconds = CMTime(seconds: 3.0, preferredTimescale: 600)
        if !duration.isNumeric || CMTimeCompare(duration, threeSeconds) <= 0 {
            let fullRange = duration.isNumeric && CMTimeGetSeconds(duration) > 0
                ? CMTimeRange(start: start, duration: duration)
                : CMTimeRange(start: .zero, duration: .positiveInfinity)
            let fullHash = try hashCompressedSamples(asset: asset, track: videoTrack, timeRange: fullRange)
            return Fingerprint(
                fileSize: fileSize,
                modificationTime: modificationTime,
                headHash: fullHash,
                tailHash: fullHash
            )
        }

        let headRange = CMTimeRange(start: start, duration: threeSeconds)
        let tailStart = CMTimeSubtract(CMTimeAdd(start, duration), threeSeconds)
        let tailRange = CMTimeRange(start: tailStart, duration: threeSeconds)

        let headHash = try hashCompressedSamples(asset: asset, track: videoTrack, timeRange: headRange)
        let tailHash = try hashCompressedSamples(asset: asset, track: videoTrack, timeRange: tailRange)

        return Fingerprint(
            fileSize: fileSize,
            modificationTime: modificationTime,
            headHash: headHash,
            tailHash: tailHash
        )
    }

    private static func hashCompressedSamples(
        asset: AVAsset,
        track: AVAssetTrack,
        timeRange: CMTimeRange
    ) throws -> String {
        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw StabilizeError.failed("Failed creating AVAssetReader for fingerprint: \(error.localizedDescription)")
        }

        if timeRange.duration.isNumeric && !timeRange.duration.isPositiveInfinity {
            reader.timeRange = timeRange
        }

        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw StabilizeError.failed("Cannot attach compressed sample reader output for fingerprint.")
        }
        reader.add(output)

        guard reader.startReading() else {
            let msg = reader.error?.localizedDescription ?? "unknown reader error"
            throw StabilizeError.failed("Failed reading compressed video samples for fingerprint: \(msg)")
        }

        var hasher = SHA256()
        var totalBytesHashed: Int64 = 0
        let chunkCapacity = 64 * 1024
        var scratch = [UInt8](repeating: 0, count: chunkCapacity)

        while let sampleBuffer = output.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                throw StabilizeError.cancelled
            }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let totalLength = CMBlockBufferGetDataLength(blockBuffer)
            guard totalLength > 0 else { continue }

            var offset = 0
            while offset < totalLength {
                let toCopy = min(chunkCapacity, totalLength - offset)
                let status = scratch.withUnsafeMutableBytes { rawBuf -> OSStatus in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return CMBlockBufferCopyDataBytes(
                        blockBuffer,
                        atOffset: offset,
                        dataLength: toCopy,
                        destination: base
                    ) // VERIFY: confirm CMBlockBufferCopyDataBytes(_:atOffset:dataLength:destination:) parameter labels on macOS 15 SDK.
                }
                guard status == kCMBlockBufferNoErr else {
                    reader.cancelReading()
                    throw StabilizeError.failed("CMBlockBufferCopyDataBytes failed with status \(status).")
                }
                scratch.withUnsafeBytes { rawBuf in
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: rawBuf[0..<toCopy]))
                }
                totalBytesHashed += Int64(toCopy)
                offset += toCopy
            }
        }

        if Task.isCancelled {
            reader.cancelReading()
            throw StabilizeError.cancelled
        }

        if reader.status == .failed {
            let msg = reader.error?.localizedDescription ?? "unknown reader failure"
            throw StabilizeError.failed("Compressed video sample read failed: \(msg)")
        }

        guard totalBytesHashed > 0 else {
            let startSec = CMTimeGetSeconds(timeRange.start)
            let durSec = CMTimeGetSeconds(timeRange.duration)
            throw StabilizeError.failed(
                String(
                    format: "Compressed video sample range [%.3f s, +%.3f s] yielded 0 bytes for fingerprint.",
                    startSec.isFinite ? startSec : 0.0,
                    durSec.isFinite ? durSec : 0.0
                )
            )
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
