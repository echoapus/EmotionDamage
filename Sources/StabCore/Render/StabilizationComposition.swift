import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation

public enum StabilizationComposition {
    /// times[i] = FrameMotion.time of frame i (seconds), plan.transforms[i] applies to that frame.
    public static func make(
        asset: AVAsset,
        probe: ProbeResult,
        times: [Double],
        plan: CorrectionPlan,
        resampling: Resampling
    ) async throws -> AVVideoComposition {
        let resolvedPrimaries: String
        let resolvedTransfer: String
        let resolvedMatrix: String

        if probe.isHDR {
            guard let transfer = probe.transferFunction, !transfer.isEmpty else {
                throw StabilizeError.rejected("HDR source has no transfer function tag; cannot preserve HDR")
            }
            resolvedPrimaries = probe.colorPrimaries ?? AVVideoColorPrimaries_ITU_R_2020
            resolvedTransfer = transfer
            resolvedMatrix = probe.yCbCrMatrix
                ?? (resolvedPrimaries == AVVideoColorPrimaries_ITU_R_2020
                    ? AVVideoYCbCrMatrix_ITU_R_2020
                    : AVVideoYCbCrMatrix_ITU_R_709_2)
        } else {
            resolvedPrimaries = probe.colorPrimaries ?? AVVideoColorPrimaries_ITU_R_709_2
            resolvedTransfer = probe.transferFunction ?? AVVideoTransferFunction_ITU_R_709_2
            resolvedMatrix = probe.yCbCrMatrix
                ?? (resolvedPrimaries == AVVideoColorPrimaries_ITU_R_2020
                    ? AVVideoYCbCrMatrix_ITU_R_2020
                    : AVVideoYCbCrMatrix_ITU_R_709_2)
        }

        let videoTracks: [AVAssetTrack]
        do {
            videoTracks = try await asset.loadTracks(withMediaType: .video)
        } catch {
            throw StabilizeError.failed("Failed loading video track for composition: \(error.localizedDescription)")
        }
        guard let videoTrack = videoTracks.first else {
            throw StabilizeError.rejected("Asset contains no video track.")
        }

        let displaySize = probe.displaySize
        let outputExtent = CGRect(origin: .zero, size: displaySize)
        let transforms = plan.transforms
        let halfFrame = 0.5 / max(1.0, probe.nominalFrameRate)

        // VERIFY: confirm AVVideoComposition.videoComposition(with:applyingCIFiltersWithHandler:) async overload signature on macOS 15 SDK.
        let composition: AVVideoComposition
        do {
            composition = try await AVVideoComposition.videoComposition(
                with: asset,
                applyingCIFiltersWithHandler: { request in
                    let rawSource = request.sourceImage
                    let srcExtent = rawSource.extent
                    let uprightSource: CIImage
                    if srcExtent.isInfinite || srcExtent.origin == .zero {
                        uprightSource = rawSource
                    } else {
                        uprightSource = rawSource.transformed(
                            by: CGAffineTransform(translationX: -srcExtent.origin.x, y: -srcExtent.origin.y)
                        )
                    }

                    let compTime = request.compositionTime
                    guard compTime.isNumeric else {
                        request.finish(with: uprightSource, context: nil)
                        return
                    }
                    let t = CMTimeGetSeconds(compTime)
                    guard t.isFinite,
                          let idx = frameIndex(forTime: t, times: times, halfFrame: halfFrame),
                          transforms.indices.contains(idx) else {
                        request.finish(with: uprightSource, context: nil)
                        return
                    }

                    let ciTransform = transforms[idx].ciTransform(size: displaySize)
                    let rendered = Resampler.apply(
                        uprightSource,
                        transform: ciTransform,
                        outputExtent: outputExtent,
                        mode: resampling
                    )
                    request.finish(with: rendered, context: nil)
                }
            )
        } catch {
            throw StabilizeError.failed("Failed creating video composition: \(error.localizedDescription)")
        }

        // VERIFY: confirm AVVideoComposition.mutableCopy() preserves the Core Image filter applier and setting sourceTrackIDForFrameTiming preserves per-frame VFR PTS on macOS 15.
        guard let mutable = composition.mutableCopy() as? AVMutableVideoComposition else {
            throw StabilizeError.failed("Could not create AVMutableVideoComposition copy for frame timing and color setup.")
        }

        mutable.sourceTrackIDForFrameTiming = videoTrack.trackID
        mutable.renderSize = displaySize
        mutable.colorPrimaries = resolvedPrimaries
        mutable.colorTransferFunction = resolvedTransfer
        mutable.colorYCbCrMatrix = resolvedMatrix

        return mutable
    }

    /// Binary search for the last `times[i] <= time + halfFrame`.
    /// When adjacent VFR timestamps are closer than `halfFrame`, prefers the nearer timestamp so exact
    /// frame timestamps never jump ahead to the next frame.
    static func frameIndex(forTime time: Double, times: [Double], halfFrame: Double) -> Int? {
        guard !times.isEmpty else { return nil }
        let threshold = time + halfFrame
        if times[0] > threshold {
            return nil
        }

        var low = 0
        var high = times.count // invariant: times[low] <= threshold, (high == count || times[high] > threshold)
        while low + 1 < high {
            let mid = low + (high - low) / 2
            if times[mid] <= threshold {
                low = mid
            } else {
                high = mid
            }
        }

        var idx = low
        while idx > 0 && abs(times[idx - 1] - time) < abs(times[idx] - time) {
            idx -= 1
        }
        return idx
    }
}
