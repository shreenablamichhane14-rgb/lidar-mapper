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
    var inliers: Double            // share of the usable points on the plane, each weighed by its detail
    var rmsMM: Double
    var fromDepth: Bool
    /// Middle of the points on the plane, in depth pixels. Nil when the plane is not from depth.
    var focus: SIMD2<Double>? = nil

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

/// The stack plane's own axes and the guide box on it.
struct FaceFrame {
    var X0: SIMD3<Double>          // the box centre on the plane (camera frame, metres)
    var u: SIMD3<Double>           // unit vector along the sheet edges
    var v: SIMD3<Double>           // unit vector along the stacking axis
    var uMin: Double               // the guide box on the plane, mm from X0: along the edges
    var uMax: Double
    var vMin: Double               // and along the stacking axis
    var vMax: Double
    var distanceM: Double
    var nativeMM: Double           // size of a photo pixel on the plane at the box centre
}

/// Where the LiDAR found the stack along the stacking axis, in mm from the box centre on the plane.
struct StackSpan: Codable, Equatable {
    var v0: Double                 // where the stack starts and ends
    var v1: Double
    var far0: Double               // the same with sheets that sit back up to behindFarM taken in:
    var far1: Double               // the stack's ragged ends lie between the two
    var closedStart: Bool          // the LiDAR sees this end of the stack: the face plane stops there
    var closedEnd: Bool
    var cutStart: Bool             // not seen, because the picture ends there
    var cutEnd: Bool

    /// An end the LiDAR does not see was taken from the box.
    var beyondBox: Bool { !(closedStart && closedEnd) }
    var heightLo: Double { v1 - v0 }
    var heightHi: Double { far1 - far0 }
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
    /// Longest row grid the stack finder walks. Not in the Python reference: a plane that lies
    /// almost along a line of sight puts the guide box kilometres long on it, and no stack is there.
    static let maxStackRows = 200_000

    /// Tunables of the plane fit and the stack finder, the same values as the Python reference.
    enum Tuning {
        // A real stack is not a plane: hand-stacked sheets stick out or sit back by centimetres,
        // and the wall behind a stack is usually metres away.
        static let detailFloor = 0.02      // plane vote of a depth point with no fine detail on it (a plain wall)
        static let detailCapPct = 97.0     // detail above this percentile counts no more (a strap, a label)
        static let detailReach = 0.02      // a depth point shares the detail found within this share of the box side
        static let frontM = 0.15           // a sheet may stand this far proud of the stack face
        static let behindM = 0.03          // ... or sit back this far (or the depth tolerance, if that is more)
        static let behindFarM = 0.06       // the widest a sheet may sit back: rows up to here may still be counted
        // The guide box only points at the stack. Along the stacking axis the LiDAR finds where
        // the stack starts and ends, up to stackReach box heights beyond the box.
        static let stackReach = 1.0
        static let stackStepMM = 2.0       // row spacing of the search for the stack's ends
        static let stackJoinMM = 30.0      // rows off the stack no longer than this do not end it (a LiDAR hole)
        static let stackMarginMM = 40.0    // background kept beyond each end of the stack found
        static let stackMinMM = 15.0       // shorter than this is no stack
        static let stackInside = 0.5       // the stack found is taken whole when at least this share of it lies in the box
        static let planeMaxTiltDeg = 60.0  // a face seen flatter than this cannot be counted: a floor, a shelf or the top of the pile is not taken for it
        static let tiltWarnDeg = 40.0      // beyond this the sheet edges are seen from the side: say so, and never high
        static let photoFocalPx = 2800.0   // focal length of the 12 MP wide camera in photo pixels (2810 and 2813 on two phones)
        static let goodSheetPx = 6.0       // a sheet should cover this many photo pixels: under four the count falls apart
        static let stackRaggedMM = 60.0    // a ragged end reaches at most this far past the rows that are surely stack
        static let endSeenMM = 10.0        // this much past an end must be in the picture, and off the plane, for the end to be seen
        static let airMax = 0.07           // sheets lying on each other leave up to this much air (share of the height)
        static let heightSlack = 1         // the count may leave the range the height gives by this many sheets
    }

    // MARK: - Plane

    /// The guide box in whole depth pixels, kept inside the depth map: columns x0 up to x1 and
    /// rows y0 up to y1, the upper ends not included.
    /// The farthest a photo should be taken from for sheets of this thickness, in metres: each
    /// sheet should cover `goodSheetPx` photo pixels. 3 mm sheets: 1.4 m; 4 mm: 1.9 m.
    static func maxPhotoDistance(thicknessMM: Double) -> Double {
        thicknessMM / 1000 * Tuning.photoFocalPx / Tuning.goodSheetPx
    }

