import Foundation

/// L1-optimal camera path (after Grundmann et al. 2011): piecewise still, constant-speed or gently
/// accelerating, found with the crop limit built in instead of cutting corrections back afterwards.
///
/// Minimizes a weighted Σ |path − raw| + |velocity| + |acceleration| + |jerk| while no crop corner leaves the
/// source frame. Newton steps on smoothed absolute values and a log barrier; each step is one banded
/// Cholesky factorization, so the cost is linear in the frame count.
enum L1Path {
    private static let band = 15 // 4 values per frame, jerk spans 3 frames back: 4 * 3 + 3
    private static let stencils: [[Double]] = [[1], [-1, 1], [1, -2, 1], [-1, 3, -3, 1]]

    /// `holdSeconds`: back-and-forth movement shorter than this is removed, longer movement is followed.
    /// `crop` is a fraction. Returns `raw` when there is no crop to move within.
    static func solve(_ raw: [Similarity], crop: Double, aspectRatio: Double, frameRate: Double,
                      holdSeconds: Double) -> [Similarity] {
        let frameCount = raw.count, n = 4 * frameCount
        guard frameCount > 1, crop > 0 else { return raw }

        // Each order of difference scales with one more power of time, so `hold` stretches the whole behaviour.
        // 1/12 and 1/14.4 are tuned on handheld clips: more is gentler, less is stiller.
        let rate = frameRate / 30, hold = holdSeconds * frameRate
        let weights = [2 / hold, 1, hold / 12, hold * hold / 14.4]
        let precision = [1, 1, 1 / rate, 1 / (rate * rate)]

        // Correction `d = path - raw` moves crop corner c by d.xy + J(c - raw.xy)·(rotation, logScale), to first
        // order. 2% of the crop is kept back for what that leaves out; the planner still checks every frame.
        let limits = [0.98 * crop * aspectRatio / 2, 0.98 * crop / 2]
        var rows = [Double]()
        rows.reserveCapacity(frameCount * 32)
        for r in raw {
            for sx in [-1.0, 1.0] {
                for sy in [-1.0, 1.0] {
                    let x = sx * aspectRatio / 2 * (1 - crop) - r.tx, y = sy * 0.5 * (1 - crop) - r.ty
                    rows += [1, 0, -y, x, 0, 1, x, y]
                }
            }
        }
        let rowCount = 8 * frameCount

        // Each evaluation is linear in `d`, so a step along `delta` is just `value + step * change`.
        func differences(_ v: [Double], _ order: Int) -> [Double] {
            let s = stencils[order]
            return (0..<max(0, n - 4 * order)).map { j in
                var sum = 0.0
                for m in s.indices { sum += s[m] * v[j + 4 * m] }
                return sum
            }
        }
        func cornerMoves(_ v: [Double]) -> [Double] {
            (0..<rowCount).map { k in
                let f = 4 * (k / 8), o = 4 * k
                return rows[o] * v[f] + rows[o + 1] * v[f + 1] + rows[o + 2] * v[f + 2] + rows[o + 3] * v[f + 3]
            }
        }

        let start = raw.flatMap { [$0.tx, $0.ty, $0.rotation, $0.logScale] }
        var d = [Double](repeating: 0, count: n) // no correction: always inside the frame
        var terms = [d] + (1...3).map { differences(start, $0) }
        var moves = [Double](repeating: 0, count: rowCount)
        var duals = terms.map { [Double](repeating: 0, count: $0.count) }

        // Cost at `terms + step * termChange`, `moves + step * moveChange`, without building those arrays
        // (the line search tries up to 30 steps per Newton step).
        func cost(_ step: Double, _ termChange: [[Double]], _ moveChange: [Double],
                  _ eps: [Double], _ barrier: Double) -> Double {
            var sum = 0.0
            for k in terms.indices {
                let w = weights[k], e2 = eps[k] * eps[k], t = terms[k], c = termChange[k]
                for j in t.indices {
                    let v = t[j] + step * c[j]
                    sum += w * (v * v + e2).squareRoot()
                }
            }
            for k in moves.indices {
                let b = limits[k % 2], v = moves[k] + step * moveChange[k], room = b * b - v * v
                guard room > 0 else { return .infinity }
                sum -= barrier * log(room)
            }
            return sum
        }

        var tightness = 1.0
        while tightness > 1e-5, !Task.isCancelled {
            tightness *= 0.7
            let eps = precision.map { max(1e-8, 1e-3 * tightness * $0) }, barrier = 1e-3 * tightness
            for _ in 0..<2 {
                var hessian = [Double](repeating: 0, count: n * (band + 1)) // lower band, [i * 16 + (i - j)]
                var delta = [Double](repeating: 0, count: n)                // starts as the negative gradient
                for k in terms.indices {
                    let s = stencils[k], w = weights[k]
                    for j in terms[k].indices {
                        let v = terms[k][j], size = (v * v + eps[k] * eps[k]).squareRoot()
                        let curvature = max(1e-9, (w - duals[k][j] * v / size) / size)
                        for a in s.indices {
                            delta[j + 4 * a] -= s[a] * w * v / size
                            for b in 0...a { hessian[(j + 4 * a) * (band + 1) + 4 * (a - b)] += curvature * s[a] * s[b] }
                        }
                    }
                }
                for k in moves.indices {
                    let b = limits[k % 2], v = moves[k], low = 1 / (b + v), high = 1 / (b - v), f = 4 * (k / 8)
                    for p in 0..<4 {
                        delta[f + p] -= barrier * (high - low) * rows[4 * k + p]
                        for q in 0...p {
                            hessian[(f + p) * (band + 1) + p - q] +=
                                barrier * (high * high + low * low) * rows[4 * k + p] * rows[4 * k + q]
                        }
                    }
                }
                solveBanded(&hessian, &delta)

                let termChange = terms.indices.map { differences(delta, $0) }, moveChange = cornerMoves(delta)
                let before = cost(0, termChange, moveChange, eps, barrier)
                var step = 1.0, accepted = false
                for _ in 0..<30 {
                    if cost(step, termChange, moveChange, eps, barrier) < before {
                        for k in terms.indices {
                            let w = weights[k]
                            for j in terms[k].indices {
                                let v = terms[k][j], size = (v * v + eps[k] * eps[k]).squareRoot()
                                let target = w * v / size + (w - duals[k][j] * v / size) / size * termChange[k][j]
                                duals[k][j] = min(max(duals[k][j] + step * (target - duals[k][j]), -w), w)
                            }
                        }
                        for j in d.indices { d[j] += step * delta[j] }
                        terms = terms.indices.map { k in zip(terms[k], termChange[k]).map { $0 + step * $1 } }
                        moves = zip(moves, moveChange).map { $0 + step * $1 }
                        accepted = true
                        break
                    }
                    step /= 2
                }
                if !accepted { break } // as good as it gets at this tightness
            }
        }
        return raw.indices.map { i in
            Similarity(tx: raw[i].tx + d[4 * i], ty: raw[i].ty + d[4 * i + 1],
                       rotation: raw[i].rotation + d[4 * i + 2], logScale: raw[i].logScale + d[4 * i + 3])
        }
    }

    /// Solves A·x = b in place for a symmetric positive definite band matrix.
    private static func solveBanded(_ a: inout [Double], _ b: inout [Double]) {
        let n = b.count, width = band + 1
        a.withUnsafeMutableBufferPointer { a in
            b.withUnsafeMutableBufferPointer { b in
                for i in 0..<n {
                    let first = max(0, i - band)
                    for j in first...i {
                        var v = a[i * width + i - j]
                        for m in first..<j { v -= a[i * width + i - m] * a[j * width + j - m] }
                        a[i * width + i - j] = i == j ? max(v, 1e-14).squareRoot() : v / a[j * width]
                    }
                    for m in first..<i { b[i] -= a[i * width + i - m] * b[m] }
                    b[i] /= a[i * width]
                }
                for i in stride(from: n - 1, through: 0, by: -1) {
                    for m in (i + 1)..<max(i + 1, min(n, i + band + 1)) { b[i] -= a[m * width + m - i] * b[m] }
                    b[i] /= a[i * width]
                }
            }
        }
    }
}
