import Foundation
import simd

/// Pinhole intrinsics in pixels of one image grid.
struct CameraIntrinsics: Codable, Equatable {
    var fx: Double
    var fy: Double
    var cx: Double
    var cy: Double

    func scaled(x sx: Double, y sy: Double) -> CameraIntrinsics {
        CameraIntrinsics(fx: fx * sx, fy: fy * sy, cx: cx * sx, cy: cy * sy)
    }

    /// Ray through pixel (u, v) in camera coordinates (x right, y down, z forward), z = 1.
    func ray(_ u: Double, _ v: Double) -> SIMD3<Double> {
        SIMD3((u - cx) / fx, (v - cy) / fy, 1)
    }

    func project(_ p: SIMD3<Double>) -> SIMD2<Double> {
        SIMD2(p.x / p.z * fx + cx, p.y / p.z * fy + cy)
    }
}

/// A pixel rectangle (x0, y0) to (x1, y1).
struct StackRect: Codable, Equatable {
    var x0: Double
    var y0: Double
    var x1: Double
    var y1: Double

    var width: Double { x1 - x0 }
    var height: Double { y1 - y0 }
    var center: SIMD2<Double> { SIMD2((x0 + x1) / 2, (y0 + y1) / 2) }

    func scaled(x sx: Double, y sy: Double) -> StackRect {
        StackRect(x0: x0 * sx, y0: y0 * sy, x1: x1 * sx, y1: y1 * sy)
    }
}

/// LiDAR depth: z distance in metres per pixel (0 or NaN where there is no reading).
struct DepthImage {
    var width: Int
    var height: Int
    var depth: [Float]
    var confidence: [UInt8]?
}

/// The stack face plane in camera coordinates: normal . X + d = 0, normal toward the camera.
struct StackPlane: Codable {
    var normal: SIMD3<Double>
    var d: Double
    var inliers: Double
    var rmsMM: Double
    var fromDepth: Bool

    static func frontal(at z: Double) -> StackPlane {
        StackPlane(normal: SIMD3(0, 0, -1), d: z, inliers: 0, rmsMM: 0, fromDepth: false)
    }

    /// Where the ray through a pixel meets the plane.
    func intersect(_ ray: SIMD3<Double>) -> SIMD3<Double> {
        let t = -d / simd_dot(normal, ray)
        return ray * t
    }
}

/// The face resampled onto its plane: rows run along the stacking axis (sY mm per row), columns
/// along the sheet edges (sX mm per column).
struct RectifiedFace {
    var face: FloatImage
    var cb: FloatImage?
    var cr: FloatImage?
    var sY: Double
    var sX: Double
    var origin: SIMD3<Double>      // camera-frame point of the face's corner (row 0, column 0)
    var u: SIMD3<Double>           // unit vector along the columns (the sheet edges)
    var v: SIMD3<Double>           // unit vector along the rows (the stacking axis)
    var distanceM: Double
    var tiltDeg: Double
    var intrinsics: CameraIntrinsics

    func point(row: Double, col: Double) -> SIMD3<Double> {
        origin + u * (col * sX / 1000) + v * (row * sY / 1000)
    }

    /// Photo pixel of a face position: for drawing the counted sheets onto the photo.
    func imagePoint(row: Double, col: Double) -> SIMD2<Double> {
        intrinsics.project(point(row: row, col: col))
    }
}

/// Geometry of one photo: plane from LiDAR, edge direction, rectification and the on-face mask
/// (mirrors tools/stockcount/stackcount.py).
enum StackGeometry {
    static let edgeSearchPx = 600.0
    static let edgeFineStepDeg = 0.2
    static let edgeRefineDeg = 2.5
    static let maxRows = 6000
    static let maxCols = 800
    static let oversample = 1.25

    // MARK: - Plane