    static func depthBox(_ depth: DepthImage, roi: StackRect) -> (x0: Int, y0: Int, x1: Int, y1: Int) {
        let x0 = max(0, StackMath.pyRound(roi.x0)), y0 = max(0, StackMath.pyRound(roi.y0))
        let x1 = min(depth.width, StackMath.pyRound(roi.x1)), y1 = min(depth.height, StackMath.pyRound(roi.y1))
        return (x0, y0, x1, y1)
    }

    /// Largest value within `r` cells along both axes. `a` holds `h` rows of `w` values.
    static func boxMax(_ a: [Double], width w: Int, height h: Int, radius r: Int) -> [Double] {
        guard r > 0, w > 0, h > 0, a.count == w * h else { return a }
        var out = a
        var src = a
        for k in 1...r {
            if k >= h { break }
            for y in 0..<(h - k) {
                let lo = y * w, hi = (y + k) * w
                for x in 0..<w {
                    out[lo + x] = max(out[lo + x], src[hi + x])
                    out[hi + x] = max(out[hi + x], src[lo + x])
                }
            }
        }
        src = out
        for k in 1...r {
            if k >= w { break }
            for y in 0..<h {
                let row = y * w
                for x in 0..<(w - k) {
                    out[row + x] = max(out[row + x], src[row + x + k])
                    out[row + x + k] = max(out[row + x + k], src[row + x])
                }
            }
        }
        return out
    }

    /// A photo pixel as a number. A missing value counts as 0 (np.nan_to_num).
    @inline(__always)
    static func pixelValue(_ v: Float) -> Double { v.isFinite ? Double(v) : 0 }

    /// One weight (detailFloor to 1 + detailFloor) per depth pixel of the box, row by row: how
    /// much fine detail of the photo lies on or near it. Sheet edges are fine detail; a plain
    /// wall or floor is not. The plane is fitted where the detail is, so a stack that fills a
    /// third of the guide box still wins against the wall that fills the rest. Nil when the box
    /// or the photo under it is too small, or the photo shows no detail at all.
    static func detailWeights(_ gray: FloatImage, intrinsics K: CameraIntrinsics, depthIntrinsics Kd: CameraIntrinsics,
                              box: (x0: Int, y0: Int, x1: Int, y1: Int)) -> [Double]? {
        let bw = box.x1 - box.x0, bh = box.y1 - box.y0
        guard bw >= 2, bh >= 2 else { return nil }
        let w = gray.width, h = gray.height
        // The photo pixel at every edge between two depth pixels of the box.
        var xe = [Int](repeating: 0, count: bw + 1)
        for i in 0...bw {
            let p = (K.fx * (Double(box.x0 + i) - Kd.cx) / Kd.fx + K.cx).rounded(.toNearestOrEven)
            guard p.isFinite else { return nil }
            xe[i] = Int(max(0, min(Double(w - 1), p)))
        }
        var ye = [Int](repeating: 0, count: bh + 1)
        for j in 0...bh {
            let p = (K.fy * (Double(box.y0 + j) - Kd.cy) / Kd.fy + K.cy).rounded(.toNearestOrEven)
            guard p.isFinite else { return nil }
            ye[j] = Int(max(0, min(Double(h - 1), p)))
        }
        guard xe[bw] - xe[0] >= 2, ye[bh] - ye[0] >= 2, gray.pixels.count == w * h else { return nil }
        // Mean step to the next pixel to the right plus the next one below, over the photo
        // pixels of each depth pixel. The cells are walked one by one: the photo is far too
        // large for a gradient image of its own. Every index stays inside the photo, because
        // the edges were clamped to it and a cell ends before its upper edge.
        var e = [Double](repeating: 0, count: bw * bh)
        gray.pixels.withUnsafeBufferPointer { px in
            for j in 0..<bh {
                let ya = ye[j], yb = ye[j + 1]
                if yb <= ya { continue }
                for y in ya..<yb {
                    let row = y * w
                    for i in 0..<bw {
                        let xa = xe[i], xb = xe[i + 1]
                        if xb <= xa { continue }
                        var sum = 0.0
                        for x in xa..<xb {
                            let here = pixelValue(px[row + x])
                            sum += abs(pixelValue(px[row + x + 1]) - here) + abs(pixelValue(px[row + w + x]) - here)
                        }
                        e[j * bw + i] += sum
                    }
                }
                for i in 0..<bw {
                    let area = (yb - ya) * (xe[i + 1] - xe[i])
                    if area > 0 { e[j * bw + i] /= Double(area) }
                }
            }
        }
        e = boxMax(e, width: bw, height: bh, radius: max(1, StackMath.pyRound(Tuning.detailReach * Double(min(bw, bh)))))
        let cap = StackMath.percentile(e, Tuning.detailCapPct)
        guard cap > 1e-9 else { return nil }
        return e.map { min($0, cap) / cap + Tuning.detailFloor }
    }

