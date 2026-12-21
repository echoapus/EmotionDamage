import CoreGraphics
import Foundation
import simd

/// 2D similarity transform (translation, rotation, uniform scale).
///
/// Coordinate convention used everywhere in StabCore ("normalized display coordinates"):
/// origin at the frame centre, x to the right, y UP, 1 unit = the display frame height.
/// The frame is in display orientation (the track's preferredTransform already applied).
///
/// `apply(p) = scale * R(rotation) * p + (tx, ty)`, rotation counter-clockwise in radians.
public struct Similarity: Codable, Sendable, Equatable {
    public var tx: Double
    public var ty: Double
    public var rotation: Double
    /// Natural log of the scale factor, so that smoothing and averaging are linear.
    public var logScale: Double

    public init(tx: Double = 0, ty: Double = 0, rotation: Double = 0, logScale: Double = 0) {
        self.tx = tx
        self.ty = ty
        self.rotation = rotation
        self.logScale = logScale
    }

    public static let identity = Similarity()

    public var scale: Double { exp(logScale) }

    public func apply(_ p: SIMD2<Double>) -> SIMD2<Double> {
        let c = cos(rotation) * scale, s = sin(rotation) * scale
        return SIMD2(c * p.x - s * p.y + tx, s * p.x + c * p.y + ty)
    }

    /// `self ∘ other`: apply `other` first, then `self`.
    public func composed(after other: Similarity) -> Similarity {
        let t = apply(SIMD2(other.tx, other.ty))
        return Similarity(tx: t.x, ty: t.y,
                          rotation: rotation + other.rotation,
                          logScale: logScale + other.logScale)
    }

    public var inverse: Similarity {
        let linear = Similarity(rotation: -rotation, logScale: -logScale)
        let t = linear.apply(SIMD2(tx, ty))
        return Similarity(tx: -t.x, ty: -t.y, rotation: -rotation, logScale: -logScale)
    }

    /// The same transform in Core Image pixel space (origin bottom-left, y up, pixels)
    /// for an image of `size` in display orientation. Use with `CIImage.transformed(by:)`.
    public func ciTransform(size: CGSize) -> CGAffineTransform {
        let h = Double(size.height), cx = Double(size.width) / 2, cy = h / 2
        let c = cos(rotation) * scale, s = sin(rotation) * scale
        return CGAffineTransform(a: c, b: s, c: -s, d: c,
                                 tx: cx - c * cx + s * cy + tx * h,
                                 ty: cy - s * cx - c * cy + ty * h)
    }
}

/// Least-squares similarity fit between matched point sets (closed form, complex-number form
/// of Umeyama for 2D). Returns nil for degenerate input.
public enum SimilarityFit {
    public static func fit(from src: [SIMD2<Double>], to dst: [SIMD2<Double>]) -> Similarity? {
        guard src.count == dst.count, src.count >= 2 else { return nil }
        let n = Double(src.count)
        let ms = src.reduce(SIMD2<Double>.zero, +) / n
        let md = dst.reduce(SIMD2<Double>.zero, +) / n
        var re = 0.0, im = 0.0, den = 0.0
        for (p, q) in zip(src, dst) {
            let a = p - ms, b = q - md
            re += a.x * b.x + a.y * b.y
            im += a.x * b.y - a.y * b.x
            den += a.x * a.x + a.y * a.y
        }
        let mag = (re * re + im * im).squareRoot()
        guard den > 1e-12, mag > 1e-12 else { return nil }
        let linear = Similarity(rotation: atan2(im, re), logScale: log(mag / den))
        let t = md - linear.apply(ms)
        return Similarity(tx: t.x, ty: t.y, rotation: linear.rotation, logScale: linear.logScale)
    }
}
