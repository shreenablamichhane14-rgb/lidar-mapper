import Foundation

/// The sheet material decides the thickness range searched and the catalog thicknesses.
enum StockMaterial: String, Codable, CaseIterable, Identifiable {
    case plywood, glass, mirror, other
    var id: String { rawValue }

    /// Thinnest and thickest sheet searched (mm).
    var thicknessRange: ClosedRange<Double> {
        switch self {
        case .plywood: return 2.5...32
        case .glass: return 1.8...20
        case .mirror: return 1.8...10
        case .other: return 1.5...40
        }
    }

    /// The usual thicknesses sold (mm). The shop can edit its own list in Settings.
    var defaultCatalog: [Double] {
        switch self {
        case .plywood: return [3, 4, 6, 8, 9, 12, 15, 16, 18, 19, 25]
        case .glass: return [2, 3, 3.5, 4, 5, 6, 8, 10, 12, 15, 19]
        case .mirror: return [2, 3, 4, 5, 6, 8]
        case .other: return []
        }
    }
}

/// A grayscale (or one colour channel) image as floats, row major.
struct FloatImage {
    let width: Int
    let height: Int
    var pixels: [Float]

    init(width: Int, height: Int, pixels: [Float]) {
        precondition(pixels.count == width * height, "pixel count does not match the size")
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    init(width: Int, height: Int, fill: Float = 0) {
        self.width = width
        self.height = height
        pixels = [Float](repeating: fill, count: width * height)
    }

    @inline(__always)
    subscript(x: Int, y: Int) -> Float {
        get { pixels[y * width + x] }
        set { pixels[y * width + x] = newValue }
    }

    /// Bilinear sample; NaN outside the image.
    @inline(__always)
    func sample(_ x: Double, _ y: Double) -> Float {
        if !(x >= 0 && y >= 0 && x <= Double(width - 1) && y <= Double(height - 1)) { return .nan }
        let xc = min(x, Double(width) - 1.001), yc = min(y, Double(height) - 1.001)
        let x0 = Int(xc), y0 = Int(yc)
        let fx = Float(xc - Double(x0)), fy = Float(yc - Double(y0))
        let i = y0 * width + x0
        let a = pixels[i] * (1 - fx) + pixels[i + 1] * fx
        let b = pixels[i + width] * (1 - fx) + pixels[i + width + 1] * fx
        return a * (1 - fy) + b * fy
    }
}

/// One slot between two tracked boundaries.
struct StackSlot: Codable, Hashable {
    var start: Double          // face row of the boundary above
    var end: Double            // face row of the boundary below
    var similarity: Double     // correlation with the typical sheet
    var score: Double          // fused log-likelihood ratio, sheet vs not
    var onFace: Bool           // inside the stack face (LiDAR), when known
    var sheet: Bool            // counted as a sheet
}

enum StackConfidence: String, Codable {
    case high, medium, low, none
}

struct StackAlternative: Codable, Hashable {
    var thicknessMM: Double
    var count: Int
}

/// What the counter found in one rectified face.
struct StackCount: Codable {
    var count: Int
    var bundleCounts: [Int]
    var pitchPx: Double
    var thicknessMM: Double
    var snappedMM: Double?
    var confidence: StackConfidence
    var reasons: [String]
    var periodicity: Double
    var agreement: Double
    var heightMM: Double
    var slots: [StackSlot]
    var runs: [[Int]]                  // [first slot, last slot] of every counted bundle
    var alternatives: [StackAlternative]
    var sY: Double                     // mm per face row
    var sX: Double                     // mm per face column
    // Added with the LiDAR stack rows and the count along single lines. Optional with defaults,
    // so results saved by older builds still decode.
    var fromFace: Int? = nil           // sheets counted from the LiDAR face, not from their look
    var looksLikeMM: Double? = nil     // a catalog thickness the edges fit better than the chosen one
    var lineCounts: [Int]? = nil       // the count along each narrow line down the stack
    var byLines: Bool? = nil           // the lines overruled the count on the averaged edges
    var fusedCount: Int? = nil         // the count on the averaged edges, before the lines

    static func empty(reason: String, sY: Double, sX: Double, pitchPx: Double = 0) -> StackCount {
        StackCount(count: 0, bundleCounts: [], pitchPx: pitchPx, thicknessMM: pitchPx * sY, snappedMM: nil,
                   confidence: .none, reasons: [reason], periodicity: 0, agreement: 0, heightMM: 0,
                   slots: [], runs: [], alternatives: [], sY: sY, sX: sX)
    }

