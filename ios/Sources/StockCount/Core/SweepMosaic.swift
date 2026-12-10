import Foundation

/// The straightened stack face built up while the phone moves along the stack: rows run along
/// the stacking axis in world space, columns along the sheet edges. Stored in chunks of rows so
/// the sweep can grow in either direction.
final class SweepMosaic {
    let cols: Int
    let chunkRows = 256

    final class Chunk {
        var y: [Float], cb: [Float], cr: [Float], w: [Float]
        /// The LiDAR probes of each row, counted by what they showed of the stack plane.
        var votes: [SweepRows.Votes]
        init(rows: Int, cols: Int) {
            y = [Float](repeating: 0, count: rows * cols)
            cb = y; cr = y; w = y
            votes = [SweepRows.Votes](repeating: SweepRows.Votes(), count: rows)
        }
    }

    private(set) var chunks: [Int: Chunk] = [:]
    private(set) var rowMin = Int.max
    private(set) var rowMax = Int.min

    init(cols: Int) { self.cols = cols }

    var isEmpty: Bool { rowMin > rowMax }

    @inline(__always)
    private func chunk(for row: Int) -> (Chunk, Int) {
        let k = Int((Double(row) / Double(chunkRows)).rounded(.down))
        let local = row - k * chunkRows
        if let c = chunks[k] { return (c, local) }
        let c = Chunk(rows: chunkRows, cols: cols)
        chunks[k] = c
        return (c, local)
    }

    /// Adds one sampled row (NaN entries are skipped).
    func addRow(_ row: Int, y: [Float], cb: [Float], cr: [Float], weight: Float) {
        guard weight > 0 else { return }
        let (c, r) = chunk(for: row)
        let base = r * cols
        var any = false
        for i in 0..<cols where y[i].isFinite {
            c.y[base + i] += weight * y[i]
            c.cb[base + i] += weight * cb[i]
            c.cr[base + i] += weight * cr[i]
            c.w[base + i] += weight
            any = true
        }
        if any {
            rowMin = min(rowMin, row)
            rowMax = max(rowMax, row)
        }
    }

    /// Adds the LiDAR probes of one frame to a row.
    func vote(_ row: Int, _ votes: SweepRows.Votes) {
        let (c, r) = chunk(for: row)
        c.votes[r].add(votes)
    }

    /// Mean luma of a row over a column range, nil where nothing was added.
    func rowMean(_ row: Int, cols range: Range<Int>) -> Double? {
        let k = Int((Double(row) / Double(chunkRows)).rounded(.down))
        guard let c = chunks[k] else { return nil }
        let base = (row - k * chunkRows) * cols
        var s = 0.0, n = 0.0
        for i in range where c.w[base + i] > 0 {
            s += Double(c.y[base + i] / c.w[base + i])
            n += 1
        }
        return n > 0 ? s / n : nil
    }

    /// What each row from rowMin to rowMax shows of the stack plane by its LiDAR probes, and
    /// whether any of them lay at floor level. What that makes of the row (stack, off it, floor,
    /// waiting) depends on its neighbours: SweepRows.resolve.
    func rowKinds() -> (kinds: [SweepRows.Kind], floor: [Bool]) {
        guard !isEmpty else { return ([], []) }
        let rows = rowMax - rowMin + 1
        var kinds = [SweepRows.Kind](repeating: .unseen, count: rows)
        var floor = [Bool](repeating: false, count: rows)
        for j in 0..<rows {
            let row = rowMin + j
            let k = Int((Double(row) / Double(chunkRows)).rounded(.down))
            guard let c = chunks[k] else { continue }
            let v = c.votes[row - k * chunkRows]
            kinds[j] = SweepRows.rowKind(v)
            floor[j] = v.floor > 0
        }
        return (kinds, floor)
    }

    struct Face {
        var luma: FloatImage
        var cb: FloatImage
        var cr: FloatImage
        /// The rows the counter may count on (SweepRows.counterRows); nil when the LiDAR saw too
        /// little of the face to be trusted.
        var onFace: [Bool]?
        var firstRow: Int
        var kinds: [SweepRows.Kind]
        var floor: [Bool]
        var states: [SweepRows.State]
    }

    /// The face as images (NaN where nothing was seen) with the rows the counter may count on.
    /// `softRows`: how far a LiDAR edge is soft at the distance of this sweep (SweepRows.softRows).
    func build(softRows: Int = 0) -> Face? {
        guard !isEmpty else { return nil }
        let rows = rowMax - rowMin + 1
        var y = [Float](repeating: .nan, count: rows * cols)
        var cb = y, cr = y
        for j in 0..<rows {
            let row = rowMin + j
            let k = Int((Double(row) / Double(chunkRows)).rounded(.down))
            guard let c = chunks[k] else { continue }
            let r = row - k * chunkRows
            let base = r * cols
            for i in 0..<cols where c.w[base + i] > 0 {
                let w = c.w[base + i]
                y[j * cols + i] = c.y[base + i] / w
                cb[j * cols + i] = c.cb[base + i] / w
                cr[j * cols + i] = c.cr[base + i] / w
            }
        }
        let seen = rowKinds()
        let states = SweepRows.resolve(kinds: seen.kinds, floor: seen.floor)
        let on = SweepRows.counterRows(states: states, kinds: seen.kinds, soft: softRows)
        return Face(luma: FloatImage(width: cols, height: rows, pixels: y), cb: FloatImage(width: cols, height: rows, pixels: cb),
                    cr: FloatImage(width: cols, height: rows, pixels: cr), onFace: on, firstRow: rowMin,
                    kinds: seen.kinds, floor: seen.floor, states: states)
    }
}