    /// RANSAC plane through the LiDAR points inside the ROI (depth pixels), refined by PCA.
    static func planeFromDepth(_ depth: DepthImage, intrinsics K: CameraIntrinsics, roi: StackRect,
                               iterations: Int = 300, seed: UInt64 = 7) -> StackPlane {
        let x0 = max(0, StackMath.pyRound(roi.x0)), y0 = max(0, StackMath.pyRound(roi.y0))
        let x1 = min(depth.width, StackMath.pyRound(roi.x1)), y1 = min(depth.height, StackMath.pyRound(roi.y1))
        var pts: [SIMD3<Double>] = []
        var all: [Double] = []
        if x0 < x1 && y0 < y1 {
            for v in y0..<y1 {
                for u in x0..<x1 {
                    let i = v * depth.width + u
                    let z = Double(depth.depth[i])
                    guard z.isFinite, z > 0 else { continue }
                    all.append(z)
                    guard z > 0.15, z < 6 else { continue }
                    if let c = depth.confidence, c[i] < 1 { continue }
                    pts.append(SIMD3((Double(u) + 0.5 - K.cx) / K.fx * z, (Double(v) + 0.5 - K.cy) / K.fy * z, z))
                }
            }
        }
        guard pts.count >= 30 else { return .frontal(at: all.isEmpty ? 1.0 : StackMath.median(all)) }
        let zmed = StackMath.median(pts.map(\.z))
        let tol = max(0.006, 0.012 * zmed)
        var rng = StackRandom(seed: seed)
        var bestN = SIMD3<Double>(0, 0, -1), bestD = zmed, bestIn = -1
        for _ in 0..<iterations {
            let i = rng.int(below: pts.count), j = rng.int(below: pts.count), k = rng.int(below: pts.count)
            if i == j || j == k || i == k { continue }
            var n = simd_cross(pts[j] - pts[i], pts[k] - pts[i])
            let ln = simd_length(n)
            if ln < 1e-9 { continue }
            n /= ln
            let d = -simd_dot(n, pts[i])
            var inl = 0
            for p in pts where abs(simd_dot(n, p) + d) < tol { inl += 1 }
            if inl > bestIn { bestN = n; bestD = d; bestIn = inl }
        }
        for _ in 0..<2 {
            let q = pts.filter { abs(simd_dot(bestN, $0) + bestD) < tol }
            guard q.count >= 3 else { break }
            var mean = SIMD3<Double>(repeating: 0)
            for p in q { mean += p }
            mean /= Double(q.count)
            var cov = [[Double]](repeating: [0, 0, 0], count: 3)
            for p in q {
                let r = p - mean
                for a in 0..<3 { for b in 0..<3 { cov[a][b] += r[a] * r[b] } }
            }
            bestN = smallestEigenvector(cov)
            bestD = -simd_dot(bestN, mean)
        }
        if bestN.z > 0 { bestN = -bestN; bestD = -bestD }
        let on = pts.filter { abs(simd_dot(bestN, $0) + bestD) < tol }
        var ss = 0.0
        for p in on { let e = simd_dot(bestN, p) + bestD; ss += e * e }
        let rms = on.isEmpty ? 0 : (ss / Double(on.count)).squareRoot() * 1000
        return StackPlane(normal: bestN, d: bestD, inliers: Double(on.count) / Double(pts.count), rmsMM: rms, fromDepth: true)
    }