    /// Counted sheets, recomputed from the slots (after the user taps slots on or off).
    mutating func recount() {
        let flags = slots.map(\.sheet)
        let found = StackMath.runs(flags)
        runs = found.map { [$0.0, $0.1] }
        bundleCounts = found.map { $0.1 - $0.0 + 1 }
        count = bundleCounts.reduce(0, +)
        if let first = slots.first(where: \.sheet), let last = slots.last(where: \.sheet) {
            heightMM = (last.end - first.start) * sY
        } else {
            heightMM = 0
        }
    }
}

/// The sheet stack counter (mirrors `analyze_face` in tools/stockcount/stackcount.py).
enum StackAnalyzer {
    /// Tunables, the same values as the Python reference.
    enum Tuning {
        static let stripMM = 45.0
        static let minStrips = 3, maxStrips = 8
        static let valleySigma = 1.0
        static let edgeWeight = 0.5
        static let trackLambda = 30.0
        static let trackMin = 0.6, trackMax = 1.6
        static let knownLo = 0.80, knownHi = 1.10
        static let strongLine = 0.4
        static let minRun = 2
        /// A slot just outside a counted run joins it when it looks like the stack's own sheets
        /// (the last sheet usually meets the floor or a pallet with a step, not a seam).
        static let endSim = 0.8, endZ = 2.5, endDev = 0.15, endLine = 0.6
        /// Share of the pitch left out at each end of a slot when measuring the sheet body.
        static let bodyTrim = 0.15
        /// Slot model: bias, similarity, weaker line, stronger line, |log size ratio|, neighbour
        /// similarity, brightness/texture/colour z (capped at 8), line contrast.
        static let llrWeights: [Double] = [1.18, 0.565, 1.019, 2.207, -10.821, 0.392, -1.272, 0.501]
        static let llrClip = 4.0
        static let refPercentile = 50.0
        static let switchCost = 4.0
        static let candidates = 6
        static let chromaFloor = 0.012
        static let minPitchPx = 5.0
        static let snapTolerance = 0.12
        /// The count is taken to cover the LiDAR stack rows above this share of their slots.
        static let fillCover = 0.8
        /// Between counted sheets a stretch counts when one in this many of its inner seams shows.
        static let fillSeams = 3
        /// Rows at each end of the face that must be off the stack for the LiDAR to see it whole.
        static let endRows = 3
        /// A thicker sheet is offered when its edges score this much better than the chosen one.
        static let mismatchScore = 1.5
        /// A hand-built pile is not parallel, so the averaged edges smear. The stack is also
        /// counted along `voteStrips` narrow lines, one by one; they overrule the averaged count
        /// when they differ from it by `voteGap` sheets.
        static let voteStrips = 12, voteGap = 2
    }

    struct Input {
        var face: FloatImage
        var cb: FloatImage?
        var cr: FloatImage?
        var sY: Double
        var sX: Double
        var material: StockMaterial
        var knownThickness: Double?
        var catalog: [Double]?
        /// Per face row: true where the row lies on the stack face (LiDAR). Nil: unknown.
        var onFace: [Bool]?
        /// Rows known tightly to be stack face (close-up sweep: LiDAR at short range and the floor
        /// plane). The sheet pitch is chosen from the first to the last of them; nil: from the
        /// whole picture.
        var pitchRows: [Bool]? = nil
        /// The rows the LiDAR puts on the stack, not widened. Where the count covers little of
        /// them, sheets in shadow are counted from them (`fillStack`). Nil: unknown.
        var stackRows: [Bool]? = nil
    }

    // MARK: - Profiles

    /// Interquartile mean of every row of a column block: a strap or a printed mark over part of
    /// a strip does not pull the profile. NaN pixels count as the image mean (filled earlier).
    static func robustProfile(_ img: FloatImage, cols: Range<Int>) -> [Double] {
        let w = cols.count
        var out = [Double](repeating: 0, count: img.height)
        var row = [Float](repeating: 0, count: w)
        for y in 0..<img.height {
            let base = y * img.width
            for (j, x) in cols.enumerated() { row[j] = img.pixels[base + x] }
            if w < 4 {
                var s = 0.0
                for v in row { s += Double(v) }
                out[y] = s / Double(max(1, w))
            } else {
                row.sort()
                let a = w / 4, b = w - w / 4
                var s = 0.0
                for j in a..<b { s += Double(row[j]) }
                out[y] = s / Double(b - a)
            }
        }
        return out
    }

    static func filledNaN(_ img: FloatImage) -> FloatImage {
        var sum = 0.0
        var n = 0
        for v in img.pixels where v.isFinite { sum += Double(v); n += 1 }
        guard n < img.pixels.count else { return img }
        let fill = Float(n > 0 ? sum / Double(n) : 0)
        var out = img
        for i in 0..<out.pixels.count where !out.pixels[i].isFinite { out.pixels[i] = fill }
        return out
    }

    static func snapThickness(_ t: Double, catalog: [Double], tolerance: Double = Tuning.snapTolerance) -> Double? {
        guard var best = catalog.first else { return nil }
        for c in catalog where abs(c - t) / c < abs(best - t) / best { best = c }
        return abs(best - t) / best <= tolerance ? best : nil
    }

    // MARK: - Pitch

    struct ScoredPitch {
        var lag: Double
        var score: Double
        var height: Double
    }

    /// The rows from the first to the last one on the stack face (LiDAR).
    static func faceSpan(_ onFace: [Bool]?, height h: Int) -> Range<Int>? {
        guard let onFace, onFace.count == h,
              let first = onFace.firstIndex(of: true), let last = onFace.lastIndex(of: true) else { return nil }
        return first..<(last + 1)
    }

    /// Autocorrelation of the boundary evidence at `pitch` over the whole picture, the same
    /// number choosePitch reports for its pick when it sees the whole picture.
    static func periodicityAt(evidences evs: [[Double]], pitch: Double, lagHi: Double, height h: Int) -> Double {
        let maxLag = Int(min(Double(h - 2), (lagHi * 4.5).rounded(.up) + 2))
        let acfs = evs.map { StackMath.autocorr($0, maxLag: maxLag) }
        let len = acfs.map(\.count).min() ?? 0
        var acf = [Double](repeating: 0, count: len)
        for a in acfs { for i in 0..<len { acf[i] += a[i] } }
        for i in 0..<len { acf[i] /= Double(max(1, acfs.count)) }
        return max(0, StackMath.interp(acf, pitch))
    }