    /// np.searchsorted on an ascending array: the first index whose value is not below `v`, or
    /// with `right` the first index whose value is above `v`. `a.count` when there is none.
    static func searchSorted(_ a: [Double], _ v: Double, right: Bool = false) -> Int {
        var lo = 0, hi = a.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let before = right ? (a[mid] <= v) : (a[mid] < v)
            if before { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    /// RANSAC plane through the LiDAR points inside the ROI (depth pixels), refined by PCA.
    /// `weights` (one per depth pixel of the box, row by row, from detailWeights) decide which
    /// points are drawn and how much each one on the plane counts. Without them, or when their
    /// number does not fit the box, every point counts the same.
    static func planeFromDepth(_ depth: DepthImage, intrinsics K: CameraIntrinsics, roi: StackRect,
                               iterations: Int = 300, seed: UInt64 = 7, weights: [Double]? = nil,
                               maxTiltDeg: Double? = nil) -> StackPlane {
        let box = depthBox(depth, roi: roi)
        let x0 = box.x0, y0 = box.y0, x1 = box.x1, y1 = box.y1
        var boxWeights: [Double] = []
        if let weights, x0 < x1, y0 < y1, weights.count == (x1 - x0) * (y1 - y0) { boxWeights = weights }
        let weighted = !boxWeights.isEmpty
        var pts: [SIMD3<Double>] = []
        var us: [Double] = []          // depth pixel of every point (its centre)
        var vs: [Double] = []
        var wts: [Double] = []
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
                    let pu = Double(u) + 0.5, pv = Double(v) + 0.5
                    pts.append(SIMD3((pu - K.cx) / K.fx * z, (pv - K.cy) / K.fy * z, z))
                    us.append(pu)
                    vs.append(pv)
                    wts.append(weighted ? boxWeights[(v - y0) * (x1 - x0) + (u - x0)] : 1.0)
                }
            }
        }
        guard pts.count >= 30 else { return .frontal(at: all.isEmpty ? 1.0 : StackMath.median(all)) }
        let count = pts.count
        // The weighted median depth sets the tolerance: the points in depth order (equal depths
        // in their own order), the first one at which the running weight reaches half of it all.
        let zs = pts.map(\.z)
        let zmed: Double
        if weighted {
            let order = (0..<count).sorted { a, b in
                if zs[a] != zs[b] { return zs[a] < zs[b] }
                return a < b
            }
            var cz = [Double](repeating: 0, count: count)
            var reached = 0.0
            for (rank, p) in order.enumerated() {
                reached += wts[p]
                cz[rank] = reached
            }
            zmed = zs[order[min(count - 1, searchSorted(cz, 0.5 * cz[count - 1]))]]
        } else {
            // Every weight is 1, so the running weight is the place in depth order and the same
            // point is the lower median: a plain sort finds it (the close-up sweep calls this
            // on live frames, without weights).
            zmed = zs.sorted()[(count + 1) / 2 - 1]
        }
        let tol = max(0.006, 0.012 * zmed)
        // Points are drawn in proportion to their weights.
        var cdf = [Double](repeating: 0, count: count)
        var running = 0.0
        for p in 0..<count {
            running += wts[p]
            cdf[p] = running
        }
        let total = cdf[count - 1]
        // The person points the phone at the sheet edges. A plane seen almost edge-on (the floor
        // in front of a low pile, a shelf, the top of the pile) is not that face: on such a plane
        // the box would cover metres. With maxTiltDeg, such a plane is not taken.
        let ray = simd_normalize(SIMD3<Double>((Double(x0 + x1) / 2 - K.cx) / K.fx, (Double(y0 + y1) / 2 - K.cy) / K.fy, 1.0))
        let cosMax: Double = maxTiltDeg.map { cos($0 * .pi / 180) } ?? -1.0
        var rng = StackRandom(seed: seed)
        var bestN = SIMD3<Double>(0, 0, -1), bestD = zmed, bestIn = -1.0
        var found = false
        for _ in 0..<iterations {
            let r0 = rng.uniform()
            let r1 = rng.uniform()
            let r2 = rng.uniform()
            let i = min(count - 1, searchSorted(cdf, r0 * total, right: true))
            let j = min(count - 1, searchSorted(cdf, r1 * total, right: true))
            let k = min(count - 1, searchSorted(cdf, r2 * total, right: true))
            if i == j || j == k || i == k { continue }
            var n = simd_cross(pts[j] - pts[i], pts[k] - pts[i])
            let ln = simd_length(n)
            if ln < 1e-9 { continue }
            n /= ln
            if abs(simd_dot(n, ray)) < cosMax { continue }
            let d = -simd_dot(n, pts[i])
            var inl = 0.0
            for p in 0..<count where abs(simd_dot(n, pts[p]) + d) < tol { inl += wts[p] }
            if inl > bestIn { bestN = n; bestD = d; bestIn = inl; found = true }
        }
        guard found else { return .frontal(at: zmed) }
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
        // The points on the plane: their spread, their share of the weight and their middle.
        var on = 0
        var ss = 0.0, sw = 0.0, su = 0.0, sv = 0.0
        for p in 0..<count {
            let e = simd_dot(bestN, pts[p]) + bestD
            guard abs(e) < tol else { continue }
            on += 1
            ss += e * e
            sw += wts[p]
            su += us[p] * wts[p]
            sv += vs[p] * wts[p]
        }
        guard on > 0 else { return .frontal(at: zmed) }
        let rms = (ss / Double(on)).squareRoot() * 1000
        return StackPlane(normal: bestN, d: bestD, inliers: sw / total, rmsMM: rms, fromDepth: true,
                          focus: SIMD2<Double>(su / sw, sv / sw))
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
    /// a crop at full resolution (glass seams are a pixel or two wide and vanish when the image
    /// is shrunk), shrunk by block means only when the sheets are thick enough to keep at least
    /// five pixels each. The crop sits on `center` (the middle of the stack face found by the
    /// LiDAR, in photo pixels) when given, else on the middle of the ROI, and stays inside the ROI.
    static func edgeSearchImage(_ gray: FloatImage, roi: StackRect, lagPx: ClosedRange<Double>?,
                                center: SIMD2<Double>? = nil) -> (pixels: [Double], width: Int, height: Int, lo: Double, hi: Double) {
        let x0 = max(0, StackMath.pyRound(roi.x0)), y0 = max(0, StackMath.pyRound(roi.y0))
        let x1 = min(gray.width, StackMath.pyRound(roi.x1)), y1 = min(gray.height, StackMath.pyRound(roi.y1))
        let lo = lagPx.map { max(2.0, $0.lowerBound) } ?? 2.0
        let hi = lagPx.map { max(4.0, $0.upperBound) } ?? 80.0
        let step = max(1, Int((lo / 5).rounded(.down)))
        let side = Int(edgeSearchPx) * step
        let w = max(0, min(x1 - x0, side)), h = max(0, min(y1 - y0, side))
        var cx = Double(x0 + x1) / 2, cy = Double(y0 + y1) / 2
        if let c = center, c.x.isFinite, c.y.isFinite {
            cx = c.x
            cy = c.y
        }
        let xa = min(max(StackMath.pyRound(cx - Double(w) / 2), x0), x1 - w)
        let ya = min(max(StackMath.pyRound(cy - Double(h) / 2), y0), y1 - h)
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
    /// `lagPx` is the expected pitch range in full-resolution pixels, when known. `center` is
    /// where the search looks inside the ROI (see edgeSearchImage).
    static func edgeDirection(_ gray: FloatImage, roi: StackRect, lagPx: ClosedRange<Double>? = nil,
                              center: SIMD2<Double>? = nil) -> (direction: SIMD2<Double>, score: Double) {
        let img = edgeSearchImage(gray, roi: roi, lagPx: lagPx, center: center)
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

    /// The axes of the stack plane (u along the sheet edges, v along the stacking axis) and the
    /// guide box on it.
    static func faceFrame(intrinsics K: CameraIntrinsics, plane: StackPlane, roi: StackRect,
                          edgeDirection e: SIMD2<Double>) -> FaceFrame {
        let c = roi.center
        let X0 = plane.intersect(K.ray(c.x, c.y))
        let X1 = plane.intersect(K.ray(c.x + 40 * e.x, c.y + 40 * e.y))
        let u = simd_normalize(X1 - X0)
        var v = simd_normalize(simd_cross(plane.normal, u))
        // Rows should run down the image for flat stacks and to the right for standing ones.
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
        return FaceFrame(X0: X0, u: u, v: v, uMin: uMin, uMax: uMax, vMin: vMin, vMax: vMax,
                         distanceM: dist, nativeMM: dist / K.fx * 1000)
    }

    /// Resample the photo onto the stack plane. The face covers the guide box, or along the
    /// stacking axis `vWindow` (mm from the box centre on the plane) when given.
    static func rectify(gray: FloatImage, cb: FloatImage?, cr: FloatImage?, intrinsics K: CameraIntrinsics,
                        plane: StackPlane, roi: StackRect, edgeDirection e: SIMD2<Double>,
                        vWindow: ClosedRange<Double>? = nil) -> RectifiedFace {
        let fr = faceFrame(intrinsics: K, plane: plane, roi: roi, edgeDirection: e)
        let X0 = fr.X0, u = fr.u, v = fr.v, dist = fr.distanceM
        var sY = fr.nativeMM / oversample
        var sX = fr.nativeMM * 2
        let uMin = fr.uMin, uMax = fr.uMax
        var vMin = fr.vMin, vMax = fr.vMax
        if let window = vWindow {
            vMin = window.lowerBound
            vMax = window.upperBound
        }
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

    // MARK: - Rows on the stack

    /// For a grid of rows on the stack plane (row r lies (r + 0.5) * sY mm along v from `origin`,
    /// the grid is `widthMM` wide along u): which rows the LiDAR puts on the stack, and how many
    /// of the seven probes of each row fall inside the depth map.
    ///
    /// A stack is not a plane. Sheets that sit back up to `behindM` count as on it. Sheets that
    /// stand proud of it (up to frontM) count too, but only as a run of rows with the stack plane
    /// or the far background on both sides: the floor in front of a stack is also nearer than
    /// its face, and it runs on toward the camera or to the edge of the picture.
    static func rowsOnStack(origin: SIMD3<Double>, u: SIMD3<Double>, v: SIMD3<Double>, sY: Double, widthMM: Double,
                            rows: Int, depth: DepthImage, intrinsics Kd: CameraIntrinsics,
                            behindM: Double = Tuning.behindM) -> (ok: [Bool], inside: [Int]) {
        guard rows > 0 else { return ([], []) }
        // Seven probes across the grid, np.linspace(0.1, 0.9, 7) of its width.
        let probeStep = (0.9 - 0.1) / 6
        var us = [Double](repeating: 0, count: 7)
        for i in 0..<7 { us[i] = (Double(i) * probeStep + 0.1) * widthMM / 1000 }
        us[6] = 0.9 * widthMM / 1000
        let W = depth.width, H = depth.height
        var ok = [Bool](repeating: false, count: rows)
        var isProud = [Bool](repeating: false, count: rows)
        var isNear = [Bool](repeating: false, count: rows)
        var nIn = [Int](repeating: 0, count: rows)
        for r in 0..<rows {
            let vs = (Double(r) + 0.5) * sY / 1000
            let rowBase = origin + vs * v
            var inside = 0, good = 0, goodOrProud = 0, goodProudOrNear = 0
            for pu in us {
                let P = rowBase + pu * u
                guard P.z > 0.05 else { continue }
                let ud = P.x / P.z * Kd.fx + Kd.cx, vd = P.y / P.z * Kd.fy + Kd.cy
                guard ud >= 0, ud < Double(W), vd >= 0, vd < Double(H) else { continue }
                inside += 1
                let zd = Double(depth.depth[Int(vd) * W + Int(ud)])
                guard zd.isFinite, zd > 0 else { continue }
                let tol = max(0.008, 0.015 * P.z)
                let off = zd - P.z                   // > 0: the surface lies behind the plane
                let onPlane = off > -tol && off < max(tol, behindM)
                let proud = off <= -tol && off > -Tuning.frontM
                let near = off <= -Tuning.frontM
                if onPlane { good += 1 }
                if onPlane || proud { goodOrProud += 1 }
                if onPlane || proud || near { goodProudOrNear += 1 }
            }
            nIn[r] = inside
            guard inside > 0 else { continue }
            ok[r] = good * 2 >= inside
            isProud[r] = !ok[r] && goodOrProud * 2 >= inside
            isNear[r] = !ok[r] && !isProud[r] && goodProudOrNear * 2 >= inside
        }
        var r = 0
        while r < rows {
            if !isProud[r] {
                r += 1
                continue
            }
            var e = r
            while e + 1 < rows && isProud[e + 1] { e += 1 }
            // the run joins the stack unless it meets the edge of the grid or rows nearer still
            if r > 0 && e < rows - 1 && !isNear[r - 1] && !isNear[e + 1] {
                for i in r...e { ok[i] = true }
            }
            r = e + 1
        }
        return (ok, nIn)
    }

    /// Runs of true flags as (first, last), runs no more than `join` apart joined.
    static func joinedRuns(_ flags: [Bool], join: Int) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        for (a, b) in StackMath.runs(flags) {
            if let last = out.last, a - last.1 - 1 <= join {
                out[out.count - 1].1 = b
            } else {
                out.append((a, b))
            }
        }
        return out
    }

    /// The joined run of true flags that shares the most rows with [r0, r1). Nil when none does.
    static func bestRun(_ flags: [Bool], join: Int, from r0: Double, to r1: Double) -> (Int, Int)? {
        var best: (Int, Int)? = nil
        var bestOverlap = 0.0
        for (a, b) in joinedRuns(flags, join: join) {
            let overlap = min(Double(b + 1), r1) - max(Double(a), r0)
            if overlap > bestOverlap {
                best = (a, b)
                bestOverlap = overlap
            }
        }
        return best
    }

    /// Where the stack starts and ends along the stacking axis, by the LiDAR. The guide box only
    /// says which stack is meant (both first real photos had the lowest sheets under the box):
    /// of the runs of rows on the stack plane, the one that shares the most rows with the box,
    /// searched up to stackReach box heights beyond the box.
    ///
    /// Each end is the LiDAR's only where the LiDAR sees it: the plane stops there, inside the
    /// search, and the rows just past it are in the picture as fully as the rows in the box (a
    /// row half out of the picture says nothing: the plane may run on). Where the plane runs on
    /// (a pallet or another stack flush with this one, a pile taller than the picture) nothing
    /// says where this stack stops, and that end is the box's. Both ends are the box's when less
    /// than stackInside of what is left lies in the box: the face belongs to something bigger.
    /// Nil when the LiDAR sees no stack in the box.
    ///
    /// A real end is ragged and the depth map rounds off a small step, so a seen end is a range:
    /// from the rows within behindM of the plane to those within behindFarM, no more than
    /// stackRaggedMM further out.
    static func findStack(_ fr: FaceFrame, depth: DepthImage, intrinsics Kd: CameraIntrinsics, plane: StackPlane) -> StackSpan? {
        guard plane.fromDepth, plane.inliers >= 0.3 else { return nil }
        let step = Tuning.stackStepMM
        let reach = Tuning.stackReach * (fr.vMax - fr.vMin)
        let lo = fr.vMin - reach
        let rowsExact = (fr.vMax - fr.vMin + 2 * reach) / step
        guard rowsExact.isFinite, rowsExact < Double(maxStackRows) else { return nil }
        let rows = Int(rowsExact)
        let width = fr.uMax - fr.uMin
        guard rows >= 8, width > 0 else { return nil }
        let origin = fr.X0 + (fr.uMin / 1000) * fr.u + (lo / 1000) * fr.v
        let tight = rowsOnStack(origin: origin, u: fr.u, v: fr.v, sY: step, widthMM: width, rows: rows,
                                depth: depth, intrinsics: Kd)
        let join = StackMath.pyRound(Tuning.stackJoinMM / step)
        let b0 = (fr.vMin - lo) / step, b1 = (fr.vMax - lo) / step
        guard let run = bestRun(tight.ok, join: join, from: b0, to: b1),
              Double(run.1 - run.0 + 1) * step >= Tuning.stackMinMM else { return nil }
        var a = run.0, b = run.1
        let boxA = Int(b0.rounded(.up)), boxB = Int(b1.rounded(.down)) - 1
        let nIn = tight.inside
        let onPlane = tight.ok
        // How many probes of a row lie in the picture, for the rows of the stack in the box.
        var nFull = 0
        let innerLo = max(a, boxA), innerHi = min(b, boxB)
        if innerLo <= innerHi {
            for r in innerLo...innerHi { nFull = max(nFull, nIn[r]) }
        } else {
            for r in a...b { nFull = max(nFull, nIn[r]) }
        }
        let k = max(1, StackMath.pyRound(Tuning.endSeenMM / step))
        // Rows r0 up to r1 (not included) are all in the picture and off the plane.
        func seenPast(_ r0: Int, _ r1: Int) -> Bool {
            if r0 < 0 || r1 > rows || r0 >= r1 { return false }
            for r in r0..<r1 {
                if nIn[r] < nFull || onPlane[r] { return false }
            }
            return true
        }
        // One of the rows r0 up to r1 (kept inside the grid) is less in the picture than the box rows.
        func partlyOut(_ r0: Int, _ r1: Int) -> Bool {
            let first = max(0, r0), end = min(rows, r1)
            if first >= end { return false }
            for r in first..<end {
                if nIn[r] < nFull { return true }
            }
            return false
        }
        var closedStart = seenPast(a - k, a)
        var closedEnd = seenPast(b + 1, b + 1 + k)
        let cutStart = !closedStart && partlyOut(a - k, a)
        let cutEnd = !closedEnd && partlyOut(b + 1, b + 1 + k)
        if !closedStart { a = max(a, boxA) }
        if !closedEnd { b = min(b, boxB) }
        let inBox = min(Double(b + 1), b1) - max(Double(a), b0)
        if b >= a && inBox < Tuning.stackInside * Double(b + 1 - a) {
            closedStart = false
            closedEnd = false
            a = max(a, boxA)
            b = min(b, boxB)
        }
        if Double(b - a + 1) * step < Tuning.stackMinMM { return nil }
        var fa = a, fb = b
        if closedStart || closedEnd {
            let wide = rowsOnStack(origin: origin, u: fr.u, v: fr.v, sY: step, widthMM: width, rows: rows,
                                   depth: depth, intrinsics: Kd, behindM: Tuning.behindFarM)
            let ragged = StackMath.pyRound(Tuning.stackRaggedMM / step)
            if let far = bestRun(wide.ok, join: join, from: Double(a), to: Double(b + 1)) {
                // The looser end counts only when it is an end too, and near the sure one.
                let f0 = far.0, f1 = far.1
                if closedStart, f0 < a, f0 >= a - ragged, f0 > 0, nIn[f0 - 1] >= nFull { fa = f0 }
                if closedEnd, f1 > b, f1 <= b + ragged, f1 < rows - 1, nIn[f1 + 1] >= nFull { fb = f1 }
            }
        }
        func mm(_ r: Int) -> Double { lo + Double(r) * step }
        return StackSpan(v0: mm(a), v1: mm(b + 1), far0: mm(fa), far1: mm(fb + 1),
                         closedStart: closedStart, closedEnd: closedEnd, cutStart: cutStart, cutEnd: cutEnd)
    }

    /// How many sheets of this thickness fit in a stack between `lo` and `hi` mm tall: from the
    /// lower height with airMax air between the sheets to the upper height with none.
    static func heightCount(lo: Double, hi: Double, thickness: Double) -> ClosedRange<Int> {
        // floor(x + 0.5) as a whole number; a value that is no number at all gives 0.
        func whole(_ x: Double) -> Int {
            let f = (x + 0.5).rounded(.down)
            return f.isFinite ? Int(max(-1e9, min(1e9, f))) : 0
        }
        let fewest = whole(lo / (thickness * (1 + Tuning.airMax)))
        let most = whole(hi / thickness)
        let first = max(fewest, 1)
        return first...max(most, fewest, 1)
    }

    // MARK: - On-face mask

    /// Rows of the rectified face that lie on the stack according to the LiDAR depth: a wall
    /// behind the stack, the floor in front of it or an empty shelf above it is off the plane. The
    /// depth is coarse (about 5 mm per depth pixel at 1 m, smeared at edges), so the mask is
    /// widened by `dilateMM` and only rules rows out; the slot model decides the exact ends. Nil
    /// when the depth is unusable here (glass and mirror faces can fool the LiDAR). See
    /// rowsOnStack for what counts as on the stack.
    static func onFaceRows(_ rect: RectifiedFace, depth: DepthImage, intrinsics Kd: CameraIntrinsics,
                           plane: StackPlane, dilateMM: Double = 15, behindM: Double = Tuning.behindFarM) -> [Bool]? {
        guard plane.fromDepth, plane.inliers >= 0.3 else { return nil }
        let rows = rect.face.height, cols = rect.face.width
        guard rows > 0, cols > 0 else { return nil }
        let ok = rowsOnStack(origin: rect.origin, u: rect.u, v: rect.v, sY: rect.sY, widthMM: Double(cols) * rect.sX,
                             rows: rows, depth: depth, intrinsics: Kd, behindM: behindM).ok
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
        var onFace: [Bool]?                    // rows on the stack, widened (never counted outside)
        var stackRows: [Bool]?                 // rows on the stack, as measured
        var span: StackSpan?                   // where the LiDAR found the stack along the stacking axis
        var heightSheets: ClosedRange<Int>?    // sheets of the thickness that fit in the LiDAR height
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
            let roiD = mapRect(s.roi, from: K, to: Kd)
            let detail = detailWeights(s.gray, intrinsics: K, depthIntrinsics: Kd, box: depthBox(depth, roi: roiD))
            plane = planeFromDepth(depth, intrinsics: Kd, roi: roiD, weights: detail, maxTiltDeg: Tuning.planeMaxTiltDeg)
        }
        // The middle of the stack face found by the LiDAR, in photo pixels.
        var focus: SIMD2<Double>?
        if let f = plane.focus, let Kd = s.depthIntrinsics {
            focus = SIMD2<Double>(K.fx * (f.x - Kd.cx) / Kd.fx + K.cx, K.fy * (f.y - Kd.cy) / Kd.fy + K.cy)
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
        let edge = edgeDirection(s.gray, roi: s.roi, lagPx: lo...max(lo, hi), center: focus)
        // The guide box says which stack; the LiDAR says where it starts and ends.
        var span: StackSpan?
        if let depth = s.depth, let Kd = s.depthIntrinsics {
            span = findStack(faceFrame(intrinsics: K, plane: plane, roi: s.roi, edgeDirection: edge.direction),
                             depth: depth, intrinsics: Kd, plane: plane)
        }
        // A seen end gets a margin, so the counter sees what the stack ends against. An end taken
        // from the box gets none: what lies past it on the same plane is not this stack.
        var window: ClosedRange<Double>?
        if let found = span {
            let windowLo = found.far0 - (found.closedStart ? Tuning.stackMarginMM : 0)
            let windowHi = found.far1 + (found.closedEnd ? Tuning.stackMarginMM : 0)
            if windowLo <= windowHi { window = windowLo...windowHi }
        }
        let rect = rectify(gray: s.gray, cb: s.cb, cr: s.cr, intrinsics: K, plane: plane, roi: s.roi,
                           edgeDirection: edge.direction, vWindow: window)
        var onFace: [Bool]?
        var core: [Bool]?
        if let depth = s.depth, let Kd = s.depthIntrinsics {
            onFace = onFaceRows(rect, depth: depth, intrinsics: Kd, plane: plane)
            if onFace != nil {
                core = onFaceRows(rect, depth: depth, intrinsics: Kd, plane: plane, dilateMM: 0, behindM: Tuning.behindM)
            }
        }
        var count = StackAnalyzer.analyze(StackAnalyzer.Input(face: rect.face, cb: rect.cb, cr: rect.cr, sY: rect.sY, sX: rect.sX,
                                                              material: s.material, knownThickness: s.knownThickness,
                                                              catalog: s.catalog, onFace: onFace, stackRows: core))
        if !plane.fromDepth {
            count.reasons.append(StockCopy.noDepth)
        } else if onFace == nil {
            count.reasons.append(StockCopy.depthIgnored)
        }
        if plane.fromDepth, rect.tiltDeg > Tuning.tiltWarnDeg {
            count.reasons.append(StockCopy.tiltedView(rect.tiltDeg))
            if count.confidence == .high { count.confidence = .medium }
        }
        var heightSheets: ClosedRange<Int>?
        if let found = span {
            if found.beyondBox {
                count.reasons.append(found.cutStart || found.cutEnd ? StockCopy.stackCut : StockCopy.beyondBox)
                // The LiDAR does not see where the stack stops, so the ends rest on the camera alone.
                if count.confidence == .high { count.confidence = .medium }
            } else {
                // The LiDAR height is a second count: it does not depend on seeing the edges.
                let thickness: Double? = s.knownThickness
                    ?? StackAnalyzer.snapThickness(count.thicknessMM, catalog: s.catalog ?? s.material.defaultCatalog)
                if let t = thickness, t > 0, count.count > 0 {
                    let fit = heightCount(lo: found.heightLo, hi: found.heightHi, thickness: t)
                    heightSheets = fit
                    if count.count < fit.lowerBound - Tuning.heightSlack || count.count > fit.upperBound + Tuning.heightSlack {
                        count.reasons.append(StockCopy.heightReason(lo: found.heightLo, hi: found.heightHi,
                                                                    fitLo: fit.lowerBound, fitHi: fit.upperBound,
                                                                    thickness: t, count: count.count))
                        if count.confidence == .high { count.confidence = .medium }
                    }
                }
            }
        }
        return ShotResult(count: count, rect: rect, plane: plane, edgeScore: edge.score, onFace: onFace,
                          stackRows: core, span: span, heightSheets: heightSheets)
    }
}
