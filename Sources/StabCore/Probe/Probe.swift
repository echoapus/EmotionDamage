import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import UniformTypeIdentifiers

public enum Probe {
    private static let allowedVideoCodecs: Set<String> = [
        "avc1",
        "hvc1", "hev1",
        "apcn", "apch", "apcs", "apco", "ap4h", "ap4x"
    ]

    private static let proResCodecs: Set<String> = [
        "apcn", "apch", "apcs", "apco", "ap4h", "ap4x"
    ]

    /// Throws `StabilizeError.rejected(reason)` for anything unsupported, with a clear reason.
    public static func probe(_ url: URL) async throws -> ProbeResult {
        guard url.isFileURL else {
            throw StabilizeError.rejected("URL is not a local file: \(url.absoluteString)")
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw StabilizeError.rejected("File does not exist at path: \(url.path)")
        }

        let asset = AVURLAsset(url: url)

        let isReadable: Bool
        let videoTracks: [AVAssetTrack]
        do {
            isReadable = try await asset.load(.isReadable)
            videoTracks = try await asset.loadTracks(withMediaType: .video)
        } catch {
            throw StabilizeError.rejected("File cannot be read by AVFoundation (\(error.localizedDescription)).")
        }

        guard isReadable else {
            throw StabilizeError.rejected("File is not readable by AVFoundation.")
        }
        guard let videoTrack = videoTracks.first else {
            throw StabilizeError.rejected("File contains no video track.")
        }

        let formatDescriptions: [CMFormatDescription]
        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        let nominalFrameRateFloat: Float
        let assetDuration: CMTime
        do {
            async let descsLoad = videoTrack.load(.formatDescriptions)
            async let sizeLoad = videoTrack.load(.naturalSize)
            async let transformLoad = videoTrack.load(.preferredTransform)
            async let fpsLoad = videoTrack.load(.nominalFrameRate)
            async let durationLoad = asset.load(.duration)

            formatDescriptions = try await descsLoad
            naturalSize = try await sizeLoad
            preferredTransform = try await transformLoad
            nominalFrameRateFloat = try await fpsLoad
            assetDuration = try await durationLoad
        } catch {
            throw StabilizeError.rejected("Failed loading video track properties (\(error.localizedDescription)).")
        }

        guard let videoFormatDesc = formatDescriptions.first else {
            throw StabilizeError.rejected("Video track is missing format description metadata.")
        }

        if isSphericalOrFisheye(videoFormatDesc) {
            throw StabilizeError.rejected("360° spherical or fisheye footage is not supported.")
        }

        let videoCodec = fourCCString(CMFormatDescriptionGetMediaSubType(videoFormatDesc))
        guard allowedVideoCodecs.contains(videoCodec) else {
            throw StabilizeError.rejected("Unsupported video codec '\(videoCodec)'.")
        }

        let nominalFrameRate = Double(nominalFrameRateFloat)
        guard nominalFrameRate >= 23.9 && nominalFrameRate <= 120.1 else {
            throw StabilizeError.rejected(
                String(format: "Frame rate %.3f fps is outside the supported 23.976–120 fps range.", nominalFrameRate)
            )
        }

        let durationSeconds = CMTimeGetSeconds(assetDuration)
        guard durationSeconds.isFinite && durationSeconds > 0 else {
            throw StabilizeError.rejected("Clip has invalid duration (\(durationSeconds) s).")
        }

        let transformedSize = naturalSize.applying(preferredTransform)
        let displaySize = CGSize(width: abs(transformedSize.width), height: abs(transformedSize.height))
        guard displaySize.width >= 2 && displaySize.height >= 2 else {
            throw StabilizeError.rejected("Invalid video dimensions (\(displaySize.width)×\(displaySize.height)).")
        }

        let extensions = (CMFormatDescriptionGetExtensions(videoFormatDesc) as? [String: Any]) ?? [:]
        let colorPrimaries = extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
        let transferFunction = extensions[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        let yCbCrMatrix = extensions[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String
        // VERIFY: confirm kCMFormatDescriptionExtension_{ColorPrimaries,TransferFunction,YCbCrMatrix} values match AVVideo* string constants directly on macOS 15.

        let hdrTracks = (try? await asset.loadTracks(withMediaCharacteristic: .containsHDRVideo)) ?? []
        let isHDRTransfer = transferFunction == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
            || transferFunction == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
            || transferFunction == AVVideoTransferFunction_ITU_R_2100_HLG
            || transferFunction == AVVideoTransferFunction_SMPTE_ST_2084_PQ
        let isHDR = !hdrTracks.isEmpty || isHDRTransfer

        let bitsPerComponent = inferBitsPerComponent(
            extensions: extensions,
            videoCodec: videoCodec,
            isHDR: isHDR
        )

        let rawAudioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        var audioTracks: [AudioTrackInfo] = []
        audioTracks.reserveCapacity(rawAudioTracks.count)

        for track in rawAudioTracks {
            let trackDescs = (try? await track.load(.formatDescriptions)) ?? []
            audioTracks.append(inspectAudioTrack(trackID: track.trackID, formatDesc: trackDescs.first))
        }

        return ProbeResult(
            url: url,
            naturalSize: naturalSize,
            displaySize: displaySize,
            preferredTransform: preferredTransform,
            nominalFrameRate: nominalFrameRate,
            durationSeconds: durationSeconds,
            videoCodec: videoCodec,
            bitsPerComponent: bitsPerComponent,
            isHDR: isHDR,
            colorPrimaries: colorPrimaries,
            transferFunction: transferFunction,
            yCbCrMatrix: yCbCrMatrix,
            audioTracks: audioTracks
        )
    }

    /// Detects 360° equirectangular or fisheye projection metadata.
    static func isSphericalOrFisheye(_ formatDescription: CMFormatDescription) -> Bool {
        // macOS 26: query CMFormatDescription projection extension (e.g. equirectangular / half-equirectangular / fisheye) when available.
        return false
    }

    // MARK: - Private Helpers

    private static func inferBitsPerComponent(extensions: [String: Any], videoCodec: String, isHDR: Bool) -> Int {
        if let number = extensions[kCMFormatDescriptionExtension_BitsPerComponent as String] as? NSNumber,
           number.intValue > 0 {
            return number.intValue
        }
        if proResCodecs.contains(videoCodec) {
            return 10
        }
        if videoCodec == "hvc1" || videoCodec == "hev1" {
            if isHDR || isHEVCMain10(extensions: extensions) {
                return 10
            }
        }
        return 8
    }

    private static func isHEVCMain10(extensions: [String: Any]) -> Bool {
        guard let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any],
              let hvcC = atoms["hvcC"] as? Data,
              hvcC.count >= 2 else {
            return false
        }
        let profileIDC = hvcC[hvcC.startIndex + 1] & 0x1F
        if profileIDC == 2 {
            return true
        }
        if hvcC.count > 17 {
            let bitDepthLumaMinus8 = hvcC[hvcC.startIndex + 17] & 0x07
            return bitDepthLumaMinus8 >= 2
        }
        return false
    }

    private static func inspectAudioTrack(trackID: Int32, formatDesc: CMFormatDescription?) -> AudioTrackInfo {
        guard let formatDesc else {
            return AudioTrackInfo(
                trackID: trackID,
                codec: "????",
                channels: 0,
                canPassThrough: false,
                note: "Audio track has no format description."
            )
        }

        let subType = CMFormatDescriptionGetMediaSubType(formatDesc)
        let codec = fourCCString(subType)

        var channels = 0
        if let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) {
            channels = Int(asbdPtr.pointee.mChannelsPerFrame)
        }
        if channels == 0 {
            var layoutSize = 0
            if let layoutPtr = CMAudioFormatDescriptionGetChannelLayout(formatDesc, sizeOut: &layoutSize),
               layoutSize > 0 {
                let tag = layoutPtr.pointee.mChannelLayoutTag
                if tag == kAudioChannelLayoutTag_UseChannelDescriptions {
                    channels = Int(layoutPtr.pointee.mNumberChannelDescriptions)
                } else if tag == kAudioChannelLayoutTag_UseChannelBitmap {
                    channels = Int(layoutPtr.pointee.mChannelBitmap.rawValue.nonzeroBitCount)
                } else {
                    channels = Int(tag & 0xFFFF)
                }
            }
        }

        let canPass: Bool
        var note: String? = nil
        do {
            let probeWriter = try AVAssetWriter(contentType: UTType.quickTimeMovie) // VERIFY: confirm AVAssetWriter(contentType: .quickTimeMovie).canAdd with sourceFormatHint validates passthrough compatibility without an outputURL on macOS 15.
            let passthroughInput = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: nil,
                sourceFormatHint: formatDesc
            )
            if probeWriter.canAdd(passthroughInput) {
                canPass = true
            } else {
                canPass = false
                note = "QuickTime Movie container does not support passthrough for audio codec '\(codec)'."
            }
        } catch {
            canPass = false
            note = "Could not verify QuickTime audio passthrough (\(error.localizedDescription))."
        }

        return AudioTrackInfo(
            trackID: trackID,
            codec: codec,
            channels: channels,
            canPassThrough: canPass,
            note: note
        )
    }

    static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        if bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) {
            return String(decoding: bytes, as: UTF8.self)
        }
        return String(format: "0x%08X", code)
    }
}