    static func choosePitch(evidences evs: [[Double]], lagLo: Double, lagHi: Double, height h: Int,
                            catalogPx: [Double]) -> (pitch: Double, periodicity: Double, scored: [ScoredPitch]) {
        let maxLag = Int(min(Double(h - 2), (lagHi * 4.5).rounded(.up) + 2))
        let acfs = evs.map { StackMath.autocorr($0, maxLag: maxLag) }
        let len = acfs.map(\.count).min() ?? 0
        var acf = [Double](repeating: 0, count: len)
        for a in acfs { for i in 0..<len { acf[i] += a[i] } }
        for i in 0..<len { acf[i] /= Double(max(1, acfs.count)) }
        var cands = Array(StackMath.pitchCandidates(acf, lagLo: lagLo, lagHi: lagHi, n: h).prefix(Tuning.candidates))
        for c in catalogPx where lagLo <= c && c <= lagHi && cands.allSatisfy({ abs(c - $0.lag) > 0.06 * c }) {
            let v = StackMath.interp(acf, c)
            cands.append(StackMath.PitchCandidate(lag: c, score: v, height: v))
        }
        var scored: [ScoredPitch] = []
        for c in cands where c.lag >= 2 {
            let contrasts = evs.map { e -> Double in
                let beats = StackMath.trackBoundaries(e, pitch: c.lag, lambda: Tuning.trackLambda,
                                                      minSpacing: Tuning.trackMin, maxSpacing: Tuning.trackMax)
                return StackMath.boundaryContrast(e, beats)
            }
            let r = StackMath.median(contrasts)
            scored.append(ScoredPitch(lag: c.lag, score: max(c.score, 0) * min(r, 6), height: c.height))
        }
        guard !scored.isEmpty else { return (0, 0, []) }
        scored = StackMath.stableSortedDescending(scored) { $0.score }
        return (scored[0].lag, max(0, scored[0].height), scored)
    }

    // MARK: - Slots

    struct Features {
        var sim: [Double]
        var rel: [Double]
        var strong: [Bool]
        var con: [Double]
        var mean: [Double]
        var tex: [Double]
        var nb: [Double]
        var z: [Double]
    }

    /// Features of every slot in one strip, measured against the stack's own sheets: `ref` marks
    /// the slots taken as clear sheets; without it, slots bounded by two clear lines stand in.
    static func slotFeatures(p: [Double], hp: [Double], o: [Double], beats: [Double], pitch: Double,
                             chroma: [[Double]], ref: [Bool]?) -> Features {
        let n = p.count
        let m = beats.count - 1
        let length = max(8, StackMath.pyRound(pitch))
        let b = beats.map { min(max($0, 0), Double(n - 1)) }
        let bi = b.map { StackMath.pyRound($0) }
        let segs = StackMath.slotMatrix(hp, b, length: length)
        let centered = segs.map { row -> [Double] in
            let mu = StackMath.mean(row)
            return row.map { $0 - mu }
        }
        let sal = StackMath.salience(o, bi)
        let inner = StackMath.interiorPeaks(o, bi)
        let refCount = ref?.filter { $0 }.count ?? 0
        let useRef = refCount >= 3
        let seam: Double
        if useRef, let ref {
            var edges = [Bool](repeating: false, count: m + 1)
            for i in 0..<m where ref[i] { edges[i] = true; edges[i + 1] = true }
            seam = StackMath.median(zip(sal, edges).filter { $0.1 }.map { $0.0 })
        } else {
            let sorted = sal.sorted()
            let top = Array(sorted[(sorted.count / 2)...])
            seam = top.isEmpty ? 1.0 : StackMath.median(top)
        }
        let rel = sal.map { $0 / (seam + 1e-9) }
        let strong = rel.map { $0 >= Tuning.strongLine }
        let seed = (0..<m).map { strong[$0] && strong[$0 + 1] }
        let base: [Bool] = useRef ? (ref ?? seed) : seed
        let baseCount = base.filter { $0 }.count
        var template = baseCount >= 3
            ? StackMath.columnMedian(centered, where: base)
            : StackMath.columnMedian(centered, where: [Bool](repeating: true, count: m))
        var sims = StackMath.corrRows(centered, template)
        if !useRef {
            let cut = StackMath.percentile(sims, 50)
            let good = sims.map { $0 >= cut }
            if good.filter({ $0 }).count >= 3 {
                template = StackMath.columnMedian(centered, where: good)
                sims = StackMath.corrRows(centered, template)
            }
        }
        var con = [Double](repeating: 0, count: m)
        var means = [Double](repeating: 0, count: m)
        var tex = [Double](repeating: 0, count: m)
        // Brightness, texture and colour of each sheet's body: the seam rows are left out (the
        // outer seam of the stack's last sheet is the floor or the wall, not a seam).
        let trim = max(1, StackMath.pyRound(Tuning.bodyTrim * pitch))
        func body(_ i: Int) -> [Int] {
            let a = bi[i] + trim, b = min(bi[i + 1] + 1 - trim, n)
            if b - a >= 2 { return Array(a..<b) }
            return Array(bi[i]...max(bi[i], bi[i + 1]))
        }
        for i in 0..<m {
            let lo = min(sal[i], sal[i + 1])
            con[i] = max(-3, min(3, log((lo + 0.05) / (inner[i] + 0.05))))
            let rows = body(i)
            let vals = rows.map { p[$0] }
            means[i] = StackMath.mean(vals)
            tex[i] = detrendedStd(vals)
        }
        let norms = centered.map { row -> [Double] in
            var s = 0.0
            for v in row { s += v * v }
            let d = s.squareRoot() + 1e-12
            return row.map { $0 / d }
        }
        var nb = [Double](repeating: -1, count: m)
        if m > 1 {
            for i in 0..<(m - 1) {
                var dot = 0.0
                for j in 0..<norms[i].count { dot += norms[i][j] * norms[i + 1][j] }
                nb[i] = max(nb[i], dot)
                nb[i + 1] = max(nb[i + 1], dot)
            }
        }
        let zref: [Bool] = baseCount >= 3 ? base : [Bool](repeating: true, count: m)
        func robustZ(_ x: [Double], _ floor: Double) -> [Double] {
            let sel = zip(x, zref).filter { $0.1 }.map { $0.0 }
            let med = StackMath.median(sel)
            let mad = StackMath.median(sel.map { abs($0 - med) }) * 1.4826 + floor
            return x.map { abs($0 - med) / mad }
        }
        var z = zip(robustZ(means, 0.01), robustZ(tex, 0.003)).map { max($0, $1) }
        for ch in chroma {
            let cm = (0..<m).map { i -> Double in StackMath.mean(body(i).map { ch[$0] }) }
            let cz = robustZ(cm, Tuning.chromaFloor)
            for i in 0..<m { z[i] = max(z[i], cz[i]) }
        }
        return Features(sim: sims, rel: rel, strong: strong, con: con, mean: means, tex: tex, nb: nb, z: z)
    }

