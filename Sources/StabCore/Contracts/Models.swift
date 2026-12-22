import CoreGraphics
import Foundation

// Shared data types. Owned by Claude: agents must not change this folder (see tasks/).

// MARK: - Errors

public enum StabilizeError: Error, LocalizedError, Equatable {
    /// Input refused at file selection (unsupported container/codec, 360°, out-of-range fps...).
    case rejected(String)
    /// Processing failed; the message must say why in measurable terms (N5).
    case failed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .rejected(let m): return "Unsupported file: \(m)"
        case .failed(let m): return m
        case .cancelled: return "Cancelled."
        }
    }
}

// MARK: - Probe

public struct AudioTrackInfo: Sendable, Equatable {
    public var trackID: Int32
    public var codec: String            // FourCC, e.g. "aac ", "lpcm"
    public var channels: Int
    public var canPassThrough: Bool
    public var note: String?            // reason when it cannot be passed through

    public init(trackID: Int32, codec: String, channels: Int, canPassThrough: Bool, note: String? = nil) {
        self.trackID = trackID
        self.codec = codec
        self.channels = channels
        self.canPassThrough = canPassThrough
        self.note = note
    }
}

public struct ProbeResult: Sendable {
    public var url: URL
    public var naturalSize: CGSize              // stored (encoded) size
    public var displaySize: CGSize              // after preferredTransform, always positive
    public var preferredTransform: CGAffineTransform
    public var nominalFrameRate: Double
    public var durationSeconds: Double
    public var videoCodec: String               // FourCC
    public var bitsPerComponent: Int            // 8 or 10
    public var isHDR: Bool
    public var colorPrimaries: String?          // AVVideoColorPrimaries_* value when tagged
    public var transferFunction: String?        // AVVideoTransferFunction_* value when tagged
    public var yCbCrMatrix: String?             // AVVideoYCbCrMatrix_* value when tagged
    public var audioTracks: [AudioTrackInfo]

    public init(url: URL, naturalSize: CGSize, displaySize: CGSize, preferredTransform: CGAffineTransform,
                nominalFrameRate: Double, durationSeconds: Double, videoCodec: String, bitsPerComponent: Int,
                isHDR: Bool, colorPrimaries: String?, transferFunction: String?, yCbCrMatrix: String?,
                audioTracks: [AudioTrackInfo]) {
        self.url = url
        self.naturalSize = naturalSize
        self.displaySize = displaySize
        self.preferredTransform = preferredTransform
        self.nominalFrameRate = nominalFrameRate
        self.durationSeconds = durationSeconds
        self.videoCodec = videoCodec
        self.bitsPerComponent = bitsPerComponent
        self.isHDR = isHDR
        self.colorPrimaries = colorPrimaries
        self.transferFunction = transferFunction
        self.yCbCrMatrix = yCbCrMatrix
        self.audioTracks = audioTracks
    }
}

// MARK: - Analysis and sidecar

public struct Fingerprint: Codable, Sendable, Equatable {
    public var fileSize: Int64
    public var modificationTime: Double         // seconds since 1970
    public var headHash: String                 // SHA256 hex of video sample data, first 3 s
    public var tailHash: String                 // SHA256 hex of video sample data, last 3 s

    public init(fileSize: Int64, modificationTime: Double, headHash: String, tailHash: String) {
        self.fileSize = fileSize
        self.modificationTime = modificationTime
        self.headHash = headHash
        self.tailHash = tailHash
    }
}

/// Raw analysis of one frame. Never contains smoothed values (#7).
public struct FrameMotion: Codable, Sendable, Equatable {
    /// Presentation time in seconds (source PTS).
    public var time: Double
    /// Maps a scene point's position in the PREVIOUS frame to its position in THIS frame,
    /// in normalized display coordinates (see `Similarity`). Identity for frame 0 and for
    /// the first frame of a shot.
    public var motion: Similarity
    /// Photometric residual after registration, 0 = perfect. Confidence metric (#4).
    public var residual: Double
    /// Scene-cut score against the previous frame; higher = more likely a cut.
    public var cutScore: Double
    /// Registration failed; `motion` carries the last valid motion forward (#43).
    public var failed: Bool
    public var failureReason: String?

    public init(time: Double, motion: Similarity, residual: Double, cutScore: Double,
                failed: Bool = false, failureReason: String? = nil) {
        self.time = time
        self.motion = motion
        self.residual = residual
        self.cutScore = cutScore
        self.failed = failed
        self.failureReason = failureReason
    }
}

