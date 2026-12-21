import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation

public enum Probe {
    private static let allowedVideoCodecs: Set<String> = [
        "avc1",
        "hvc1", "hev1",
        "apcn", "apch", "apcs", "apco", "ap4h", "ap4x"
    ]

    private static let proResCodecs: Set<String> = [
        "apcn", "apch", "apcs", "apco", "ap4h", "ap4x"
    ]

    private static let passthroughAudioCodecs: Set<String> = [
        "aac ",
        "lpcm",
        "alac",
        "ac-3",
        "ec-3",
        ".mp3",
        "opus",
        "flac"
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
        let isDecodable: Bool
        let assetDuration: CMTime
        do {
            async let descsLoad = videoTrack.load(.formatDescriptions)
            async let sizeLoad = videoTrack.load(.naturalSize)
            async let transformLoad = videoTrack.load(.preferredTransform)
            async let fpsLoad = videoTrack.load(.nominalFrameRate)
            async let decodableLoad = videoTrack.load(.isDecodable) // VERIFY: confirm AVAssetTrack.load(.isDecodable) async property is available on macOS 15 SDK.
            async let durationLoad = asset.load(.duration)

            formatDescriptions = try await descsLoad
            naturalSize = try await sizeLoad
            preferredTransform = try await transformLoad
            nominalFrameRateFloat = try await fpsLoad
            isDecodable = try await decodableLoad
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

        let extensions = (CMFormatDescriptionGetExtensions(videoFormatDesc) as? [String: Any]) ?? [:]
        let videoCodec = fourCCString(CMFormatDescriptionGetMediaSubType(videoFormatDesc))
        let profileDesc = describeCodecProfile(videoCodec: videoCodec, extensions: extensions)

        guard allowedVideoCodecs.contains(videoCodec) else {
            throw StabilizeError.rejected("Unsupported video codec '\(videoCodec)'\(profileDesc).")
        }

        guard isDecodable else {
            throw StabilizeError.rejected("Video track with codec '\(videoCodec)'\(profileDesc) is not decodable on this system.")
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

        guard isQuarterTurnTransform(preferredTransform) else {
            let angleDegrees = atan2(preferredTransform.b, preferredTransform.a) * 180.0 / .pi
            throw StabilizeError.rejected(
                String(
                    format: "Unsupported track rotation/transform (angle %.2f°, matrix [%.4f, %.4f, %.4f, %.4f]); only 90° quarter-turn rotations (optionally mirrored) are supported.",
                    angleDegrees,
                    preferredTransform.a,
                    preferredTransform.b,
                    preferredTransform.c,
                    preferredTransform.d
                )
            )
        }

        let transformedSize = naturalSize.applying(preferredTransform)
        let displaySize = CGSize(width: abs(transformedSize.width), height: abs(transformedSize.height))
        guard displaySize.width >= 2 && displaySize.height >= 2 else {
            throw StabilizeError.rejected("Invalid video dimensions (\(displaySize.width)×\(displaySize.height)).")
        }

        let colorPrimaries = extensions[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String
        let transferFunction = extensions[kCMFormatDescriptionExtension_TransferFunction as String] as? String
        let yCbCrMatrix = extensions[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String
        // VERIFY: confirm kCMFormatDescriptionExtension_{ColorPrimaries,TransferFunction,YCbCrMatrix} values match AVVideo* string constants directly on macOS 15.

        let hdrTracks: [AVAssetTrack]
        do {
            hdrTracks = try await asset.loadTracks(withMediaCharacteristic: .containsHDRVideo)
        } catch {
            throw StabilizeError.failed("Failed loading HDR track characteristics: \(error.localizedDescription)")
        }

        let isHDRTransfer = transferFunction == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
            || transferFunction == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
            || transferFunction == AVVideoTransferFunction_ITU_R_2100_HLG
            || transferFunction == AVVideoTransferFunction_SMPTE_ST_2084_PQ
        let isHDR = !hdrTracks.isEmpty || isHDRTransfer

        let bitsPerComponent = inferBitsPerComponent(
            extensions: extensions,
            videoCodec: videoCodec
        )

        let rawAudioTracks: [AVAssetTrack]
        do {
            rawAudioTracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            throw StabilizeError.failed("Failed loading audio tracks: \(error.localizedDescription)")
        }

        var audioTracks: [AudioTrackInfo] = []
        audioTracks.reserveCapacity(rawAudioTracks.count)

        for track in rawAudioTracks {
            let trackDescs: [CMFormatDescription]
            do {
                trackDescs = try await track.load(.formatDescriptions)
            } catch {
                throw StabilizeError.failed(
                    "Failed loading format descriptions for audio track \(track.trackID): \(error.localizedDescription)"
                )
            }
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
        // Spherical Video V2 (Insta360, GoPro, YouTube 360) stores `sv3d` (projection) / `st3d` (stereo)
        // boxes in the sample description; Core Media exposes them as extension atoms.
        // shortcut: misses V1 (XML uuid box at track level) and macOS 26 projection-kind tags; add them if
        // M4 footage slips through.
        let atomsKey = kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String
        guard let extensions = CMFormatDescriptionGetExtensions(formatDescription) as? [String: Any],
              let atoms = extensions[atomsKey] as? [String: Any] else { return false }
        return atoms.keys.contains { ["sv3d", "st3d", "proj"].contains($0) }
    }

    /// Returns true iff the linear part of `transform` is an exact multiple of 90° (unit-scale orthogonal, optionally mirrored).
    static func isQuarterTurnTransform(_ transform: CGAffineTransform) -> Bool {
        let eps: CGFloat = 1e-3
        let a = abs(transform.a)
        let b = abs(transform.b)
        let c = abs(transform.c)
        let d = abs(transform.d)

        let isEvenQuarterTurn = b <= eps && c <= eps && abs(a - 1.0) <= eps && abs(d - 1.0) <= eps
        let isOddQuarterTurn = a <= eps && d <= eps && abs(b - 1.0) <= eps && abs(c - 1.0) <= eps
        return isEvenQuarterTurn || isOddQuarterTurn
    }

    // MARK: - Private Helpers

    private static func describeCodecProfile(videoCodec: String, extensions: [String: Any]) -> String {
        var parts: [String] = []
        if let formatName = extensions[kCMFormatDescriptionExtension_FormatName as String] as? String,
           !formatName.isEmpty {
            parts.append(formatName)
        }
        if let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any] {
            if (videoCodec == "hvc1" || videoCodec == "hev1"),
               let hvcC = atoms["hvcC"] as? Data,
               hvcC.count >= 2 {
                let profileIDC = hvcC[hvcC.startIndex + 1] & 0x1F
                parts.append("HEVC profile \(profileIDC)")
            } else if videoCodec == "avc1",
                      let avcC = atoms["avcC"] as? Data,
                      avcC.count >= 2 {
                let profileIDC = avcC[avcC.startIndex + 1]
                parts.append("AVC profile \(profileIDC)")
            }
        }
        guard !parts.isEmpty else { return "" }
        return " (\(parts.joined(separator: ", ")))"
    }

    private static func inferBitsPerComponent(extensions: [String: Any], videoCodec: String) -> Int {
        if let number = extensions[kCMFormatDescriptionExtension_BitsPerComponent as String] as? NSNumber,
           number.intValue > 0 {
            return number.intValue
        }
        if proResCodecs.contains(videoCodec) {
            return 10
        }
        if videoCodec == "hvc1" || videoCodec == "hev1" {
            if let bitDepth = hevcBitDepth(extensions: extensions) {
                return bitDepth
            }
        }
        if videoCodec == "avc1", isAVC10BitProfile(extensions: extensions) {
            return 10
        }
        return 8
    }

    private static func hevcBitDepth(extensions: [String: Any]) -> Int? {
        guard let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any],
              let hvcC = atoms["hvcC"] as? Data,
              hvcC.count >= 2 else {
            return nil
        }
        if hvcC.count > 17 {
            let bitDepthLuma = 8 + Int(hvcC[hvcC.startIndex + 17] & 0x07)
            if bitDepthLuma >= 10 {
                return 10
            }
        }
        let profileIDC = hvcC[hvcC.startIndex + 1] & 0x1F
        if profileIDC == 2 {
            return 10
        }
        if hvcC.count >= 3 {
            // Main 10 compatibility flag is bit 2 counting from MSB of byte 2 (0x20).
            let compatByte0 = hvcC[hvcC.startIndex + 2]
            if (compatByte0 & 0x20) != 0 && profileIDC == 0 {
                return 10
            }
        }
        return nil
    }

    private static func isAVC10BitProfile(extensions: [String: Any]) -> Bool {
        guard let atoms = extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] as? [String: Any],
              let avcC = atoms["avcC"] as? Data,
              avcC.count >= 7 else {
            return false
        }
        let base = avcC.startIndex
        let profileIDC = avcC[base + 1]
        if profileIDC == 110 {
            return true
        }
        guard profileIDC == 100 || profileIDC == 122 || profileIDC == 144 || profileIDC == 244 else {
            return false
        }
        var cursor = 5
        let numSPS = Int(avcC[base + cursor] & 0x1F)
        cursor += 1
        for _ in 0..<numSPS {
            guard cursor + 2 <= avcC.count else { return false }
            let len = (Int(avcC[base + cursor]) << 8) | Int(avcC[base + cursor + 1])
            cursor += 2 + len
            guard cursor <= avcC.count else { return false }
        }
        guard cursor < avcC.count else { return false }
        let numPPS = Int(avcC[base + cursor])
        cursor += 1
        for _ in 0..<numPPS {
            guard cursor + 2 <= avcC.count else { return false }
            let len = (Int(avcC[base + cursor]) << 8) | Int(avcC[base + cursor + 1])
            cursor += 2 + len
            guard cursor <= avcC.count else { return false }
        }
        // Trailer: byte 0 = chroma_format, byte 1 = bit_depth_luma_minus8 (low 3 bits).
        guard cursor + 2 <= avcC.count else { return false }
        let bitDepthLumaMinus8 = avcC[base + cursor + 1] & 0x07
        return bitDepthLumaMinus8 >= 2
    }

    private static func inspectAudioTrack(trackID: Int32, formatDesc: CMFormatDescription?) -> AudioTrackInfo {
        guard let formatDesc else {
            return AudioTrackInfo(
                trackID: trackID,
                codec: "????",
                channels: 0,
                canPassThrough: false,
                note: "audio codec ???? cannot be passed through"
            )
        }

        let subType = CMFormatDescriptionGetMediaSubType(formatDesc)
        let codec = fourCCString(subType)

        var channels = 0
        if let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) {
            channels = Int(asbdPtr.pointee.mChannelsPerFrame)
        }
        if channels == 0 {
            let audioFormat = AVAudioFormat(cmAudioFormatDescription: formatDesc) // VERIFY: confirm AVAudioFormat(cmAudioFormatDescription:) initializer signature via import AVFoundation on macOS 15 SDK.
            channels = Int(audioFormat.channelCount)
        }

        let canPass = passthroughAudioCodecs.contains(codec)
        let note: String? = canPass ? nil : "audio codec \(codec) cannot be passed through"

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