    /// Standard deviation of x around its least-squares straight line.
    static func detrendedStd(_ x: [Double]) -> Double {
        let n = x.count
        guard n >= 3 else { return n > 0 ? StackMath.std(x) : 0 }
        let mean = StackMath.mean(x)
        let c = Double(n - 1) / 2
        var stt = 0.0, sty = 0.0
        for i in 0..<n {
            let t = Double(i) - c
            stt += t * t
            sty += t * (x[i] - mean)
        }
        let slope = sty / stt
        return StackMath.std((0..<n).map { x[$0] - mean - slope * (Double($0) - c) })
    }

    /// Adds the slot just outside each end of every counted run when it matches the stack's own
    /// sheets (pattern, size, brightness, texture, colour) and shares a clear seam with the run.
    /// One slot per end at most, so the run cannot creep into a look-alike pallet or wall.
    static func extendEnds(_ labels: [Bool], feats: [Features], sizeRatio: [Double], mask: [Bool]?) -> [Bool] {
        let m = labels.count
        guard m > 0, labels.contains(true), !feats.isEmpty else { return labels }
        let sims = (0..<m).map { i in StackMath.median(feats.map { $0.sim[i] }) }
        let z = (0..<m).map { i in StackMath.median(feats.map { $0.z[i] }) }
        let rel = (0...m).map { i in StackMath.median(feats.map { $0.rel[i] }) }
        var out = labels
        func fits(_ j: Int, _ shared: Int) -> Bool {
            guard j >= 0, j < m, !labels[j] else { return false }
            if let mask, !mask[j] { return false }
            return sims[j] >= Tuning.endSim && z[j] <= Tuning.endZ
                && abs(log(max(sizeRatio[j], 1e-6))) <= Tuning.endDev && rel[shared] >= Tuning.endLine
        }
        for (a, b) in StackMath.runs(labels) {
            if fits(b + 1, b + 1) { out[b + 1] = true }
            if fits(a - 1, a) { out[a - 1] = true }
        }
        return out
    }

    /// Per boundary: the line is clearly visible in at least half of the strips.
    static func strongBoundaries(_ feats: [Features]) -> [Bool] {
        guard let first = feats.first else { return [] }
        return (0..<first.strong.count).map { i -> Bool in
            var seen = 0
            for f in feats where f.strong[i] { seen += 1 }
            return Double(seen) / Double(feats.count) >= 0.5
        }
    }

    /// Per slot: at least half of its rows lie on the stack according to the LiDAR.
    static func slotsOnStack(beats: [Double], stackRows: [Bool]) -> [Bool] {
        let n = stackRows.count
        guard beats.count >= 2 else { return [] }
        var cum = [Int](repeating: 0, count: n + 1)
        for i in 0..<n { cum[i + 1] = cum[i] + (stackRows[i] ? 1 : 0) }
        return (0..<(beats.count - 1)).map { i -> Bool in
            let a = min(max(StackMath.pyRound(beats[i]), 0), n)
            let b = min(max(StackMath.pyRound(beats[i + 1]), a + 1), n)
            return b > a && (cum[b] - cum[a]) * 2 >= b - a
        }
    }

    /// What the LiDAR adds to the camera's count. A real stack is messy: sheets sit back in the
    /// shadow of the sheet above or stand proud of the rest, and such a slot looks nothing like
    /// the clear sheets, so the slot model drops it. But between two sheets of one stack there is
    /// only more stack. When the counted sheets cover less than `fillCover` of the slots the
    /// LiDAR puts on the stack:
    ///   1. between the first and the last counted sheet, a stretch of slots on the stack counts
    ///      when seams show in it (one inner boundary in `fillSeams`, or a single slot). Sheets
    ///      in shadow still show most of their seams (first real stack: 19 of 24 sheets were
    ///      dropped by their look, with 12 of their 17 inner seams clear). A spacer between two
    ///      bundles shows none;
    ///   2. from each end the count goes on over the slots on the stack, as far as the outermost
    ///      two neighbours that show both their seams (sheets again, so all between is stack),
    ///      and from there across one hidden seam at a time. It never ends on a slot whose outer
    ///      seam is not clear: a floor, a batten or a beam flush with the face has no seams.
    /// `strong` has one flag per boundary, `on` one per slot.
    static func fillStack(_ labels: [Bool], strong: [Bool], on: [Bool]) -> [Bool] {
        let m = labels.count
        guard m > 0, on.count == m, strong.count == m + 1,
              let a = on.firstIndex(of: true), let b = on.lastIndex(of: true),
              let first = labels.firstIndex(of: true), let last = labels.lastIndex(of: true) else { return labels }
        var covered = 0
        for i in a...b where labels[i] { covered += 1 }
        if Double(covered) >= Tuning.fillCover * Double(b - a + 1) { return labels }
        var out = labels
        var i = first
        while i <= last {
            if labels[i] || !on[i] {
                i += 1
                continue
            }
            var e = i
            while e + 1 <= last && on[e + 1] && !labels[e + 1] { e += 1 }
            // The boundaries inside the stretch are i + 1 up to e.
            var seams = 0
            if e > i {
                for t in (i + 1)...e {
                    if strong[t] { seams += 1 }
                }
            }
            if Tuning.fillSeams * seams >= e - i {
                for t in i...e { out[t] = true }
            }
            i = e + 1
        }
        func walk(_ start: Int, _ step: Int) {
            var stretch: [Int] = []
            var j = start
            while j >= 0 && j < m && on[j] {
                stretch.append(j)
                j += step
            }
            // The slots on the stack run to the end of the list: no end of the stack is in sight
            // this way, so nothing is added.
            if j < 0 || j >= m { return }
            let outer = stretch.map { step > 0 ? strong[$0 + 1] : strong[$0] }
            let both = stretch.map { strong[$0] && strong[$0 + 1] }
            var reach = -1
            if stretch.count >= 2 {
                for i in 0..<(stretch.count - 1) where both[i] && both[i + 1] { reach = i + 1 }
            }
            var k = reach + 1
            while k < stretch.count {
                if outer[k] {
                    reach = k
                    k += 1
                } else if k + 1 < stretch.count && outer[k + 1] {
                    reach = k + 1
                    k += 2
                } else {
                    break
                }
            }
            if reach >= 0 {
                for t in stretch[0...reach] { out[t] = true }
            }
        }
        walk(first - 1, -1)
        walk(last + 1, 1)
        return out
    }