public struct AnalysisResult: Sendable, Equatable {
    public var frames: [FrameMotion]
    /// Frame indices that START a new shot (always >= 1).
    public var detectedCuts: [Int]
    /// Analysis image size (display orientation), e.g. 960x540.
    public var analysisWidth: Int
    public var analysisHeight: Int

    public init(frames: [FrameMotion], detectedCuts: [Int], analysisWidth: Int, analysisHeight: Int) {
        self.frames = frames
        self.detectedCuts = detectedCuts
        self.analysisWidth = analysisWidth
        self.analysisHeight = analysisHeight
    }
}

public struct Sidecar: Codable, Sendable, Equatable {
    /// 2: motion comes from PointTracker; version 1 motion was unreliable and must be re-analysed.
    public static let currentFormatVersion = 2

    public var formatVersion: Int
    public var fingerprint: Fingerprint
    public var analysisWidth: Int
    public var analysisHeight: Int
    public var nominalFrameRate: Double
    public var frames: [FrameMotion]
    public var detectedCuts: [Int]
    /// Manual corrections (#23), kept apart from detection.
    public var cutsAdded: [Int]
    public var cutsRemoved: [Int]

    public init(fingerprint: Fingerprint, analysis: AnalysisResult, nominalFrameRate: Double,
                cutsAdded: [Int] = [], cutsRemoved: [Int] = []) {
        self.formatVersion = Sidecar.currentFormatVersion
        self.fingerprint = fingerprint
        self.analysisWidth = analysis.analysisWidth
        self.analysisHeight = analysis.analysisHeight
        self.nominalFrameRate = nominalFrameRate
        self.frames = analysis.frames
        self.detectedCuts = analysis.detectedCuts
        self.cutsAdded = cutsAdded
        self.cutsRemoved = cutsRemoved
    }

    /// detected + added − removed, sorted.
    public var effectiveCuts: [Int] {
        Set(detectedCuts).union(cutsAdded).subtracting(cutsRemoved).sorted()
    }
}

// MARK: - Settings and plan

public enum SmoothingMode: String, Codable, Sendable, CaseIterable {
    case smooth, lock
}

public enum Resampling: String, Codable, Sendable, CaseIterable {
    case bilinear, bicubic, lanczos
}

public struct StabilizationSettings: Codable, Sendable, Equatable {
    public static let smoothingRange: ClosedRange<Double> = 0.1...3.0
    public static let cropRange: ClosedRange<Double> = 0...20

    public var smoothingSeconds: Double
    public var mode: SmoothingMode
    public var cropPercent: Double
    public var resampling: Resampling

    public init(smoothingSeconds: Double = 1.0, mode: SmoothingMode = .smooth,
                cropPercent: Double = 5, resampling: Resampling = .bicubic) {
        self.smoothingSeconds = smoothingSeconds
        self.mode = mode
        self.cropPercent = cropPercent
        self.resampling = resampling
    }
}

/// Output of the trajectory planner: what the renderer applies.
public struct CorrectionPlan: Sendable, Equatable {
    /// One per frame. Maps a point of the SOURCE frame (normalized display coordinates)
    /// to its position in the OUTPUT frame. Already includes the crop zoom, so the renderer
    /// only applies it: `output = source.transformed(by: t.ciTransform(size: displaySize))`.
    public var transforms: [Similarity]
    /// Smallest crop (percent) that keeps every frame free of exposed borders (#17). Smooth mode plans
    /// its path inside the chosen crop, so there this is the part of the crop the path uses.
    public var requiredCropPercent: Double
    /// Frames whose correction was reduced to stay inside the chosen crop (#17).
    public var clampedFrames: [Int]

    public init(transforms: [Similarity], requiredCropPercent: Double, clampedFrames: [Int]) {
        self.transforms = transforms
        self.requiredCropPercent = requiredCropPercent
        self.clampedFrames = clampedFrames
    }
}

// MARK: - Export

public enum ExportCodec: String, Codable, Sendable, CaseIterable {
    case h264, hevc, prores422

    /// Can this codec carry an HDR (HLG/PQ, 10-bit) source without converting it to SDR (#28)?
    public var carriesHDR: Bool { self != .h264 }

    /// `self`, or HEVC when the source is HDR or 10-bit and H.264 would be refused.
    public func supported(for probe: ProbeResult) -> ExportCodec {
        self == .h264 && (probe.isHDR || probe.bitsPerComponent > 8) ? .hevc : self
    }
}
