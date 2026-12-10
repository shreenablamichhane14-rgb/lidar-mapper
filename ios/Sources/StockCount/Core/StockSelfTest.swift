import Foundation

/// Checks of the stock counter that run on the phone (Diagnostics) and in CI: synthetic stacks
/// with known counts (the same stacks as tools/stockcount/selftest_proto.py), the sheet
/// direction search on a tilted pattern, the sweep mosaic and its row rules, and the stocktake
/// totals. Returns the failures; empty means everything passed.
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

        // 2b. A short stack in a tall picture: wall above, floor below, the LiDAR marks the face.
        // The pitch must come from the face (it once read 4 sheets of 17.5 mm here).
        do {
            let n = 14, pitch = 9.0, top = 40, bottom = 30
            let img = face(.glass, sheets: n, pitch: pitch, width: 120, top: top, bottom: bottom, seed: 7)
            let end = top + Int(Double(n) * pitch)
            let mask = (0..<img.height).map { $0 >= top && $0 < end }
            let c = StackAnalyzer.analyze(StackAnalyzer.Input(face: img, cb: nil, cr: nil, sY: 5 / pitch, sX: 0.5, material: .glass,
                                                              knownThickness: nil, catalog: nil, onFace: mask, pitchRows: mask))
            if c.count != n || abs(c.thicknessMM - 5) > 0.3 {
                failures.append("short glass stack in a tall picture: counted \(c.count) of \(String(format: "%.1f", c.thicknessMM)) mm, expected \(n) of 5 mm")
            }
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
            for r in -3...300 { mo.vote(r, SweepRows.Votes(sure: r < 200 ? 2 : 0, behind: r < 200 ? 0 : 2)) }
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
        // 6. The LiDAR fill, the stack rows per slot and the count along single lines.
        failures += counterChecks()
        failures += sampleChecks()
        // 7. The plane fit of a photo on a low pile that stands on a floor.
        failures += planeChecks()
        // 8. The rows of a close-up sweep: sheets out of line, the ends of the stack, the rest test.
        failures += sweepRowChecks()
        return failures
    }

    /// The rows of a close-up sweep (SweepRows): probes, rows, sheets that sit back or stand
    /// proud, the ends of the stack, the rows handed to the counter and the rest test.
    /// tools/stockcount/sweeprows.py checks the same cases.
    static func sweepRowChecks() -> [String] {
        var failures: [String] = []
        func expect(_ name: String, _ got: String, _ want: String) {
            if got != want { failures.append("sweep rows, \(name): got \(got), expected \(want)") }
        }
        func res(_ kinds: String, _ floor: String? = nil) -> String {
            let k = SweepRows.kinds(kinds)
            var f = [Bool](repeating: false, count: k.count)
            if let floor { f = floor.map { $0 == "1" } }
            return SweepRows.text(SweepRows.resolve(kinds: k, floor: f))
        }
        func rows(_ kinds: String, _ soft: Int) -> String {
            let k = SweepRows.kinds(kinds)
            let st = SweepRows.resolve(kinds: k, floor: [Bool](repeating: false, count: k.count))
            return SweepRows.bits(SweepRows.counterRows(states: st, kinds: k, soft: soft))
        }
        func ends(_ parts: [(SweepRows.State, Int)], take: Int? = nil) -> String {
            var st: [SweepRows.State] = []
            for (s, n) in parts { st += [SweepRows.State](repeating: s, count: n) }
            if let take { st = Array(st.prefix(take)) }
            let e = SweepRows.stackEnds(states: st, sYmm: 1.0)
            return "\(e.top) \(e.bottom) \(e.floor) \(e.first) \(e.last)"
        }

        // Probes: 0.3 m away the tolerance is 8 mm.
        let probes: [(String, Double, Double, SweepRows.Kind)] = [
            ("flush", 0.005, 0.3, .sure), ("a little back", 0.02, 0.3, .sure), ("proud", -0.03, 0.3, .proud),
            ("deep", 0.04, 0.3, .deep), ("near", -0.2, 0.3, .near), ("behind", 0.2, 0.3, .behind),
            ("tolerance grows with distance", -0.012, 1.0, .sure),
        ]
        for (name, delta, depth, want) in probes {
            let got = SweepRows.probeKind(delta: delta, planeDepth: depth)
            if got != want { failures.append("sweep rows, probe \(name): got \(got), expected \(want)") }
        }
        // Rows from their votes: sure, proud, deep, near, behind.
        let votes: [(String, [Float], SweepRows.Kind)] = [
            ("sure", [2, 1, 0, 0, 1], .sure), ("proud", [1, 2, 0, 0, 1], .proud), ("deep", [0, 1, 2, 0, 1], .deep),
            ("near", [0, 1, 0, 2, 1], .near), ("behind", [0, 0, 1, 0, 3], .behind), ("unseen", [0, 0, 0, 0, 0], .unseen),
        ]
        for (name, v, want) in votes {
            let got = SweepRows.rowKind(SweepRows.Votes(sure: v[0], proud: v[1], deep: v[2], near: v[3], behind: v[4]))
            if got != want { failures.append("sweep rows, row \(name): got \(got), expected \(want)") }
        }

        // A pile with sheets that sit back and sheets that stand proud, the wall above, air below.
        expect("sheets out of line inside the pile", res("xxxssddssppssxxx"), "oooFFFFFFFFFFooo")
        // The top sheet proud under open air is stack; set back deep it has stack on one side only.
        expect("top sheet proud", res("xxppssss"), "ooFFFFFF")
        expect("top sheet set back deep", res("xxddssss"), "ooooFFFF")
        // Rows out of line at the end of what was swept wait for what comes next.
        expect("proud rows at the end of the sweep", res("ssssppp"), "FFFFppp")
        expect("deep rows at the end of the sweep", res("ssssdd"), "FFFFpp")
        expect("unseen rows beside a proud run", res("sspp--ss"), "FFpp..FF")
        // The floor in front of the stack: proud rows that run on to rows nearer still.
        expect("floor without a floor plane", res("xxssssppppnn"), "ooFFFFoooooo")
        // The floor plane names proud and near rows, never a row flush with the face,
        expect("floor plane", res("xxsssssppn", "0000001111"), "ooFFFFFLLL")
        // and never a row where the LiDAR sees a surface behind the plane.
        expect("floor plane against the LiDAR", res("ssddss", "111111"), "FFFFFF")
        // Something proud of the plane away from the stack.
        expect("proud away from the stack", res("xxppxx"), "oooooo")
        // A deep run beside a proud run that joined.
        expect("deep beside proud", res("ssddppss"), "FFFFFFFF")

        // Ends, 1 mm rows. A 25 mm gap inside the pile does not end it; 40 mm of air past each end does.
        let gap: [(SweepRows.State, Int)] = [(.off, 40), (.face, 60), (.off, 25), (.face, 80), (.off, 40)]
        expect("ends of a pile with a gap", ends(gap), "true true false 40 204")
        // The sweep has not gone far enough past the bottom end.
        expect("bottom end not passed yet", ends(gap, take: 215), "true false false 40 204")
        // A gap wider than the join: two piles, the longer one is taken.
        expect("two piles", ends([(.off, 40), (.face, 60), (.off, 45), (.face, 80), (.off, 40)]), "true true false 145 224")
        // The floor ends a pile at once.
        expect("floor at the bottom", ends([(.off, 40), (.face, 100), (.floor, 5)]), "true true true 40 139")
        // Rows that wait are no proof of an end.
        expect("pending rows past the bottom", ends([(.off, 40), (.face, 100), (.pending, 40)]), "true false false 40 139")
        // Too little face among the voted rows: the LiDAR is not trusted.
        expect("LiDAR blind", ends([(.off, 400), (.face, 60), (.off, 40)]), "false false false -1 -1")

        // The counter's rows: three soft rows at each end that faces air, none into the floor.
        expect("soft ends", rows("xxxxxssssssssssssssssxxxxx", 3), "00111111111111111111111100")
        expect("no soft end into the floor", rows("xxxxxsssssssssssssssspppnn", 3), "00111111111111111111100000")
        expect("unseen rows count as stack", rows("----ssssss--xxxxxxxx", 2), "11111111111100000000")
        expect("too few rows voted", rows("--------------ssssxx", 2), "-")
        expect("too little face", rows("xxxxxxxxxxxxxxxxssxx", 2), "-")
        expect("soft rows at 0.59 m", "\(SweepRows.softRows(distance: 0.59, sYmm: 0.35))", "42")
        expect("soft rows at 0.2 m", "\(SweepRows.softRows(distance: 0.2, sYmm: 0.2))", "40")

        // Rest: five samples half a second apart.
        let t: [Double] = [0.0, 0.5, 1.0, 1.5, 2.0]
        expect("still moving", "\(SweepRows.rested(times: t, positionsMM: [0, 40, 80, 82, 85], now: 2.0))", "false")
        expect("at rest", "\(SweepRows.rested(times: t, positionsMM: [0, 80, 82, 85, 84], now: 2.0))", "true")
        expect("too little history", "\(SweepRows.rested(times: [1.0, 1.5, 2.0], positionsMM: [82, 85, 84], now: 2.0))", "false")
        expect("no samples", "\(SweepRows.rested(times: [], positionsMM: [], now: 2.0))", "false")

        let floorFlags: [Bool] = [false, false, false, false, false, true, true, true, true, true]
        expect("run lengths", SweepRows.runLengths(kinds: SweepRows.kinds("xxxsspp--n"), floor: floorFlags), "x3 s2 P2 =2 N1")
        return failures
    }

    /// A pile 0.2 m high on a floor, as the LiDAR sees it: 64 x 48 depth pixels, the floor
    /// 0.25 m below the camera, the pile's face 1 m away in rows 26 to 35 and columns 20 to 43.
    /// Most LiDAR points of the box lie on the floor, so the plain fit takes the floor; with the
    /// tilt limit of a photo it takes the pile's face. tools/stockcount/selftest_proto.py checks
    /// the same scene.
    static func planeChecks() -> [String] {
        var failures: [String] = []
        let w = 64, h = 48
        var depth = [Float](repeating: 0, count: w * h)
        for v in 26..<h {
            let ground = Float(0.25 * 50 / (Double(v) + 0.5 - 24))
            for u in 0..<w {
                let onPile = v < 36 && u >= 20 && u < 44
                depth[v * w + u] = onPile ? Float(1.0) : ground
            }
        }
        let image = DepthImage(width: w, height: h, depth: depth, confidence: nil)
        let K = CameraIntrinsics(fx: 50, fy: 50, cx: 32, cy: 24)
        let box = StackRect(x0: 12, y0: 24, x1: 52, y1: 48)
        let plain = StackGeometry.planeFromDepth(image, intrinsics: K, roi: box)
        if !plain.fromDepth || abs(plain.normal.y) <= 0.99 {
            failures.append("plane without a tilt limit: normal \(plain.normal), expected the floor")
        }
        let limited = StackGeometry.planeFromDepth(image, intrinsics: K, roi: box,
                                                   maxTiltDeg: StackGeometry.Tuning.planeMaxTiltDeg)
        if !limited.fromDepth || abs(limited.normal.z) <= 0.99 || abs(limited.d - 1.0) >= 0.01 {
            failures.append("plane with the tilt limit: normal \(limited.normal), d \(limited.d), expected the pile's face 1 m away")
        }
        // Thin sheets need the phone closer: 3 mm sheets at six photo pixels each give 1.4 m.
        let reach = StackGeometry.maxPhotoDistance(thicknessMM: 3)
        if abs(reach - 1.4) > 1e-6 { failures.append("photo distance for 3 mm sheets: \(reach) m, expected 1.4") }
        return failures
    }

    /// The LiDAR fill, the stack rows per slot and the count along single lines, on fixed inputs.
    /// The expected answers come from the Python reference: tools/stockcount/selftest_proto.py
    /// checks the same tables.
    static func counterChecks() -> [String] {
        var failures: [String] = []
        func bits(_ s: String) -> [Bool] { s.map { $0 == "1" } }
        func text(_ a: [Bool]) -> String {
            var s = ""
            for v in a { s += (v ? "1" : "0") }
            return s
        }

        // fillStack. One character per slot in the counted sheets and in the slots on the stack,
        // one per boundary in the clear seams (one more than the slots).
        let fills: [(String, String, String, String, String)] = [
            // Sheets counted in the middle of the stack, clear seams at both ends: filled to the ends.
            ("to the ends", "0000001101000000", "11111011111101111", "0011111111111100", "0011111111111100"),
            // The same with a beam flush with the face below (no seams): the fill stops before it.
            ("seamless tail", "0000001101000000", "11111011111101100", "0011111111111110", "0011111111111100"),
            // The stack plane runs on to the last slot below: no end is in sight there, nothing is added that way.
            ("runs to the edge", "0000001101000000", "11111011111101100", "0011111111111111", "0011111111000000"),
            // The count covers 8 of the 10 slots on the stack already: nothing is added.
            ("covered", "0001111111100000", "11111111111111111", "0011111111110000", "0001111111100000"),
            // No sheet counted at all: nothing is added.
            ("nothing counted", "0000000000000000", "11111111111111111", "0011111111111100", "0000000000000000"),
            // One hidden seam above is crossed; below, the stack ends with the last counted sheet.
            ("hidden seam", "0000001110000000", "11110111111111111", "0001111110000000", "0001111110000000"),
            // A spacer between two bundles: on the stack, between sheets, but no seam shows in it.
            ("spacer", "0011100000111000", "11111100001111111", "0011111111111000", "0011100000111000"),
            // Sheets in shadow between two bundles: half of their seams show, so they count.
            ("sheets in shadow", "0011100000111000", "11111101011111111", "0011111111111000", "0011111111111000"),
        ]
        for (name, sheets, seams, onStack, want) in fills {
            let got = text(StackAnalyzer.fillStack(bits(sheets), strong: bits(seams), on: bits(onStack)))
            if got != want { failures.append("fill \(name): \(got), expected \(want)") }
        }

        // slotsOnStack: 20 rows; the boundaries need rounding (4.5 goes to 4, 12.5 to 12) and
        // clamping. Slot 1 is exactly half on the stack and counts, slot 3 is a quarter on it and
        // does not, the last slot lies below the picture.
        let slotBeats: [Double] = [-2, 4.5, 8, 12.5, 16, 23, 27]
        let slotsOn = text(StackAnalyzer.slotsOnStack(beats: slotBeats, stackRows: bits("00001100111110001110")))
        if slotsOn != "011010" { failures.append("slots on stack: \(slotsOn), expected 011010") }

        // lineVote: lines that agree within one sheet, no majority, a full tie (the smaller count
        // wins), a tie settled by the count more lines give exactly, and no lines at all.
        let votes: [([Int], [Int]?)] = [
            ([12, 12, 13, 12, 0, 11, 12, 12], [12, 7]),
            ([10, 10, 14, 18, 22, 26], nil),
            ([10, 10, 11, 11], [10, 4]),
            ([10, 11, 11], [11, 3]),
            ([], nil),
        ]
        for (counts, want) in votes {
            let got = StackAnalyzer.lineVote(counts).map { [$0.count, $0.agree] }
            if got != want {
                failures.append("line vote \(counts): \(String(describing: got)), expected \(String(describing: want))")
            }
        }

        // voteColumns: a wide face gives the full number of lines, each 44 columns (half a line
        // is 22.5 columns, rounded to 22); a narrow face gets one line per 4 columns.
        let wide: [[Int]] = [[3, 47], [53, 97], [103, 147], [153, 197], [203, 247], [253, 297],
                             [303, 347], [353, 397], [403, 447], [453, 497], [503, 547], [553, 597]]
        let narrow: [[Int]] = [[0, 4], [6, 10]]
        let columns: [(Int, Double, [[Int]])] = [(600, 1.0, wide), (11, 9.0, narrow)]
        for (w, sX, want) in columns {
            let got = StackAnalyzer.voteColumns(width: w, sX: sX).map { [$0.lowerBound, $0.upperBound] }
            if got != want { failures.append("vote columns for width \(w) at \(sX) mm: \(got), expected \(want)") }
        }
        return failures
    }

    /// Test stacks: the on-screen check, the final count, the LiDAR height checks and the files.
    static func sampleChecks() -> [String] {
        var failures: [String] = []
        func slot(_ i: Int, sheet: Bool, onFace: Bool) -> StackSlot {
            StackSlot(start: Double(10 * i), end: Double(10 * i + 10), similarity: 0, score: 0, onFace: onFace, sheet: sheet)
        }
        // 30 slots of 10 rows: 0 off the face, 1 an uncounted sheet, 2...26 counted, 27 uncounted, 28-29 off the face.
        let slots = (0..<30).map { slot($0, sheet: (2...26).contains($0), onFace: (1...27).contains($0)) }

        var s = StockCheckSession(slots: slots, reading: "photo", variant: "chosen", now: 0)
        if s.step != .top || s.checkedCount != 25 { failures.append("check start: \(s.step) \(s.checkedCount)") }
        let w = s.window(rows: 300, pitch: 10)
        if w.rows != 0.0...70.0 || w.focus != 2...2 { failures.append("check top window \(w.rows) \(String(describing: w.focus))") }
        s.answer(.addAbove, now: 1)         // slot 1 is stack face: it becomes a sheet
        s.answer(.addAbove, now: 2)         // slot 0 is off the face: a sheet outside the picture
        s.answer(.removeTop, now: 3)        // undoes the outside sheet first
        if s.checkedCount != 26 || s.record.extraAbove != 0 || !s.slots[1].sheet {
            failures.append("check top: \(s.checkedCount), extra \(s.record.extraAbove)")
        }
        s.answer(.addBelow, now: 3.5)       // not allowed at the top: ignored
        s.answer(.correct, now: 4)
        s.answer(.addBelow, now: 5)         // slot 27 becomes a sheet
        s.answer(.addBelow, now: 6)         // slot 28 is off the face: outside
        if s.checkedCount != 28 || s.record.extraBelow != 1 { failures.append("check bottom: \(s.checkedCount), extra \(s.record.extraBelow)") }
        s.answer(.correct, now: 7)
        if s.step != .group(1, 10) || s.stepLabel != "group 1-10" || s.groupProgress?.current != 1 || s.groupProgress?.total != 3 {
            failures.append("check first group: \(s.step) \(s.stepLabel)")
        }
        s.answer(.correct, now: 8)
        s.answer(.toggle(15), now: 9)
        if s.checkedCount != 27 { failures.append("check toggle: \(s.checkedCount)") }
        s.back(now: 10)
        if s.checkedCount != 28 || !s.slots[15].sheet || s.step != .group(11, 20) { failures.append("check back: \(s.checkedCount) \(s.step)") }
        s.answer(.toggle(15), now: 11)
        s.answer(.correct, now: 12)
        if s.step != .group(21, 27) { failures.append("check last group: \(s.step)") }
        s.answer(.plus, now: 13)
        s.answer(.correct, now: 14)
        let r = s.record
        if s.step != .done || !r.complete || r.checkedCount != 28 || r.groupOffset != 1 || r.appCount != 25 {
            failures.append("check end: \(s.step) complete \(r.complete) count \(r.checkedCount)")
        }
        if r.answers.count != 14 || r.answers[9].answer != "back" || r.answers.last?.answer != "correct" || abs(r.seconds - 14) > 1e-9 {
            failures.append("check log: \(r.answers.map(\.answer))")
        }
        if r.slotSheets.filter({ $0 }).count != 26 || r.slotSheets[15] || !r.slotSheets[1] || !r.slotSheets[27] {
            failures.append("check slot labels wrong")
        }
        var stopped = StockCheckSession(slots: slots, reading: "sweep", variant: "auto", now: 0)
        stopped.answer(.correct, now: 1)
        stopped.stop(now: 2)
        if stopped.step != .done || stopped.record.complete || stopped.record.answers.last?.answer != "stop" {
            failures.append("check stop: \(stopped.step) \(stopped.record.complete)")
        }

        // The final count from the person's counts and the check.
        let decisions: [((Int?, Int?, Int?), StockConsensus.Outcome)] = [
            ((48, nil, 48), .init(count: 48, status: .confirmed, askRecount: false)),
            ((46, nil, 48), .init(count: nil, status: .disputed, askRecount: true)),
            ((46, 48, 48), .init(count: 48, status: .confirmed, askRecount: false)),
            ((46, 46, 48), .init(count: nil, status: .handTwice, askRecount: false)),
            ((46, 47, 48), .init(count: nil, status: .disputed, askRecount: false)),
            ((nil, nil, 48), .init(count: 48, status: .checked, askRecount: false)),
            ((50, nil, nil), .init(count: 50, status: .unchecked, askRecount: false)),
        ]
        for ((h, h2, c), want) in decisions where StockConsensus.decide(hand: h, hand2: h2, checked: c) != want {
            failures.append("consensus \(String(describing: h)) \(String(describing: h2)) \(String(describing: c))")
        }

        // LiDAR height: 250 face rows with a short gap, 10 rows per sheet.
        var onFace = [Bool](repeating: false, count: 300)
        for r in 20..<270 where !(100..<112).contains(r) { onFace[r] = true }
        if let h = StockConsensus.heightSheets(onFace: onFace, slots: slots), abs(h - 25) < 1e-9 {
        } else {
            failures.append("height sheets \(String(describing: StockConsensus.heightSheets(onFace: onFace, slots: slots)))")
        }
        if !StockConsensus.heightDisagrees(count: 20, heightSheets: 25, thicknessMM: 10) ||
            StockConsensus.heightDisagrees(count: 24, heightSheets: 25, thicknessMM: 10) {
            failures.append("height disagreement rule")
        }
        let all = [Bool](repeating: true, count: 300)
        if let u = StockConsensus.uncountedFace(onFace: all, slots: slots, sY: 1, blurMM: 0), abs(u.above - 2) < 1e-9, abs(u.below - 3) < 1e-9 {
        } else {
            failures.append("uncounted face \(String(describing: StockConsensus.uncountedFace(onFace: all, slots: slots, sY: 1, blurMM: 0)))")
        }
        if let u = StockConsensus.uncountedFace(onFace: all, slots: slots, sY: 1, blurMM: 25), u.above != 0 || abs(u.below - 0.5) > 1e-9 {
            failures.append("uncounted face blur \(u)")
        }

        // face.bin round trip, with colour, a hole and the LiDAR flags; then grey without flags.
        var px = (0..<35).map { Float($0) / 40 }
        px[8] = .nan
        let luma = FloatImage(width: 7, height: 5, pixels: px)
        let cb = FloatImage(width: 7, height: 5, pixels: (0..<35).map { Float($0) / 100 - 0.2 })
        let cr = FloatImage(width: 7, height: 5, pixels: (0..<35).map { 0.15 - Float($0) / 120 })
        let flags = [true, false, true, true, false]
        let bin = StockFaceFile.encode(luma: luma, cb: cb, cr: cr, onFace: flags, sY: 0.21, sX: 0.5)
        if bin.count != 24 + 3 * 35 * 2 + 5 { failures.append("face.bin size \(bin.count)") }
        if let f = StockFaceFile.decode(bin), let fcb = f.cb, let fcr = f.cr {
            let tol: Float = 0.6 / 65534
            let lumaOK = zip(f.luma.pixels, px).allSatisfy { $0.isNaN ? $1.isNaN : abs($0 - $1) <= tol }
            let cbOK = zip(fcb.pixels, cb.pixels).allSatisfy { abs($0 - $1) <= tol }
            let crOK = zip(fcr.pixels, cr.pixels).allSatisfy { abs($0 - $1) <= tol }
            if !lumaOK || !cbOK || !crOK || f.onFace != flags || abs(f.sY - 0.21) > 1e-6 || abs(f.sX - 0.5) > 1e-6 {
                failures.append("face.bin round trip")
            }
        } else {
            failures.append("face.bin did not decode")
        }
        if let g = StockFaceFile.decode(StockFaceFile.encode(luma: luma, cb: nil, cr: nil, onFace: nil, sY: 1, sX: 1)) {
            if g.cb != nil || g.onFace != nil || g.luma.width != 7 { failures.append("face.bin grey round trip") }
        } else {
            failures.append("grey face.bin did not decode")
        }

        // sample.json round trip.
        var sample = StockSample(material: .glass, thicknessMM: 5, size: SheetSize(widthFt: 8, lengthFt: 4))
        sample.handCount = 46
        sample.handCount2 = 48
        sample.readings = [StockSampleReading(kind: "sweep", count: 47, confidence: .medium, thicknessMM: 5.1, knownThickness: 5,
                                              autoCount: 47, autoThicknessMM: 5.08, autoConfidence: .medium, seconds: 1.2)]
        sample.check = r
        sample.finalCount = 48
        sample.status = .confirmed
        do {
            let back = try StockSampleFile.decode(StockSampleFile.encode(sample))
            if back.id != sample.id || back.finalCount != 48 || back.check?.answers != r.answers || back.readings.first?.autoCount != 47 ||
                abs(back.created.timeIntervalSince(sample.created)) > 1 || back.status != .confirmed {
                failures.append("sample.json round trip")
            }
        } catch {
            failures.append("sample.json: \(error)")
        }
        return failures
    }
}