    static func slotLLR(_ f: Features, sizeRatio: [Double]) -> [Double] {
        let w = Tuning.llrWeights
        return (0..<f.sim.count).map { i in
            let r0 = min(f.rel[i], 2), r1 = min(f.rel[i + 1], 2)
            let dev = abs(log(max(sizeRatio[i], 1e-3)))
            let x = w[0] + w[1] * f.sim[i] + w[2] * min(r0, r1) + w[3] * max(r0, r1) + w[4] * dev
                + w[5] * f.nb[i] + w[6] * min(f.z[i], 8) + w[7] * f.con[i]
            return max(-Tuning.llrClip, min(Tuning.llrClip, x))
        }
    }

    struct Fused {
        var beats: [Double]
        var offsets: [Int]
        var feats: [Features]
        var fused: [Double]
        var labels: [Bool]
        var filled = 0             // slots counted from the LiDAR stack rows (fillStack)
    }

    struct Strip {
        var profile: [Double]
        var highPass: [Double]     // profile minus its smooth trend (depends on the pitch)
        var evidence: [Double]
        var chroma: [[Double]]
    }

    static func strips(profiles: [[Double]], chroma: [[[Double]]], pitch: Double) -> [Strip] {
        profiles.enumerated().map { k, p in
            let trend = StackMath.smooth(p, 3 * pitch)
            return Strip(profile: p, highPass: zip(p, trend).map { $0 - $1 },
                         evidence: StackMath.evidence(p, sigma: Tuning.valleySigma, edgeWeight: Tuning.edgeWeight),
                         chroma: k < chroma.count ? chroma[k] : [])
        }
    }

    /// Align the strips, track one set of boundaries on the averaged evidence, then label the
    /// slots in two passes: the first finds the clearest sheets, the second measures every slot
    /// against them, so a busy wall or a pallet cannot set the scale. `stackRows` marks the rows
    /// the LiDAR puts on the stack: where the count covers little of them, it is filled from them.
    static func fuseSlots(_ strips: [Strip], pitch: Double, onFace: [Bool]?, stackRows: [Bool]? = nil) -> Fused? {
        guard let first = strips.first else { return nil }
        let n = first.evidence.count
        let refIndex = strips.count / 2
        let maxShift = max(1, StackMath.pyRound(0.5 * pitch))
        let offs = strips.map { StackMath.stripOffset(strips[refIndex].evidence, $0.evidence, maxShift: maxShift) }
        var avg = [Double](repeating: 0, count: n)
        for (s, off) in zip(strips, offs) {
            let sh = StackMath.shifted(s.evidence, by: off)
            for i in 0..<n { avg[i] += sh[i] }
        }
        for i in 0..<n { avg[i] /= Double(strips.count) }
        let beats = StackMath.trackBoundaries(avg, pitch: pitch, lambda: Tuning.trackLambda,
                                              minSpacing: Tuning.trackMin, maxSpacing: Tuning.trackMax).map(Double.init)
        guard beats.count >= 3 else { return nil }
        let sizeRatio = (0..<(beats.count - 1)).map { (beats[$0 + 1] - beats[$0]) / pitch }
        var mask: [Bool]?
        if let onFace, !onFace.isEmpty {
            mask = (0..<(beats.count - 1)).map { i in
                let mid = Int((beats[i] + beats[i + 1]) / 2)
                return onFace[max(0, min(onFace.count - 1, mid))]
            }
        }
        func pass(_ ref: [Bool]?) -> ([Features], [Double], [Bool]) {
            var feats: [Features] = []
            var llrs: [[Double]] = []
            for (s, off) in zip(strips, offs) {
                let f = slotFeatures(p: s.profile, hp: s.highPass, o: s.evidence, beats: beats.map { $0 - Double(off) },
                                     pitch: pitch, chroma: s.chroma, ref: ref)
                feats.append(f)
                llrs.append(slotLLR(f, sizeRatio: sizeRatio))
            }
            var fused = (0..<sizeRatio.count).map { i in StackMath.median(llrs.map { $0[i] }) }
            if let mask {
                for i in 0..<fused.count where !mask[i] { fused[i] = -10 }
            }
            return (feats, fused, StackMath.viterbiSheets(fused, switchCost: Tuning.switchCost))
        }
        var (feats, fused, labels) = pass(nil)
        if labels.filter({ $0 }).count >= 4 {
            let cut = StackMath.percentile(zip(fused, labels).filter { $0.1 }.map { $0.0 }, Tuning.refPercentile)
            let ref = zip(fused, labels).map { $0.1 && $0.0 >= cut }
            if ref.filter({ $0 }).count >= 3 {
                (feats, fused, labels) = pass(ref)
            }
        }
        labels = extendEnds(labels, feats: feats, sizeRatio: sizeRatio, mask: mask)
        var filled = 0
        if let stackRows, stackRows.count == first.profile.count {
            let on = slotsOnStack(beats: beats, stackRows: stackRows)
            let grown = fillStack(labels, strong: strongBoundaries(feats), on: on)
            filled = grown.filter { $0 }.count - labels.filter { $0 }.count
            labels = grown
        }
        return Fused(beats: beats, offsets: offs, feats: feats, fused: fused, labels: labels, filled: filled)
    }

