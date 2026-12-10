import Foundation

/// Checks of the stock counter that run on the phone (Diagnostics) and in CI: synthetic stacks
/// with known counts (the same stacks as tools/stockcount/selftest_proto.py), the sheet
/// direction search on a tilted pattern, the sweep mosaic and the stocktake totals. Returns
/// the failures; empty means everything passed.
enum StockSelfTest {
    /// A straightened stack face: background above, `sheets` sheets of `pitch` rows with dark
    /// seams (plywood also shows its plies), a darker floor below, light noise.
    static func face(_ material: StockMaterial, sheets: Int, pitch: Double, width: Int = 160,
                     top: Int = 60, bottom: Int = 60, seed: UInt64 = 1) -> FloatImage {
        var rng = StackRandom(seed: seed)
        let rows = Int(Double(top) + Double(sheets) * pitch + Double(bottom))
        let base: Double, depth: Double
        switch material {
        case .plywood: base = 0.62; depth = 0.25
        case .glass: base = 0.55; depth = 0.18
        default: base = 0.45; depth = 0.22
        }
        let end = Double(top) + Double(sheets) * pitch
        var px = [Float](repeating: 0, count: rows * width)
        for j in 0..<rows {
            let y = Double(j) + 0.5
            var v: Double
            if y < Double(top) {
                v = 0.80
            } else if y >= end {
                v = 0.30 + 0.04 * cos(2 * .pi * y / 37.0)
            } else {
                let rel = (y - Double(top)) / pitch
                let frac = rel - rel.rounded(.down)
                v = base
                if material == .plywood { v += 0.05 * cos(2 * .pi * frac * 5) }
                let d = min(frac, 1 - frac) * pitch / 0.8
                v -= depth * exp(-0.5 * d * d)
            }
            for i in 0..<width { px[j * width + i] = Float(v + 0.012 * rng.normal()) }
        }
        return FloatImage(width: width, height: rows, pixels: px)
    }

    static func run() -> [String] {
        var failures: [String] = []

        // 1. Counting: known stacks, with and without the thickness given.
        let sY = 0.4
        let cases: [(StockMaterial, Int, Double, Bool)] = [
            (.plywood, 24, 14.0, true), (.glass, 30, 9.0, true), (.mirror, 18, 10.0, false), (.plywood, 40, 12.0, false),
        ]
        for (m, n, pitch, known) in cases {
            let img = face(m, sheets: n, pitch: pitch)
            let c = StackAnalyzer.analyze(StackAnalyzer.Input(face: img, cb: nil, cr: nil, sY: sY, sX: 1.0, material: m,
                                                              knownThickness: known ? pitch * sY : nil, catalog: nil, onFace: nil))
            if c.count != n {
                failures.append("\(m.rawValue) \(n) sheets (\(known ? "thickness given" : "auto")): counted \(c.count)")
            }
            if abs(c.thicknessMM - pitch * sY) > 0.25 {
                failures.append("\(m.rawValue) \(n) sheets: thickness \(String(format: "%.2f", c.thicknessMM)) mm, expected \(pitch * sY)")
            }
        }

        // 2. A LiDAR mask that hides the rows below the stack must not change the count.
        do {
            let n = 20, pitch = 12.0
            let img = face(.glass, sheets: n, pitch: pitch, seed: 5)
            var mask = [Bool](repeating: true, count: img.height)
            let floorStart = Int(60 + Double(n) * pitch) + 3
            for r in floorStart..<img.height { mask[r] = false }
            let c = StackAnalyzer.analyze(StackAnalyzer.Input(face: img, cb: nil, cr: nil, sY: sY, sX: 1.0, material: .glass,
                                                              knownThickness: nil, catalog: nil, onFace: mask))
            if c.count != n { failures.append("glass with floor mask: counted \(c.count), expected \(n)") }
        }

        // 3. Sheet direction: lines tilted by 8 degrees.
        do {
            let w = 320, h = 240, tilt = 8.0 * .pi / 180, pitch = 10.0
            var rng = StackRandom(seed: 3)
            var px = [Float](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    let across = -Double(x) * sin(tilt) + Double(y) * cos(tilt)
                    let frac = (across / pitch) - (across / pitch).rounded(.down)
                    let d = min(frac, 1 - frac) * pitch / 0.9
                    px[y * w + x] = Float(0.6 - 0.25 * exp(-0.5 * d * d) + 0.01 * rng.normal())
                }
            }
            let img = FloatImage(width: w, height: h, pixels: px)
            let e = StackGeometry.edgeDirection(img, roi: StackRect(x0: 0, y0: 0, x1: Double(w), y1: Double(h)), lagPx: 6...14)
            let err = abs(e.direction.x * sin(tilt) - e.direction.y * cos(tilt))
            if err > sin(0.5 * .pi / 180) {
                failures.append("direction: got (\(String(format: "%.3f", e.direction.x)), \(String(format: "%.3f", e.direction.y))), expected 8 degree lines")
            }
        }

        // 4. Sweep mosaic: rows in both directions, averaging and the on-face flags.
        do {
            let mo = SweepMosaic(cols: 4)
            mo.addRow(-3, y: [0.2, 0.2, .nan, 0.2], cb: [0, 0, 0, 0], cr: [0, 0, 0, 0], weight: 1)
            mo.addRow(-3, y: [0.4, 0.4, 0.4, 0.4], cb: [0, 0, 0, 0], cr: [0, 0, 0, 0], weight: 1)
            mo.addRow(300, y: [0.5, 0.5, 0.5, 0.5], cb: [0, 0, 0, 0], cr: [0, 0, 0, 0], weight: 2)
            for r in -3...300 { mo.vote(r, face: r < 200 ? 2 : 0, off: r < 200 ? 0 : 2) }
            if let f = mo.build() {
                if f.luma.height != 304 || f.firstRow != -3 { failures.append("mosaic size \(f.luma.height) from \(f.firstRow)") }
                if abs(f.luma[0, 0] - 0.3) > 1e-5 || abs(f.luma[2, 0] - 0.4) > 1e-5 { failures.append("mosaic averaging wrong") }
                if !f.luma[0, 1].isNaN { failures.append("mosaic gap should be empty") }
                if f.onFace?[0] != true || f.onFace?[303] != false { failures.append("mosaic on-face flags wrong") }
            } else {
                failures.append("mosaic did not build")
            }
        }

        // 5. Stocktake totals in pieces and square feet.
        do {
            var s = Stocktake(name: "test")
            let size = SheetSize(widthFt: 8, lengthFt: 4)
            s.items.append(StockItem(material: .plywood, thicknessMM: 18, size: size, count: 30, method: "photo", confidence: .high, adjusted: false))
            s.items.append(StockItem(material: .plywood, thicknessMM: 18, size: size, count: 12, method: "sweep", confidence: .medium, adjusted: true))
            s.items.append(StockItem(material: .glass, thicknessMM: 5, size: nil, count: 7, method: "manual", confidence: .high, adjusted: false))
            let t = s.totals
            let ply = t.first { $0.material == .plywood }
            if t.count != 2 || ply?.pieces != 42 || abs((ply?.squareFeet ?? 0) - 1344) > 1e-9 {
                failures.append("totals wrong: \(t.map { "\($0.material.rawValue) \($0.pieces) \($0.squareFeet)" })")
            }
        }
        return failures
    }
}
