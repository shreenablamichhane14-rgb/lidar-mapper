import Foundation

/// Numeric helpers for the stack counter. Each one mirrors the numpy call or the function of the
/// same name in `tools/stockcount/stackcount.py`, so the app and the Python reference give the
/// same counts. Foundation only: CI compiles this folder into a command-line test as well.
enum StackMath {
    /// Python's round(): a half goes to the even neighbour.
    @inline(__always)
    static func pyRound(_ x: Double) -> Int { Int(x.rounded(.toNearestOrEven)) }

    static func mean(_ a: [Double]) -> Double {
        guard !a.isEmpty else { return 0 }
        var s = 0.0
        for v in a { s += v }
        return s / Double(a.count)
    }

    /// np.std (population, ddof 0).
    static func std(_ a: [Double]) -> Double {
        guard !a.isEmpty else { return 0 }
        let m = mean(a)
        var s = 0.0
        for v in a { s += (v - m) * (v - m) }
        return (s / Double(a.count)).squareRoot()
    }

    /// np.percentile with linear interpolation. NaN for an empty array.
    static func percentile(_ a: [Double], _ q: Double) -> Double {
        guard !a.isEmpty else { return .nan }
        let s = a.sorted()
        let pos = q / 100 * Double(s.count - 1)
        let lo = max(0, min(s.count - 1, Int(pos.rounded(.down))))
        let hi = min(s.count - 1, lo + 1)
        return s[lo] + (s[hi] - s[lo]) * (pos - Double(lo))
    }

    static func median(_ a: [Double]) -> Double { percentile(a, 50) }

    /// Index of the first largest value (np.argmax). 0 for an empty array.
    static func argmax(_ a: [Double]) -> Int {
        guard a.count > 1 else { return 0 }
        var best = 0
        for i in 1..<a.count where a[i] > a[best] { best = i }
        return best
    }