    struct Counted {
        var count: Int
        var runs: [(Int, Int)]
        var slots: [StackSlot]
        var fused: [Double]
        var filled = 0             // slots counted from the LiDAR stack rows (fillStack)
    }

    static func countFused(_ strips: [Strip], pitch: Double, onFace: [Bool]?, stackRows: [Bool]? = nil) -> Counted {
        guard let fz = fuseSlots(strips, pitch: pitch, onFace: onFace, stackRows: stackRows) else {
            return Counted(count: 0, runs: [], slots: [], fused: [])
        }
        let m = fz.beats.count - 1
        var slots: [StackSlot] = []
        slots.reserveCapacity(m)
        for i in 0..<m {
            let sim = StackMath.median(fz.feats.map { $0.sim[i] })
            var ok = true
            if let onFace, !onFace.isEmpty {
                let mid = Int((fz.beats[i] + fz.beats[i + 1]) / 2)
                ok = onFace[max(0, min(onFace.count - 1, mid))]
            }
            slots.append(StackSlot(start: fz.beats[i], end: fz.beats[i + 1], similarity: sim, score: fz.fused[i],
                                   onFace: ok, sheet: fz.labels[i]))
        }
        var runs = StackMath.runs(fz.labels).filter { $0.1 - $0.0 + 1 >= Tuning.minRun }
        if runs.isEmpty { runs = Array(StackMath.runs(fz.labels).prefix(1)) }
        var counted = Set<Int>()
        for r in runs { for i in r.0...r.1 { counted.insert(i) } }
        for i in 0..<slots.count { slots[i].sheet = counted.contains(i) }
        return Counted(count: runs.reduce(0) { $0 + $1.1 - $1.0 + 1 }, runs: runs, slots: slots, fused: fz.fused,
                       filled: fz.filled)
    }

    /// Column ranges of the lines counted one by one: up to `voteStrips` of them spread over the
    /// face, each no wider than `stripMM`, so a sheet that slopes across the face stays sharp.
    static func voteColumns(width w: Int, sX: Double) -> [Range<Int>] {
        guard w >= 1 else { return [] }
        var k = max(Tuning.minStrips, min(Tuning.voteStrips, StackMath.pyRound(Double(w) * sX / Tuning.stripMM)))
        k = max(1, min(k, max(1, w / 4)))
        // Half a line in columns. From the face width up the line is its whole cell anyway, and a
        // value without end (sX of 0) must not reach the rounding.
        let halfExact = Tuning.stripMM / sX / 2
        var half = max(2, w)
        if halfExact.isFinite && halfExact < Double(w) { half = max(2, StackMath.pyRound(max(halfExact, 0))) }
        return (0..<k).map { i -> Range<Int> in
            let a = i * w / k, b = (i + 1) * w / k
            let mid = (a + b) / 2
            let lo = max(a, mid - half)
            return lo..<max(lo, min(b, mid + half))
        }
    }

    /// The count most lines agree on within one sheet, and how many lines agree. Nil when fewer
    /// than half of the lines (or fewer than three) do. Ties go to the count more lines give
    /// exactly, then to the smaller count.
    static func lineVote(_ counts: [Int]) -> (count: Int, agree: Int)? {
        var best: (count: Int, near: Int, exact: Int)? = nil
        for n in Set(counts.filter { $0 > 0 }).sorted() {
            let near = counts.filter { abs($0 - n) <= 1 }.count
            let exact = counts.filter { $0 == n }.count
            if let b = best, !(near > b.near || (near == b.near && exact > b.exact)) { continue }
            best = (count: n, near: near, exact: exact)
        }
        guard let b = best, b.near >= max(3, (counts.count + 1) / 2) else { return nil }
        return (count: b.count, agree: b.near)
    }

    // MARK: - Whole face

