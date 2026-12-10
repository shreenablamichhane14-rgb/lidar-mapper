import Foundation

/// The straightened stack face built up while the phone moves along the stack: rows run along
/// the stacking axis in world space, columns along the sheet edges. Stored in chunks of rows so
/// the sweep can grow in either direction.
final class SweepMosaic {
    let cols: Int
    let chunkRows = 256

    final class Chunk {
        var y: [Float], cb: [Float], cr: [Float], w: [Float]
        var faceVotes: [Float], offVotes: [Float], floorVotes: [Float]
        init(rows: Int, cols: Int) {
            y = [Float](repeating: 0, count: rows * cols)
            cb = y; cr = y; w = y
            faceVotes = [Float](repeating: 0, count: rows)
            offVotes = faceVotes; floorVotes = faceVotes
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

    func vote(_ row: Int, face: Float = 0, off: Float = 0, floor: Float = 0) {
        let (c, r) = chunk(for: row)
        c.faceVotes[r] += face
        c.offVotes[r] += off
        c.floorVotes[r] += floor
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

    enum RowState: UInt8 { case none = 0, face, off, floor }

    func state(_ row: Int) -> RowState {
        let k = Int((Double(row) / Double(chunkRows)).rounded(.down))
        guard let c = chunks[k] else { return .none }
        let r = row - k * chunkRows
        return Self.state(face: c.faceVotes[r], off: c.offVotes[r], floor: c.floorVotes[r])
    }

    /// LiDAR decides whether a row is the stack face; the floor plane only names rows that are
    /// already off the face (ARKit's floor height can be a centimetre out, and the bottom sheets
    /// must not be lost to it).
    static func state(face f: Float, off o: Float, floor fl: Float) -> RowState {
        if f == 0 && o == 0 { return fl > 0 ? .floor : .none }
        if o > f { return fl > 0 ? .floor : .off }
        return .face
    }

    struct Face {
        var luma: FloatImage
        var cb: FloatImage
        var cr: FloatImage
        var onFace: [Bool]?
        var firstRow: Int
    }

    /// The face as images (NaN where nothing was seen) with the per-row on-face flags.
    func build() -> Face? {
        guard !isEmpty else { return nil }
        let rows = rowMax - rowMin + 1
        var y = [Float](repeating: .nan, count: rows * cols)
        var cb = y, cr = y
        var on = [Bool](repeating: true, count: rows)
        var voted = 0, faceRows = 0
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
            let st = Self.state(face: c.faceVotes[r], off: c.offVotes[r], floor: c.floorVotes[r])
            if st != .none { voted += 1 }
            if st == .face { faceRows += 1 }
            on[j] = st == .face || st == .none
        }
        // Glass and mirror edges can defeat the LiDAR: when it saw the face on too few rows, the
        // mask would hide the stack itself, so the counter goes by the picture alone.
        let trusted = voted * 2 >= rows && faceRows * 4 >= voted
        return Face(luma: FloatImage(width: cols, height: rows, pixels: y), cb: FloatImage(width: cols, height: rows, pixels: cb),
                    cr: FloatImage(width: cols, height: rows, pixels: cr), onFace: trusted ? on : nil, firstRow: rowMin)
    }
}