    /// Sorted by descending key, keeping the original order among equal keys (Python's sort is
    /// stable; Swift's is not).
    static func stableSortedDescending<T>(_ items: [T], key: (T) -> Double) -> [T] {
        items.enumerated()
            .sorted { lhs, rhs in
                let a = key(lhs.element), b = key(rhs.element)
                if a != b { return a > b }
                return lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    // MARK: - Smoothing and boundary evidence

    static func gaussianKernel(_ sigma: Double) -> [Double] {
        let r = max(1, Int((3 * sigma).rounded(.up)))
        var k = [Double](repeating: 0, count: 2 * r + 1)
        var sum = 0.0
        for i in 0..<k.count {
            let x = Double(i - r) / sigma
            k[i] = exp(-0.5 * x * x)
            sum += k[i]
        }
        for i in 0..<k.count { k[i] /= sum }
        return k
    }

    /// Gaussian smoothing with numpy 'reflect' padding (the edge sample is not repeated).
    static func smooth(_ p: [Double], _ sigma: Double) -> [Double] {
        if sigma <= 0 { return p }
        let k = gaussianKernel(sigma)
        let r = k.count / 2
        let n = p.count
        if n <= r { return p }
        var out = [Double](repeating: 0, count: n)
        p.withUnsafeBufferPointer { src in
            k.withUnsafeBufferPointer { kk in
                for i in 0..<n {
                    var acc = 0.0
                    if i >= r && i + r < n {
                        let base = i - r
                        for j in 0..<kk.count { acc += src[base + j] * kk[j] }
                    } else {
                        for j in 0..<kk.count {
                            var idx = i + j - r
                            if idx < 0 { idx = -idx } else if idx >= n { idx = 2 * (n - 1) - idx }
                            acc += src[idx] * kk[j]
                        }
                    }
                    out[i] = acc
                }
            }
        }
        return out
    }

    /// Boundary evidence along a profile: thin dark lines (seams between sheets, V grooves between
    /// glass edges, mirror backing) plus steps between light and dark sheets. Unit mean.
    static func evidence(_ p: [Double], sigma: Double, edgeWeight: Double) -> [Double] {
        let ps = smooth(p, sigma)
        let n = ps.count
        var valley = [Double](repeating: 0, count: n)
        var g = [Double](repeating: 0, count: n)
        if n >= 3 {
            for i in 1..<(n - 1) {
                valley[i] = max(ps[i - 1] - 2 * ps[i] + ps[i + 1], 0)
                g[i] = abs(ps[i + 1] - ps[i - 1]) / 2
            }
        }
        let vm = mean(valley) + 1e-12, gm = mean(g) + 1e-12
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n { out[i] = valley[i] / vm + edgeWeight * g[i] / gm }
        let om = mean(out) + 1e-12
        for i in 0..<n { out[i] /= om }
        return out
    }

    // MARK: - Periodicity

    static func autocorr(_ e: [Double], maxLag: Int) -> [Double] {
        let n = e.count
        let m = mean(e)
        let x = e.map { $0 - m }
        var denom = 0.0
        for v in x { denom += v * v }
        denom += 1e-12
        let lags = max(1, min(maxLag, n - 1))
        var r = [Double](repeating: 0, count: lags + 1)
        x.withUnsafeBufferPointer { xs in
            for lag in 0...lags {
                var s = 0.0
                var i = 0
                while i + lag < n {
                    s += xs[i] * xs[i + lag]
                    i += 1
                }
                r[lag] = s / denom
            }
        }
        return r
    }

    /// Linear interpolation into `r` at fractional index `x`; 0 outside.
    static func interp(_ r: [Double], _ x: Double) -> Double {
        if x < 0 || x > Double(r.count - 1) { return 0 }
        let i = Int(x)
        let f = x - Double(i)
        if i + 1 >= r.count { return r[i] }
        return r[i] * (1 - f) + r[i + 1] * f
    }

    /// np.interp(x, arange(n), p): clamps outside the samples.
    static func sampleClamped(_ p: [Double], _ x: Double) -> Double {
        let n = p.count
        if n == 0 { return 0 }
        if x <= 0 { return p[0] }
        if x >= Double(n - 1) { return p[n - 1] }
        let i = Int(x)
        let f = x - Double(i)
        return p[i] + (p[i + 1] - p[i]) * f
    }

    struct PitchCandidate {
        var lag: Double
        var score: Double
        var height: Double
    }

    /// Local maxima of the autocorrelation inside [lagLo, lagHi], refined to sub-pixel and scored
    /// by harmonic support (a true pitch repeats at 2x, 3x, 4x).
    static func pitchCandidates(_ acf: [Double], lagLo: Double, lagHi: Double, n: Int) -> [PitchCandidate] {
        let lo = max(2, Int(lagLo.rounded(.down)))
        let hi = min(acf.count - 2, Int(lagHi.rounded(.up)))
        var out: [PitchCandidate] = []
        if lo <= hi {
            for lag in lo...hi {
                guard acf[lag] >= acf[lag - 1], acf[lag] >= acf[lag + 1], acf[lag] > 0 else { continue }
                let a = acf[lag - 1], b = acf[lag], c = acf[lag + 1]
                let den = a - 2 * b + c
                let off = abs(den) > 1e-12 ? 0.5 * (a - c) / den : 0
                let L = Double(lag) + max(-0.5, min(0.5, off))
                var score = 0.0, weight = 0.0
                for m in 1...4 {
                    if Double(m) * L > min(Double(acf.count - 1), Double(n) / 2) { break }
                    score += interp(acf, Double(m) * L) / Double(m).squareRoot()
                    weight += 1 / Double(m).squareRoot()
                }
                if weight > 0 { out.append(PitchCandidate(lag: L, score: score / weight, height: interp(acf, L))) }
            }
        }
        return stableSortedDescending(out) { $0.score }
    }

    // MARK: - Boundary tracking

    /// One boundary per pitch along the whole profile, placed on strong evidence (dynamic
    /// programming as in Ellis 2007 beat tracking). A hidden line is bridged on weak evidence.
    static func trackBoundaries(_ o: [Double], pitch: Double, lambda: Double, minSpacing: Double, maxSpacing: Double) -> [Int] {
        let n = o.count
        guard n > 0, pitch > 0 else { return [] }
        var C = o
        var P = [Int](repeating: -1, count: n)
        let loOff = max(1, pyRound(minSpacing * pitch))
        let hiOff = max(loOff, pyRound(maxSpacing * pitch))
        let offs = Array(loOff...hiOff)
        let pen = offs.map { lambda * pow(log(Double($0) / pitch), 2) }
        if loOff < n {
            for y in loOff..<n {
                var best = -Double.infinity
                var bestP = -1
                for k in 0..<offs.count {
                    let p = y - offs[k]
                    if p < 0 { break }
                    let c = C[p] - pen[k]
                    if c > best { best = c; bestP = p }
                }
                C[y] = o[y] + best
                P[y] = bestP
            }
        }
        let tail = max(1, min(n, pyRound(pitch)))
        var end = n - tail
        for i in (n - tail)..<n where C[i] > C[end] { end = i }
        var beats = [end]
        while let last = beats.last, P[last] >= 0 { beats.append(P[last]) }
        return beats.reversed()
    }

    static func salience(_ o: [Double], _ beats: [Int]) -> [Double] {
        beats.map { b in
            let lo = max(0, b - 1), hi = min(o.count, b + 2)
            var m = -Double.infinity
            if lo < hi { for i in lo..<hi { m = max(m, o[i]) } }
            return m.isFinite ? m : 0
        }
    }

    static func interiorPeaks(_ o: [Double], _ beats: [Int]) -> [Double] {
        guard beats.count >= 2 else { return [] }
        var out: [Double] = []
        out.reserveCapacity(beats.count - 1)
        for i in 0..<(beats.count - 1) {
            let a = beats[i], b = beats[i + 1]
            let m = Int((0.2 * Double(b - a)).rounded(.up))
            let lo = max(0, a + m + 1), hi = min(o.count, b - m)
            if lo < hi {
                var mx = -Double.infinity
                for j in lo..<hi { mx = max(mx, o[j]) }
                out.append(mx)
            } else {
                out.append(0)
            }
        }
        return out
    }

    /// How much stronger the tracked boundaries are than the strongest line inside the sheets.
    /// At the true pitch every boundary is a seam; at half the pitch half of them sit on ply
    /// lines; at twice the pitch every other seam sits inside a slot.
    static func boundaryContrast(_ o: [Double], _ beats: [Int]) -> Double {
        guard beats.count >= 4 else { return 0 }
        let sal = salience(o, beats)
        let inner = interiorPeaks(o, beats)
        return percentile(sal, 25) / (percentile(inner, 75) + 1e-9)
    }

    // MARK: - Slots

    /// Every slot between consecutive boundaries resampled to `length` samples.
    static func slotMatrix(_ p: [Double], _ beats: [Double], length: Int) -> [[Double]] {
        guard beats.count >= 2 else { return [] }
        var rows: [[Double]] = []
        rows.reserveCapacity(beats.count - 1)
        for i in 0..<(beats.count - 1) {
            let a = beats[i], b = beats[i + 1]
            var row = [Double](repeating: 0, count: length)
            for j in 0..<length {
                row[j] = sampleClamped(p, a + (Double(j) + 0.5) * (b - a) / Double(length))
            }
            rows.append(row)
        }
        return rows
    }

    /// Correlation of every row with the template.
    static func corrRows(_ rows: [[Double]], _ t: [Double]) -> [Double] {
        let tm = mean(t)
        let tc = t.map { $0 - tm }
        var tn = 0.0
        for v in tc { tn += v * v }
        tn = tn.squareRoot() + 1e-12
        return rows.map { row in
            let rm = mean(row)
            var dot = 0.0, rn = 0.0
            for j in 0..<row.count {
                let v = row[j] - rm
                dot += v * tc[j]
                rn += v * v
            }
            return dot / ((rn.squareRoot() + 1e-12) * tn)
        }
    }

    /// Column-wise median of the selected rows.
    static func columnMedian(_ rows: [[Double]], where keep: [Bool]) -> [Double] {
        let chosen = zip(rows, keep).filter { $0.1 }.map { $0.0 }
        guard let first = chosen.first else { return [] }
        return (0..<first.count).map { j in median(chosen.map { $0[j] }) }
    }

    static func runs(_ flags: [Bool]) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        var i = 0
        let n = flags.count
        while i < n {
            if flags[i] {
                var j = i
                while j + 1 < n && flags[j + 1] { j += 1 }
                out.append((i, j))
                i = j + 1
            } else {
                i += 1
            }
        }
        return out
    }

    /// Shift (rows) that best aligns evidence `e` with `ref`.
    static func stripOffset(_ ref: [Double], _ e: [Double], maxShift: Int) -> Int {
        let n = ref.count
        var best = -Double.greatestFiniteMagnitude
        var bestShift = 0
        for s in -maxShift...maxShift {
            let a0 = max(0, s), a1 = min(n, n + s)
            var v = 0.0
            if a0 < a1 { for i in a0..<a1 { v += ref[i] * e[i - s] } }
            if v > best { best = v; bestShift = s }
        }
        return bestShift
    }

    /// Shifts a sequence by `off` places (positive: later), filling with zeros.
    static func shifted(_ e: [Double], by off: Int) -> [Double] {
        let n = e.count
        var out = [Double](repeating: 0, count: n)
        if off >= 0 {
            if off < n { for i in off..<n { out[i] = e[i - off] } }
        } else {
            let k = -off
            if k < n { for i in 0..<(n - k) { out[i] = e[i + k] } }
        }
        return out
    }

    /// Most likely sheet / not-sheet labelling: emission `llr` for a sheet, 0 for not; every
    /// change of state costs `switchCost`. Long runs win over flicker.
    static func viterbiSheets(_ llr: [Double], switchCost: Double) -> [Bool] {
        let n = llr.count
        guard n > 0 else { return [] }
        var s0 = [Double](repeating: 0, count: n), s1 = s0
        var b0 = [Int](repeating: 0, count: n), b1 = b0
        s0[0] = 0
        s1[0] = llr[0]
        if n > 1 {
            for i in 1..<n {
                // state 0 (not a sheet)
                let stay0 = s0[i - 1], move0 = s1[i - 1] - switchCost
                if stay0 >= move0 { s0[i] = stay0; b0[i] = 0 } else { s0[i] = move0; b0[i] = 1 }
                // state 1 (a sheet)
                let stay1 = s1[i - 1], move1 = s0[i - 1] - switchCost
                if stay1 >= move1 { s1[i] = stay1 + llr[i]; b1[i] = 1 } else { s1[i] = move1 + llr[i]; b1[i] = 0 }
            }
        }
        var out = [Bool](repeating: false, count: n)
        var st = s1[n - 1] > s0[n - 1] ? 1 : 0
        var i = n - 1
        while i >= 0 {
            out[i] = st == 1
            st = st == 1 ? b1[i] : b0[i]
            i -= 1
        }
        return out
    }
}

/// Deterministic random numbers (SplitMix64): the same seed gives the same plane fit and the
/// same synthetic test stacks on every device.
struct StackRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }

    mutating func uniform(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * uniform() }

    mutating func int(below n: Int) -> Int { n <= 1 ? 0 : Int(next() % UInt64(n)) }

    /// Standard normal (Box-Muller).
    mutating func normal() -> Double {
        let u1 = max(uniform(), 1e-12), u2 = uniform()
        return (-2 * log(u1)).squareRoot() * cos(2 * Double.pi * u2)
    }
}