    static func analyze(_ input: Input) -> StackCount {
        let face = filledNaN(input.face)
        let h = face.height, w = face.width
        let sY = input.sY, sX = input.sX
        guard h >= 16, w >= 1 else { return .empty(reason: StockCopy.tooShort, sY: sY, sX: sX) }
        let material = input.material
        let catalog = input.catalog ?? material.defaultCatalog
        var k = max(Tuning.minStrips, min(Tuning.maxStrips, StackMath.pyRound(Double(w) * sX / Tuning.stripMM)))
        k = max(1, min(k, max(1, w / 4)))
        let cols = (0..<k).map { i in (i * w / k)..<((i + 1) * w / k) }
        let profiles = cols.map { robustProfile(face, cols: $0) }
        var chroma: [[[Double]]] = []
        var chromaPlanes: [FloatImage] = []     // Cb and Cr with their holes filled, when both are given
        if let cb = input.cb, let cr = input.cr, cb.width == w, cr.width == w, cb.height == h, cr.height == h {
            let cbf = filledNaN(cb), crf = filledNaN(cr)
            chroma = cols.map { [robustProfile(cbf, cols: $0), robustProfile(crf, cols: $0)] }
            chromaPlanes = [cbf, crf]
        }
        var reasons: [String] = []
        var lagLo: Double, lagHi: Double
        let catalogPx: [Double]
        if let t = input.knownThickness {
            lagLo = Tuning.knownLo * t / sY
            lagHi = Tuning.knownHi * t / sY
            catalogPx = [t / sY]
        } else {
            lagLo = material.thicknessRange.lowerBound / sY
            lagHi = material.thicknessRange.upperBound / sY
            catalogPx = catalog.map { $0 / sY }
        }
        lagHi = min(lagHi, Double(h) / 3)
        if lagHi <= max(2, lagLo) { return .empty(reason: StockCopy.tooShort, sY: sY, sX: sX) }
        // The pitch comes from the stack face alone when the LiDAR marked it: the wall above and
        // the floor below have no seams, so tracking boundaries through them makes the true pitch
        // look weak, and their edges can win (a short stack in a tall picture read as 4 thick
        // sheets in place of 14 thin ones). At least three sheets must fit in the span.
        var pitchProfiles = profiles
        var hP = h
        var lagHiP = lagHi
        var cropped = false
        if let span = faceSpan(input.pitchRows, height: h), span.count < h {
            let n = span.count
            if min(lagHi, Double(n) / 3) > max(2, lagLo) {
                pitchProfiles = profiles.map { Array($0[span]) }
                hP = n
                lagHiP = min(lagHi, Double(n) / 3)
                cropped = true
            }
        }
        let evs = pitchProfiles.map { StackMath.evidence($0, sigma: Tuning.valleySigma, edgeWeight: Tuning.edgeWeight) }
        var (pitch, periodicity, scored) = choosePitch(evidences: evs, lagLo: lagLo, lagHi: lagHiP, height: hP, catalogPx: catalogPx)
        if pitch > 0 && cropped {
            // Confidence stays on its old footing, the whole picture: on the face rows alone the
            // plies of plywood look as regular as sheets and wrong counts came out "high".
            let full = profiles.map { StackMath.evidence($0, sigma: Tuning.valleySigma, edgeWeight: Tuning.edgeWeight) }
            periodicity = periodicityAt(evidences: full, pitch: pitch, lagHi: lagHi, height: h)
        }
        if pitch <= 0, let t = input.knownThickness {
            pitch = t / sY
            periodicity = 0
        }
        guard pitch > 0 else { return .empty(reason: StockCopy.noEdges, sY: sY, sX: sX) }

        // What the LiDAR adds (sheets counted from its face, the count along single lines) holds
        // only for a stack it sees whole: both ends. Where the face plane runs on to the edge of
        // the picture, what lies on it is not all stack (a pallet, the next stack), and a fill or
        // a line counts that too (first benchmark: 5 mirror sheets came out as 37).
        var stackRows: [Bool]? = nil
        if let rows = input.stackRows, rows.count == h, h > 2 * Tuning.endRows, rows.contains(true),
           !rows.prefix(Tuning.endRows).contains(true), !rows.suffix(Tuning.endRows).contains(true) {
            stackRows = rows
        }
        let st = strips(profiles: profiles, chroma: chroma, pitch: pitch)
        var best = countFused(st, pitch: pitch, onFace: input.onFace, stackRows: stackRows)
        let fusedCount = best.count
        // The same stack counted along narrow lines, one at a time. When the lines agree with each
        // other and not with the averaged count, the sheets do not lie straight across the face and
        // the lines are right: the count and the marks come from the middle line that gives it.
        // Only where the LiDAR marks the stack: a narrow line sees little, and with nothing to
        // hold it to the stack it counts the wall and the floor (5 mirror sheets came out as 34).
        var lines: [Counted] = []
        if stackRows != nil {
            let vcols = voteColumns(width: w, sX: sX)
            lines.reserveCapacity(vcols.count)
            for r in vcols {
                let lineChroma: [[[Double]]] = chromaPlanes.isEmpty ? [] : [chromaPlanes.map { robustProfile($0, cols: r) }]
                let lineStrips = strips(profiles: [robustProfile(face, cols: r)], chroma: lineChroma, pitch: pitch)
                lines.append(countFused(lineStrips, pitch: pitch, onFace: input.onFace, stackRows: stackRows))
            }
        }
        let lineCounts = lines.map { $0.count }
        var byLines: (agree: Int, lines: Int)? = nil
        if let vote = lineVote(lineCounts), abs(vote.count - best.count) >= Tuning.voteGap {
            // The line nearest the middle that gives the voted count, the lower one on a tie.
            let middle = Double(lines.count - 1) / 2
            var pick = -1
            for i in 0..<lineCounts.count where lineCounts[i] == vote.count {
                if pick < 0 || abs(Double(i) - middle) < abs(Double(pick) - middle) { pick = i }
            }
            if pick >= 0 {
                best = lines[pick]
                byLines = (agree: vote.agree, lines: lines.count)
            }
        }
        guard best.count > 0 else { return .empty(reason: StockCopy.tooFaint, sY: sY, sX: sX, pitchPx: pitch) }
        let sheets = best.runs.flatMap { r in (r.0...r.1).map { best.slots[$0] } }
        let bundleCounts = best.runs.map { $0.1 - $0.0 + 1 }
        let lengths = sheets.isEmpty ? [pitch] : sheets.map { $0.end - $0.start }
        let pitchMM = (sheets.count >= 3 ? StackMath.mean(lengths) : StackMath.median(lengths)) * sY
        let snapped = input.knownThickness ?? snapThickness(pitchMM, catalog: catalog)
        let heightMM = sheets.isEmpty ? 0 : (sheets[sheets.count - 1].end - sheets[0].start) * sY
        let counted = best.runs.flatMap { r in (r.0...r.1).map { best.fused[$0] } }
        let doubtful = counted.filter { $0 < 1.0 }.count
        var nearMiss = 0
        for (i, sl) in best.slots.enumerated() where !sl.sheet && best.fused[i] > -1.0 {
            if best.runs.contains(where: { abs(i - $0.0) <= 2 || abs(i - $0.1) <= 2 }) { nearMiss += 1 }
        }
        let agreement = 1.0 - min(1.0, Double(doubtful + nearMiss) / Double(max(1, best.count)))

        var alternatives: [StackAlternative] = []
        for alt in scored.dropFirst().prefix(2) where alt.score > 0.5 * scored[0].score && abs(alt.lag - pitch) > 0.15 * pitch {
            let other = countFused(strips(profiles: profiles, chroma: chroma, pitch: alt.lag), pitch: alt.lag, onFace: input.onFace,
                                   stackRows: stackRows)
            if other.count > 0 { alternatives.append(StackAlternative(thicknessMM: alt.lag * sY, count: other.count)) }
        }
        // A thickness was chosen, but do the edges agree? The search above only looked near it, so a
        // wrong choice (8 mm left on from the last stack, the sheets 18 mm) still returns a count.
        // Look over the whole range once: when a thicker catalog sheet scores clearly better, say so
        // and offer its count. A finer pitch is never offered: the plies of plywood and the two
        // edges of a glass sheet repeat at a fraction of the sheet, and score well (12 mm plywood
        // chosen rightly drew "looks like 6 mm").
        var looksLike: Double? = nil
        if let t = input.knownThickness, !scored.isEmpty {
            let wideLo = material.thicknessRange.lowerBound / sY
            let wideHi = min(material.thicknessRange.upperBound / sY, Double(h) / 3)
            if wideHi > max(2, wideLo) {
                // On the rows the pitch was chosen on, when they are tall enough for the whole range.
                var hW = h
                var hiW = wideHi
                var wideEvs = evs
                if cropped {
                    if min(wideHi, Double(hP) / 3) > max(2, wideLo) {
                        hW = hP
                        hiW = min(wideHi, Double(hP) / 3)
                    } else {
                        wideEvs = profiles.map { StackMath.evidence($0, sigma: Tuning.valleySigma, edgeWeight: Tuning.edgeWeight) }
                    }
                }
                let wide = choosePitch(evidences: wideEvs, lagLo: wideLo, lagHi: hiW, height: hW, catalogPx: catalog.map { $0 / sY })
                let pW = wide.pitch
                let snapW: Double? = pW > 0 ? snapThickness(pW * sY, catalog: catalog) : nil
                if pW > 1.1 * lagHi, let snapW, snapW > t,
                   let top = wide.scored.first, top.score >= Tuning.mismatchScore * scored[0].score {
                    let other = countFused(strips(profiles: profiles, chroma: chroma, pitch: pW), pitch: pW, onFace: input.onFace,
                                           stackRows: stackRows)
                    if other.count > 0 {
                        looksLike = snapW
                        alternatives.insert(StackAlternative(thicknessMM: pW * sY, count: other.count), at: 0)
                    }
                }
            }
        }

        let fromFace = best.filled
        let usedLines = byLines != nil
        let cv = lengths.count > 2 ? StackMath.std(lengths) / max(1e-9, StackMath.mean(lengths)) : 1.0
        if pitch < Tuning.minPitchPx { reasons.append(StockCopy.tooFewPixels(pitch)) }
        if nearMiss > 0 { reasons.append(StockCopy.nearMiss(nearMiss)) }
        if bundleCounts.count > 1 { reasons.append(StockCopy.bundles(bundleCounts, total: best.count)) }
        if let byLines { reasons.append(StockCopy.byLines(agree: byLines.agree, lines: byLines.lines, count: best.count)) }
        if fromFace > 0 {
            reasons.append(StockCopy.fromFace(fromFace))
        } else if doubtful > 0 {
            reasons.append(StockCopy.filled(doubtful))
        }
        if cv > 0.15 { reasons.append(StockCopy.uneven) }
        if let t = input.knownThickness, abs(pitchMM - t) / t > 0.07 { reasons.append(StockCopy.notKnown(measured: pitchMM, known: t)) }
        if input.knownThickness == nil, snapped == nil, !catalog.isEmpty { reasons.append(StockCopy.unusual(pitchMM)) }
        if let looks = looksLike, let t = input.knownThickness, let other = alternatives.first {
            reasons.append(StockCopy.looksLike(apart: other.thicknessMM, looks: looks, known: t, count: other.count))
        }
        // The thickness the edges look like has its own line above: it is not repeated here.
        for alt in alternatives.dropFirst(looksLike == nil ? 0 : 1) { reasons.append(StockCopy.alternative(alt.thicknessMM, alt.count)) }
        // Plywood plies are lines as regular as the sheet seams: with no thickness given the count
        // can be the plies, so it is never "high". Nor is a count taken along single lines, or one
        // with sheets counted from the LiDAR face.
        let pliesRisk = material == .plywood && input.knownThickness == nil
        if pliesRisk { reasons.append(StockCopy.plywoodLayers) }
        let confidence: StackConfidence
        if agreement >= 0.9 && periodicity >= 0.15 && cv <= 0.12 && pitch >= Tuning.minPitchPx && alternatives.isEmpty
            && !pliesRisk && !usedLines && fromFace == 0 {
            confidence = .high
        } else if agreement >= 0.7 && pitch >= 0.7 * Tuning.minPitchPx {
            confidence = .medium
        } else {
            confidence = .low
        }
        return StackCount(count: best.count, bundleCounts: bundleCounts, pitchPx: pitch, thicknessMM: pitchMM,
                          snappedMM: snapped, confidence: confidence, reasons: reasons, periodicity: periodicity,
                          agreement: agreement, heightMM: heightMM, slots: best.slots,
                          runs: best.runs.map { [$0.0, $0.1] }, alternatives: alternatives, sY: sY, sX: sX,
                          fromFace: fromFace, looksLikeMM: looksLike, lineCounts: lineCounts, byLines: usedLines,
                          fusedCount: fusedCount)
    }
}