    /// Eigenvector of the smallest eigenvalue of a symmetric 3x3 matrix (Jacobi rotations).
    static func smallestEigenvector(_ m: [[Double]]) -> SIMD3<Double> {
        var a = m
        var v: [[Double]] = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
        for _ in 0..<60 {
            var p = 0, q = 1
            var off = abs(a[0][1])
            if abs(a[0][2]) > off { off = abs(a[0][2]); p = 0; q = 2 }
            if abs(a[1][2]) > off { off = abs(a[1][2]); p = 1; q = 2 }
            if off < 1e-18 { break }
            let theta = (a[q][q] - a[p][p]) / (2 * a[p][q])
            let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + (theta * theta + 1).squareRoot())
            let c = 1 / (t * t + 1).squareRoot(), s = t * c
            for k in 0..<3 {
                let akp = a[k][p], akq = a[k][q]
                a[k][p] = c * akp - s * akq
                a[k][q] = s * akp + c * akq
            }
            for k in 0..<3 {
                let apk = a[p][k], aqk = a[q][k]
                a[p][k] = c * apk - s * aqk
                a[q][k] = s * apk + c * aqk
            }
            for k in 0..<3 {
                let vkp = v[k][p], vkq = v[k][q]
                v[k][p] = c * vkp - s * vkq
                v[k][q] = s * vkp + c * vkq
            }
        }
        var i = 0
        if a[1][1] < a[i][i] { i = 1 }
        if a[2][2] < a[i][i] { i = 2 }
        let e = SIMD3(v[0][i], v[1][i], v[2][i])
        let l = simd_length(e)
        return l > 0 ? e / l : SIMD3(0, 0, -1)
    }

    // MARK: - Edge direction

    /// Mean of the image along lines perpendicular to direction theta, one sample per pixel of
    /// distance. Each pixel is split linearly between its two nearest bins (nearest-bin rounding
    /// makes moire patterns that look periodic at oblique angles). Bins near the corners, where
    /// few pixels fall, are dropped.
    static func projectionProfile(_ sub: [Double], width w: Int, height h: Int, theta: Double) -> [Double] {
        let c = cos(theta), s = sin(theta)
        let hw = Double(w) / 2, hh = Double(h) / 2
        var minP = Double.infinity, maxP = -Double.infinity
        for (x, y) in [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)] {
            let p = (Double(x) - hw) * c + (Double(y) - hh) * s
            minP = min(minP, p)
            maxP = max(maxP, p)
        }
        let bins = Int((maxP - minP).rounded(.down)) + 3
        var cnt = [Double](repeating: 0, count: bins)
        var tot = [Double](repeating: 0, count: bins)
        for y in 0..<h {
            let base = (Double(y) - hh) * s - minP
            for x in 0..<w {
                let p = max(0, (Double(x) - hw) * c + base)
                let b0 = Int(p)
                let f = p - Double(b0)
                let v = sub[y * w + x]
                cnt[b0] += 1 - f
                tot[b0] += (1 - f) * v
                cnt[b0 + 1] += f
                tot[b0 + 1] += f * v
            }
        }
        let peak = cnt.max() ?? 0
        let limit = max(8.0, 0.25 * peak)
        guard let first = cnt.firstIndex(where: { $0 >= limit }),
              let last = cnt.lastIndex(where: { $0 >= limit }), last - first + 1 >= 8 else { return [] }
        return (first...last).map { tot[$0] / max(cnt[$0], 1e-9) }
    }

    /// Separable Gaussian blur with the same edge handling as StackMath.smooth.
    static func blur(_ img: [Double], width w: Int, height h: Int, sigma: Double) -> [Double] {
        var out = img
        for y in 0..<h {
            let row = StackMath.smooth(Array(img[(y * w)..<((y + 1) * w)]), sigma)
            for x in 0..<w { out[y * w + x] = row[x] }
        }
        var col = [Double](repeating: 0, count: h)
        for x in 0..<w {
            for y in 0..<h { col[y] = out[y * w + x] }
            let sm = StackMath.smooth(col, sigma)
            for y in 0..<h { out[y * w + x] = sm[y] }
        }
        return out
    }

    /// Directions (radians, 0..pi) across the strongest families of parallel edges, with their
    /// share of the capped gradient energy (x 180): a histogram of local gradient directions,
    /// each pixel's weight capped so a few very strong edges (a strap, the stack outline)
    /// cannot outvote many moderate sheet edges.
    static func orientationPeaks(_ sub: [Double], width w: Int, height h: Int, count k: Int = 3) -> [(angle: Double, strength: Double)] {
        guard w >= 3, h >= 3 else { return [(0, 1), (.pi / 2, 1)] }
        let g = blur(sub, width: w, height: h, sigma: 1.0)
        var mags: [Double] = []
        var phis: [Double] = []
        mags.reserveCapacity((w - 2) * (h - 2))
        phis.reserveCapacity((w - 2) * (h - 2))
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let gx = (g[(y - 1) * w + x + 1] + 2 * g[y * w + x + 1] + g[(y + 1) * w + x + 1])
                    - (g[(y - 1) * w + x - 1] + 2 * g[y * w + x - 1] + g[(y + 1) * w + x - 1])
                let gy = (g[(y + 1) * w + x - 1] + 2 * g[(y + 1) * w + x] + g[(y + 1) * w + x + 1])
                    - (g[(y - 1) * w + x - 1] + 2 * g[(y - 1) * w + x] + g[(y - 1) * w + x + 1])
                mags.append(gx * gx + gy * gy)
                var phi = atan2(gy, gx).truncatingRemainder(dividingBy: .pi)
                if phi < 0 { phi += .pi }
                phis.append(phi)
            }
        }
        let cap = StackMath.percentile(mags, 90) + 1e-12
        var hist = [Double](repeating: 0, count: 180)
        for i in 0..<mags.count {
            let bin = ((Int((phis[i] * 180 / .pi).rounded(.down)) % 180) + 180) % 180
            hist[bin] += min(mags[i], cap)
        }
        let kern = [1.0, 2, 3, 2, 1].map { $0 / 9 }
        var hs = [Double](repeating: 0, count: 180)
        for i in 0..<180 {
            for j in 0..<5 { hs[i] += kern[j] * hist[(i + j - 2 + 180) % 180] }
        }
        var peaks: [Int] = []
        for i in 0..<180 where hs[i] >= hs[(i + 179) % 180] && hs[i] > hs[(i + 1) % 180] { peaks.append(i) }
        guard !peaks.isEmpty else { return [(0, 1), (.pi / 2, 1)] }
        let total = hs.reduce(0, +) + 1e-12
        let ranked = StackMath.stableSortedDescending(peaks) { hs[$0] }
        return ranked.prefix(k).map { ((Double($0) + 0.5) * .pi / 180, hs[$0] / total * 180) }
    }

    /// How much of the image is straight lines across direction theta: the sum over projection
    /// bins of (pixels on the line) x (step to the next line)^2. Averaging along true lines keeps
    /// their contrast; at any other angle they smear out.
    static func lineEnergy(_ sub: [Double], width w: Int, height h: Int, theta: Double) -> Double {
        let c = cos(theta), s = sin(theta)
        let hw = Double(w) / 2, hh = Double(h) / 2
        var minP = Double.infinity
        for (x, y) in [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)] {
            minP = min(minP, (Double(x) - hw) * c + (Double(y) - hh) * s)
        }
        var maxP = -Double.infinity
        for (x, y) in [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)] {
            maxP = max(maxP, (Double(x) - hw) * c + (Double(y) - hh) * s)
        }
        let bins = Int((maxP - minP).rounded(.down)) + 3
        var cnt = [Double](repeating: 0, count: bins)
        var tot = [Double](repeating: 0, count: bins)
        for y in 0..<h {
            let base = (Double(y) - hh) * s - minP
            for x in 0..<w {
                let p = max(0, (Double(x) - hw) * c + base)
                let b0 = Int(p)
                let f = p - Double(b0)
                let v = sub[y * w + x]
                cnt[b0] += 1 - f
                tot[b0] += (1 - f) * v
                cnt[b0 + 1] += f
                tot[b0 + 1] += f * v
            }
        }
        let limit = max(8.0, 0.25 * (cnt.max() ?? 0))
        var e = 0.0
        for i in 0..<(bins - 1) where cnt[i] >= limit && cnt[i + 1] >= limit {
            let d = tot[i + 1] / cnt[i + 1] - tot[i] / cnt[i]
            e += min(cnt[i], cnt[i + 1]) * d * d
        }
        return e
    }

    /// Mean of every step x step block (NaN aware). Taking every step-th pixel instead would
    /// drop thin sheet seams that fall between the samples.
    static func decimate(_ img: FloatImage, x0: Int, y0: Int, width w: Int, height h: Int, step: Int) -> (pixels: [Double], width: Int, height: Int) {
        let w2 = max(0, w / step), h2 = max(0, h / step)
        var out = [Double](repeating: .nan, count: w2 * h2)
        for j in 0..<h2 {
            for i in 0..<w2 {
                var s = 0.0, n = 0.0
                for dy in 0..<step {
                    for dx in 0..<step {
                        let v = img[x0 + i * step + dx, y0 + j * step + dy]
                        if v.isFinite { s += Double(v); n += 1 }
                    }
                }
                if n > 0 { out[j * w2 + i] = s / n }
            }
        }
        return (out, w2, h2)
    }

    /// The part of the ROI the direction search looks at, with the pitch range in its pixels:
    /// a central crop at full resolution (glass seams are a pixel or two wide and vanish when
    /// the image is shrunk), shrunk by block means only when the sheets are thick enough to
    /// keep at least five pixels each.
    static func edgeSearchImage(_ gray: FloatImage, roi: StackRect, lagPx: ClosedRange<Double>?) -> (pixels: [Double], width: Int, height: Int, lo: Double, hi: Double) {
        let x0 = max(0, StackMath.pyRound(roi.x0)), y0 = max(0, StackMath.pyRound(roi.y0))
        let x1 = min(gray.width, StackMath.pyRound(roi.x1)), y1 = min(gray.height, StackMath.pyRound(roi.y1))
        let lo = lagPx.map { max(2.0, $0.lowerBound) } ?? 2.0
        let hi = lagPx.map { max(4.0, $0.upperBound) } ?? 80.0
        let step = max(1, Int((lo / 5).rounded(.down)))
        let side = Int(edgeSearchPx) * step
        let w = max(0, min(x1 - x0, side)), h = max(0, min(y1 - y0, side))
        let xa = StackMath.pyRound(Double(x0 + x1) / 2 - Double(w) / 2)
        let ya = StackMath.pyRound(Double(y0 + y1) / 2 - Double(h) / 2)
        var d = decimate(gray, x0: xa, y0: ya, width: w, height: h, step: step)
        var sum = 0.0, n = 0.0
        for v in d.pixels where v.isFinite { sum += v; n += 1 }
        let fill = n > 0 ? sum / n : 0
        for i in 0..<d.pixels.count where !d.pixels[i].isFinite { d.pixels[i] = fill }
        return (d.pixels, d.width, d.height, lo / Double(step), hi / Double(step))
    }

    /// Direction (dx, dy) of the sheet edges inside the ROI and a 0..1 periodicity score. The
    /// strongest family of parallel edges in a capped histogram of gradient directions picks the
    /// rough direction; the exact angle is where the edges, averaged along it, stay sharpest.
    /// `lagPx` is the expected pitch range in full-resolution pixels, when known.
    static func edgeDirection(_ gray: FloatImage, roi: StackRect, lagPx: ClosedRange<Double>? = nil) -> (direction: SIMD2<Double>, score: Double) {
        let img = edgeSearchImage(gray, roi: roi, lagPx: lagPx)
        let w = img.width, h = img.height, sub = img.pixels
        guard w >= 8, h >= 8 else { return (SIMD2(1, 0), 0) }
        let lo = img.lo, hi = img.hi

        func periodicity(_ theta: Double) -> Double {
            let prof = projectionProfile(sub, width: w, height: h, theta: theta)
            guard prof.count >= 16 else { return 0 }
            let e = StackMath.evidence(prof, sigma: StackAnalyzer.Tuning.valleySigma, edgeWeight: StackAnalyzer.Tuning.edgeWeight)
            let top = min(hi, Double(e.count) / 3)
            guard top > lo else { return 0 }
            let acf = StackMath.autocorr(e, maxLag: Int(top.rounded(.up)) + 2)
            let cands = StackMath.pitchCandidates(acf, lagLo: lo, lagHi: top, n: e.count)
            return max(0, cands.first?.score ?? 0)
        }

        // Angular step: the lines must stay within a third of a pitch across the whole crop.
        let fine = min(edgeFineStepDeg * .pi / 180, 0.3 * lo / Double(max(w, h)))
        let half = edgeRefineDeg * .pi / 180
        let c = orientationPeaks(sub, width: w, height: h, count: 1)[0].angle
        var best = c, bestEnergy = -1.0
        var k = 0
        while true {
            let t = c - half + Double(k) * fine
            if t > c + half + 1e-12 { break }
            let en = lineEnergy(sub, width: w, height: h, theta: t)
            if en > bestEnergy { bestEnergy = en; best = t }
            k += 1
        }
        return (SIMD2(-sin(best), cos(best)), periodicity(best))
    }

    // MARK: - Rectification

    static func rectify(gray: FloatImage, cb: FloatImage?, cr: FloatImage?, intrinsics K: CameraIntrinsics,
                        plane: StackPlane, roi: StackRect, edgeDirection e: SIMD2<Double>) -> RectifiedFace {
        let c = roi.center
        let X0 = plane.intersect(K.ray(c.x, c.y))
        let X1 = plane.intersect(K.ray(c.x + 40 * e.x, c.y + 40 * e.y))
        let u = simd_normalize(X1 - X0)
        var v = simd_normalize(simd_cross(plane.normal, u))
        let probe = K.project(X0 + 0.01 * v)
        if abs(e.x) >= abs(e.y) {
            if probe.y < c.y { v = -v }
        } else if probe.x < c.x {
            v = -v
        }
        var uMin = Double.infinity, uMax = -Double.infinity, vMin = Double.infinity, vMax = -Double.infinity
        for (px, py) in [(roi.x0, roi.y0), (roi.x1, roi.y0), (roi.x0, roi.y1), (roi.x1, roi.y1)] {
            let X = plane.intersect(K.ray(px, py))
            let du = simd_dot(X - X0, u) * 1000, dv = simd_dot(X - X0, v) * 1000
            uMin = min(uMin, du); uMax = max(uMax, du)
            vMin = min(vMin, dv); vMax = max(vMax, dv)
        }
        let dist = simd_length(X0)
        let native = dist / K.fx * 1000
        var sY = native / oversample
        var sX = native * 2
        var rows = Int((vMax - vMin) / sY)
        var cols = Int((uMax - uMin) / sX)
        if rows > maxRows { sY *= Double(rows) / Double(maxRows); rows = maxRows }
        if cols > maxCols { sX *= Double(cols) / Double(maxCols); cols = maxCols }
        rows = max(rows, 1)
        cols = max(cols, 1)
        var face = FloatImage(width: cols, height: rows)
        var cbOut = cb.map { _ in FloatImage(width: cols, height: rows) }
        var crOut = cr.map { _ in FloatImage(width: cols, height: rows) }
        for r in 0..<rows {
            let vs = (vMin + (Double(r) + 0.5) * sY) / 1000
            let rowBase = X0 + vs * v
            for col in 0..<cols {
                let us = (uMin + (Double(col) + 0.5) * sX) / 1000
                let P = rowBase + us * u
                let px = P.x / P.z * K.fx + K.cx - 0.5
                let py = P.y / P.z * K.fy + K.cy - 0.5
                face[col, r] = gray.sample(px, py)
                if let cb { cbOut?[col, r] = cb.sample(px, py) }
                if let cr { crOut?[col, r] = cr.sample(px, py) }
            }
        }
        let tilt = acos(min(1, abs(simd_dot(plane.normal, -X0 / dist)))) * 180 / .pi
        let origin = X0 + (uMin / 1000) * u + (vMin / 1000) * v
        return RectifiedFace(face: face, cb: cbOut, cr: crOut, sY: sY, sX: sX, origin: origin, u: u, v: v,
                             distanceM: dist, tiltDeg: tilt, intrinsics: K)
    }

    // MARK: - On-face mask

    /// Rows of the rectified face that lie on the stack face according to the LiDAR depth. A wall
    /// behind the stack, the floor in front of it or an empty shelf above it is off the plane. The
    /// depth is coarse (about 5 mm per depth pixel at 1 m, smeared at edges), so the mask is
    /// widened by `dilateMM` and only rules rows out. Nil when the depth is unusable here.
    static func onFaceRows(_ rect: RectifiedFace, depth: DepthImage, intrinsics Kd: CameraIntrinsics,
                           plane: StackPlane, dilateMM: Double = 15) -> [Bool]? {
        guard plane.fromDepth, plane.inliers >= 0.3 else { return nil }
        let rows = rect.face.height, cols = rect.face.width
        guard rows > 0, cols > 0 else { return nil }
        let cs = (0..<7).map { (0.1 + 0.8 * Double($0) / 6) * Double(cols) }
        var ok = [Bool](repeating: false, count: rows)
        for r in 0..<rows {
            let vs = (Double(r) + 0.5) * rect.sY / 1000
            var good = 0, inside = 0
            for c in cs {
                let P = rect.origin + vs * rect.v + ((c + 0.5) * rect.sX / 1000) * rect.u
                let ud = P.x / P.z * Kd.fx + Kd.cx, vd = P.y / P.z * Kd.fy + Kd.cy
                let iu = Int(ud.rounded(.down)), iv = Int(vd.rounded(.down))
                guard iu >= 0, iu < depth.width, iv >= 0, iv < depth.height else { continue }
                inside += 1
                let zd = Double(depth.depth[iv * depth.width + iu])
                let tol = max(0.008, 0.015 * P.z)
                if zd.isFinite, zd > 0, abs(zd - P.z) < tol { good += 1 }
            }
            ok[r] = inside > 0 && good * 2 >= inside
        }
        guard Double(ok.filter { $0 }.count) / Double(rows) >= 0.2 else { return nil }
        let d = StackMath.pyRound(dilateMM / rect.sY)
        guard d > 0 else { return ok }
        var out = [Bool](repeating: false, count: rows)
        for i in 0..<rows where ok[i] {
            for j in max(0, i - d)...min(rows - 1, i + d) { out[j] = true }
        }
        return out
    }

    // MARK: - Whole photo

    struct ShotInput {
        var gray: FloatImage
        var cb: FloatImage?
        var cr: FloatImage?
        var intrinsics: CameraIntrinsics
        var depth: DepthImage?
        var depthIntrinsics: CameraIntrinsics?
        var roi: StackRect
        var material: StockMaterial
        var knownThickness: Double?
        var catalog: [Double]?
    }

    struct ShotResult {
        var count: StackCount
        var rect: RectifiedFace
        var plane: StackPlane
        var edgeScore: Double
        var onFace: [Bool]?
    }

    /// A pixel rectangle of one image grid in another grid of the same camera (for example a
    /// cropped photo and its full-frame depth map).
    static func mapRect(_ r: StackRect, from K: CameraIntrinsics, to Kd: CameraIntrinsics) -> StackRect {
        let a = Kd.project(K.ray(r.x0, r.y0)), b = Kd.project(K.ray(r.x1, r.y1))
        return StackRect(x0: min(a.x, b.x), y0: min(a.y, b.y), x1: max(a.x, b.x), y1: max(a.y, b.y))
    }

    static func analyzeShot(_ s: ShotInput) -> ShotResult {
        let K = s.intrinsics
        var plane = StackPlane.frontal(at: 1.0)
        if let depth = s.depth, let Kd = s.depthIntrinsics {
            plane = planeFromDepth(depth, intrinsics: Kd, roi: mapRect(s.roi, from: K, to: Kd))
        }
        let c = s.roi.center
        var dist = simd_length(plane.intersect(K.ray(c.x, c.y)))
        if !dist.isFinite || dist <= 0 { dist = 1.0 }
        let native = dist / K.fx * 1000
        let range: ClosedRange<Double>
        if let t = s.knownThickness {
            range = (0.8 * t)...(1.1 * t)
        } else {
            range = s.material.thicknessRange
        }
        let lo = 0.8 * range.lowerBound / native, hi = 1.25 * range.upperBound / native
        let edge = edgeDirection(s.gray, roi: s.roi, lagPx: lo...max(lo, hi))
        let rect = rectify(gray: s.gray, cb: s.cb, cr: s.cr, intrinsics: K, plane: plane, roi: s.roi, edgeDirection: edge.direction)
        var onFace: [Bool]?
        if let depth = s.depth, let Kd = s.depthIntrinsics {
            onFace = onFaceRows(rect, depth: depth, intrinsics: Kd, plane: plane)
        }
        var count = StackAnalyzer.analyze(StackAnalyzer.Input(face: rect.face, cb: rect.cb, cr: rect.cr, sY: rect.sY, sX: rect.sX,
                                                              material: s.material, knownThickness: s.knownThickness,
                                                              catalog: s.catalog, onFace: onFace))
        if !plane.fromDepth {
            count.reasons.append(StockCopy.noDepth)
        } else if onFace == nil {
            count.reasons.append(StockCopy.depthIgnored)
        }
        return ShotResult(count: count, rect: rect, plane: plane, edgeScore: edge.score, onFace: onFace)
    }
}
