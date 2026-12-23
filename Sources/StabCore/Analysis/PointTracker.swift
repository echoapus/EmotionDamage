import CoreImage
import Dispatch
import simd

/// Camera motion between two frames: pyramidal Lucas–Kanade on a grid of points, then a RANSAC similarity
/// fit, so points on moving foreground subjects are outvoted by the background instead of bending the fit.
/// (Vision's whole-frame homography registration has no outlier rejection and invented rotation and zoom.)
enum PointTracker {
    struct Level {
        var width: Int, height: Int
        var pixels: [Float]
    }

    private static let levelCount = 4
    private static let targetPointCount = 576.0
    private static let radius = 7
    private static let minPoints = 20
    /// Below this share of agreeing points the frames do not show the same scene (or it is unreadable).
    private static let minInlierFraction = 0.3
    /// Inlier distance in analysis pixels: tracking error is a pixel amount whatever the analysis size
    /// (a fixed share of the height would be 0.46 px at --long-edge 540 and reject good points).
    static let inlierTolerancePixels = 0.8

    /// Luma pyramid, top row first, finest level first. Nil when nothing was rendered.
    static func pyramid(of image: CIImage, context: CIContext) -> [Level]? {
        let w = Int(image.extent.width), h = Int(image.extent.height)
        guard w > 0, h > 0 else { return nil }
        let luma = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        let gray = image.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": luma, "inputGVector": luma, "inputBVector": luma
        ])
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        context.render(gray, toBitmap: &bytes, rowBytes: w * 4, bounds: image.extent, format: .RGBA8, colorSpace: nil)
        // render(toBitmap:) reports no error; opaque frames always leave alpha > 0.
        guard bytes[3] > 0 else { return nil }

        var levels = [Level(width: w, height: h, pixels: [Float](unsafeUninitializedCapacity: w * h) { out, n in
            for i in 0..<(w * h) { out[i] = Float(bytes[i * 4]) }
            n = w * h
        })]
        for _ in 1..<levelCount {
            let s = levels[levels.count - 1], w2 = s.width / 2, h2 = s.height / 2
            levels.append(Level(width: w2, height: h2, pixels: [Float](unsafeUninitializedCapacity: w2 * h2) { out, n in
                s.pixels.withUnsafeBufferPointer { p in
                    for y in 0..<h2 {
                        for x in 0..<w2 {
                            let k = 2 * y * s.width + 2 * x
                            out[y * w2 + x] = 0.25 * (p[k] + p[k + 1] + p[k + s.width] + p[k + s.width + 1])
                        }
                    }
                }
                n = w2 * h2
            }))
        }
        return levels
    }

    /// Previous -> current motion, or nil when too few points agree on one.
    static func motion(from previous: [Level], to current: [Level]) -> Similarity? {
        let w = Double(previous[0].width), h = Double(previous[0].height)
        guard previous[0].width == current[0].width, previous[0].height == current[0].height else { return nil }
        let step = (w * h / targetPointCount).squareRoot()
        let columns = max(1, Int((w / step).rounded())), rows = max(1, Int((h / step).rounded()))

        var matches = [(from: SIMD2<Double>, to: SIMD2<Double>)?](repeating: nil, count: columns * rows)
        matches.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let out = buffer // each iteration writes only its own row
            DispatchQueue.concurrentPerform(iterations: rows) { row in
                for column in 0..<columns {
                    let x = Int((Double(column) + 0.5) / Double(columns) * w)
                    let y = Int((Double(row) + 0.5) / Double(rows) * h)
                    guard let d = displacement(x: x, y: y, from: previous, to: current) else { continue }
                    let p = SIMD2((Double(x) + 0.5 - w / 2) / h, (h / 2 - Double(y) - 0.5) / h)
                    out[row * columns + column] = (p, p + SIMD2(Double(d.x), -Double(d.y)) / h)
                }
            }
        }
        let found = matches.compactMap { $0 }
        return robustFit(from: found.map(\.from), to: found.map(\.to), tolerance: inlierTolerancePixels / h)
    }

    /// `tolerance` is in normalized units (frame height = 1); the default is 0.8 px at 540 lines.
    static func robustFit(from p: [SIMD2<Double>], to q: [SIMD2<Double>],
                          tolerance: Double = inlierTolerancePixels / 540) -> Similarity? {
        guard p.count >= minPoints, p.count == q.count else { return nil }
        func inliers(_ m: Similarity) -> [Int] {
            p.indices.filter { simd_length(m.apply(p[$0]) - q[$0]) < tolerance }
        }
        var rng = SeededGenerator() // seeded: the same clip must always give the same analysis
        var best: [Int] = []
        for _ in 0..<150 {
            let i = Int.random(in: p.indices, using: &rng), j = Int.random(in: p.indices, using: &rng)
            guard simd_length(p[i] - p[j]) > 0.3,
                  let m = SimilarityFit.fit(from: [p[i], p[j]], to: [q[i], q[j]]) else { continue }
            let agreeing = inliers(m)
            if agreeing.count > best.count { best = agreeing }
        }
        let required = max(minPoints / 2, Int(minInlierFraction * Double(p.count)))
        var result: Similarity?
        for _ in 0..<5 {
            guard best.count >= required,
                  let m = SimilarityFit.fit(from: best.map { p[$0] }, to: best.map { q[$0] }) else { return nil }
            result = m
            best = inliers(m)
        }
        return best.count >= required ? result : nil
    }

    /// Pixel displacement (y down) of the patch around (x, y); nil when it has no texture or leaves the frame.
    private static func displacement(x: Int, y: Int, from A: [Level], to B: [Level]) -> SIMD2<Float>? {
        let n = 2 * radius + 1
        var patch = [Float](repeating: 0, count: n * n), gradX = patch, gradY = patch
        var u = SIMD2<Float>.zero
        for l in stride(from: levelCount - 1, through: 0, by: -1) {
            u *= 2
            let w = A[l].width, h = A[l].height, x0 = x >> l, y0 = y >> l
            guard x0 > radius, y0 > radius, x0 < w - radius - 1, y0 < h - radius - 1 else {
                if l == 0 { return nil }
                continue // too close to the edge at this scale: start from a finer one
            }
            var xx: Float = 0, xy: Float = 0, yy: Float = 0
            A[l].pixels.withUnsafeBufferPointer { a in
                for j in 0..<n {
                    for i in 0..<n {
                        let k = (y0 + j - radius) * w + x0 + i - radius, m = j * n + i
                        let gx = 0.5 * (a[k + 1] - a[k - 1]), gy = 0.5 * (a[k + w] - a[k - w])
                        patch[m] = a[k]; gradX[m] = gx; gradY[m] = gy
                        xx += gx * gx; xy += gx * gy; yy += gy * gy
                    }
                }
            }
            let det = xx * yy - xy * xy, trace = xx + yy
            let minEigenvalue = 0.5 * (trace - max(0, trace * trace - 4 * det).squareRoot())
            guard det > 0, minEigenvalue > Float(n * n) else {
                if l == 0 { return nil }
                continue
            }
            let inside = B[l].pixels.withUnsafeBufferPointer { b -> Bool in
                for _ in 0..<8 {
                    let fx = Float(x0 - radius) + u.x, fy = Float(y0 - radius) + u.y
                    guard fx >= 0, fy >= 0, fx < Float(w - n), fy < Float(h - n) else { return false }
                    let xi = Int(fx), yi = Int(fy), ax = fx - Float(xi), ay = fy - Float(yi)
                    let w00 = (1 - ax) * (1 - ay), w10 = ax * (1 - ay), w01 = (1 - ax) * ay, w11 = ax * ay
                    var bx: Float = 0, by: Float = 0
                    for j in 0..<n {
                        let k = (yi + j) * w + xi
                        for i in 0..<n {
                            let m = j * n + i
                            let e = patch[m] - (w00 * b[k + i] + w10 * b[k + i + 1] + w01 * b[k + i + w] + w11 * b[k + i + w + 1])
                            bx += e * gradX[m]; by += e * gradY[m]
                        }
                    }
                    let du = SIMD2((yy * bx - xy * by) / det, (xx * by - xy * bx) / det)
                    u += du
                    if abs(du.x) + abs(du.y) < 0.02 { break }
                }
                return true
            }
            guard inside else { return nil }
        }
        return u
    }

    private struct SeededGenerator: RandomNumberGenerator {
        private var state: UInt64 = 42
        mutating func next() -> UInt64 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return state
        }
    }
}
