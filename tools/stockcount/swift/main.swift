// Parity test: runs the app's Swift stack counter (ios/Sources/StockCount/Core) on the synthetic
// cases written by tools/stockcount/make_fixtures.py and compares with the Python reference.
//
//   swiftc -O ios/Sources/StockCount/Core/*.swift tools/stockcount/swift/main.swift -o /tmp/stocktest
//   /tmp/stocktest /tmp/fixtures
//
// Exit code 1 when Swift and Python disagree too often, so CI fails loudly.
import Foundation

struct Meta: Decodable {
    var kind: String
    var name: String
    var material: String
    var known_t: Double?
    var s_y: Double?
    var s_x: Double?
    var width: Int
    var height: Int
    var depth_width: Int?
    var depth_height: Int?
    var K: [Double]?
    var K_depth: [Double]?
    var roi: [Double]?
    var truth: Int
    var py_count: Int
    var py_pitch_px: Double
    var py_thickness_mm: Double
    var py_confidence: String
    var py_rows: Int?
    /// Face cases: [first row, row after the last] the LiDAR would put on the stack.
    var stack_span: [Int]?
}

func planes(_ data: Data, count: Int, pixels: Int) -> [[Float]] {
    var out: [[Float]] = []
    data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        for k in 0..<count {
            var plane = [Float](repeating: 0, count: pixels)
            for i in 0..<pixels {
                let off = (k * pixels + i) * 2
                let v = UInt16(raw[off]) | (UInt16(raw[off + 1]) << 8)
                plane[i] = Float((Double(v) - 5000) / 50000)
            }
            out.append(plane)
        }
    }
    return out
}

func pad(_ s: String, _ n: Int) -> String {
    s.count >= n ? s : s + String(repeating: " ", count: n - s.count)
}

/// The close-up sweep's row rules (SweepRows) against tools/stockcount/sweeprows.py: every line
/// of sweeprows.txt in the fixture folder is a case with Python's answer. Whole numbers and
/// flags only, so the two must agree on every line.
func sweepRowParity(_ url: URL) -> (same: Int, total: Int, differ: [String]) {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return (0, 0, []) }
    var same = 0, total = 0
    var differ: [String] = []
    for line in text.split(separator: "\n") {
        let f = line.split(separator: " ").map { String($0) }
        guard let tag = f.first else { continue }
        var ok = false
        if tag == "C", f.count == 10 {
            // a sweep: kinds, floor flags, mm per row, soft rows -> states, ends, run, counter rows
            let kinds = SweepRows.kinds(f[1])
            let floor: [Bool] = f[2].map { $0 == "1" }
            let states = SweepRows.resolve(kinds: kinds, floor: floor)
            let e = SweepRows.stackEnds(states: states, sYmm: Double(f[3]) ?? 1)
            let ends = (e.top ? "1" : "0") + (e.bottom ? "1" : "0") + (e.floor ? "1" : "0")
            let rows = SweepRows.bits(SweepRows.counterRows(states: states, kinds: kinds, soft: Int(f[4]) ?? 0))
            ok = SweepRows.text(states) == f[5] && ends == f[6] && String(e.first) == f[7] && String(e.last) == f[8] && rows == f[9]
        } else if tag == "P", f.count == 4 {
            let kind = SweepRows.probeKind(delta: Double(f[1]) ?? 0, planeDepth: Double(f[2]) ?? 0)
            ok = SweepRows.text(kind) == f[3]
        } else if tag == "V", f.count == 7 {
            let v: [Float] = f[1...5].map { Float($0) ?? 0 }
            let kind = SweepRows.rowKind(SweepRows.Votes(sure: v[0], proud: v[1], deep: v[2], near: v[3], behind: v[4]))
            ok = SweepRows.text(kind) == f[6]
        } else if tag == "T", f.count == 5 {
            let times: [Double] = f[2] == "-" ? [] : f[2].split(separator: ",").map { Double(String($0)) ?? 0 }
            let positions: [Double] = f[3] == "-" ? [] : f[3].split(separator: ",").map { Double(String($0)) ?? 0 }
            let rested = SweepRows.rested(times: times, positionsMM: positions, now: Double(f[1]) ?? 0)
            ok = (rested ? "1" : "0") == f[4]
        }
        total += 1
        if ok {
            same += 1
        } else if differ.count < 5 {
            differ.append(String(line.prefix(160)))
        }
    }
    return (same, total, differ)
}

// The app's own self-test (Diagnostics > Stock count) first.
let selfTestFailures = StockSelfTest.run()
if selfTestFailures.isEmpty {
    print("self-test: all passed")
} else {
    print("self-test FAILED:")
    for f in selfTestFailures { print("  " + f) }
}

// The files a test stack saves, written for the Python readers to check against
// (python tools/stockcount/samplefiles.py --check DIR).
if let out = ProcessInfo.processInfo.environment["STOCK_SAMPLE_OUT"] {
    let dir = URL(fileURLWithPath: out, isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let base = StockSelfTest.face(.glass, sheets: 12, pitch: 9, width: 40, top: 20, bottom: 20, seed: 3)
    var px = base.pixels
    px[5] = .nan
    let face = FloatImage(width: base.width, height: base.height, pixels: px)
    let cb = FloatImage(width: face.width, height: face.height, pixels: (0..<px.count).map { Float($0 % 97) / 400 - 0.1 })
    let cr = FloatImage(width: face.width, height: face.height, pixels: (0..<px.count).map { 0.12 - Float($0 % 89) / 500 })
    let onFace = (0..<face.height).map { $0 >= 18 && $0 < face.height - 18 }
    let sY = 0.55, sX = 0.5
    let c = StackAnalyzer.analyze(StackAnalyzer.Input(face: face, cb: cb, cr: cr, sY: sY, sX: sX, material: .glass,
                                                      knownThickness: nil, catalog: nil, onFace: onFace))
    var session = StockCheckSession(slots: c.slots, reading: "photo", variant: "auto", now: 0)
    session.answer(.correct, now: 1)
    session.answer(.addBelow, now: 2)
    var guardSteps = 0
    while session.step != .done && guardSteps < 100 {
        session.answer(.correct, now: 3 + Double(guardSteps))
        guardSteps += 1
    }
    var sample = StockSample(material: .glass, thicknessMM: 5, size: SheetSize(widthFt: 8, lengthFt: 4))
    sample.handCount = session.checkedCount
    sample.readings = [StockSampleReading(kind: "photo", count: c.count, confidence: c.confidence, thicknessMM: c.thicknessMM,
                                          knownThickness: nil, autoCount: nil, autoThicknessMM: nil, autoConfidence: nil)]
    sample.check = session.record
    let o = StockConsensus.decide(hand: sample.handCount, hand2: nil, checked: session.checkedCount)
    sample.finalCount = o.count
    sample.status = o.status
    let result = StockResultFile(count: c, geometry: ["s_y_mm": sY, "s_x_mm": sX, "tilt_deg": .nan], manualOffset: 0,
                                 knownThickness: nil, method: "photo", material: "glass", catalog: StockMaterial.glass.defaultCatalog)
    let photoDir = dir.appendingPathComponent("photo", isDirectory: true)
    try? FileManager.default.createDirectory(at: photoDir, withIntermediateDirectories: true)
    do {
        try StockFaceFile.encode(luma: face, cb: cb, cr: cr, onFace: onFace, sY: sY, sX: sX).write(to: photoDir.appendingPathComponent("face.bin"))
        try StockSampleFile.encoder().encode(result).write(to: photoDir.appendingPathComponent("result.json"))
        try StockSampleFile.encode(sample).write(to: dir.appendingPathComponent("sample.json"))
        var probes: [[String: Any]] = []
        for (x, y) in [(0, 0), (5, 0), (17, 33), (face.width - 1, face.height - 1)] {
            let v = face[x, y]
            var probe: [String: Any] = ["x": x, "y": y, "cb": Double(cb[x, y]), "cr": Double(cr[x, y])]
            if v.isNaN {
                probe["luma"] = "nan"
            } else {
                probe["luma"] = Double(v)
            }
            probes.append(probe)
        }
        let expect: [String: Any] = ["width": face.width, "height": face.height, "s_y": sY, "s_x": sX, "count": c.count,
                                     "slots": c.slots.count, "on_face_rows": onFace.filter { $0 }.count,
                                     "checked": session.checkedCount, "probes": probes]
        try JSONSerialization.data(withJSONObject: expect, options: [.sortedKeys]).write(to: dir.appendingPathComponent("expect.json"))
        print("sample files: \(dir.path) (count \(c.count), checked \(session.checkedCount))")
    } catch {
        print("sample files FAILED: \(error)")
        exit(1)
    }
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    print("usage: stocktest FIXTURE_DIR")
    exit(2)
}
let dir = URL(fileURLWithPath: args[1])
let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
let metas = files.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
guard !metas.isEmpty else {
    print("no fixtures in \(dir.path)")
    exit(2)
}

var faceAgree = 0, faceTotal = 0, camNear = 0, camTotal = 0
var swiftExact = 0, pyExact = 0, total = 0
var seconds = 0.0
print("case          material  truth  python  swift  conf(py/swift)        ms")
for url in metas {
    guard let m = try? JSONDecoder().decode(Meta.self, from: Data(contentsOf: url)),
          let bin = try? Data(contentsOf: url.deletingPathExtension().appendingPathExtension("bin")),
          let material = StockMaterial(rawValue: m.material) else {
        print("unreadable \(url.lastPathComponent)")
        exit(2)
    }
    let px = m.width * m.height
    let p = planes(bin, count: 3, pixels: px)
    let gray = FloatImage(width: m.width, height: m.height, pixels: p[0])
    let cb = FloatImage(width: m.width, height: m.height, pixels: p[1])
    let cr = FloatImage(width: m.width, height: m.height, pixels: p[2])
    let t0 = Date()
    var result: StackCount
    if m.kind == "face" {
        // With a stack span the case runs as a photo does: rows on the stack, and the same rows
        // widened by 15 mm as the rows that may be counted at all.
        var onFace: [Bool]? = nil
        var stackRows: [Bool]? = nil
        if let span = m.stack_span, span.count == 2 {
            let a = max(0, span[0]), b = min(m.height, span[1])
            let d = StackMath.pyRound(15.0 / (m.s_y ?? 1))
            let wa = max(0, span[0] - d), wb = min(m.height, span[1] + d)
            var rows = [Bool](repeating: false, count: m.height)
            var wide = [Bool](repeating: false, count: m.height)
            if a < b { for r in a..<b { rows[r] = true } }
            if wa < wb { for r in wa..<wb { wide[r] = true } }
            onFace = wide
            stackRows = rows
        }
        result = StackAnalyzer.analyze(StackAnalyzer.Input(face: gray, cb: cb, cr: cr, sY: m.s_y ?? 1, sX: m.s_x ?? 2,
                                                           material: material, knownThickness: m.known_t,
                                                           catalog: nil, onFace: onFace, pitchRows: nil, stackRows: stackRows))
    } else {
        let dw = m.depth_width ?? 0, dh = m.depth_height ?? 0
        var depth = [Float](repeating: 0, count: dw * dh)
        var conf = [UInt8](repeating: 0, count: dw * dh)
        bin.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let base = 3 * px * 2
            for i in 0..<(dw * dh) {
                let o = base + i * 4
                let bits = UInt32(raw[o]) | (UInt32(raw[o + 1]) << 8) | (UInt32(raw[o + 2]) << 16) | (UInt32(raw[o + 3]) << 24)
                depth[i] = Float(bitPattern: bits)
            }
            let cbase = base + dw * dh * 4
            for i in 0..<(dw * dh) { conf[i] = raw[cbase + i] }
        }
        let k = m.K ?? [1, 1, 0, 0], kd = m.K_depth ?? [1, 1, 0, 0], roi = m.roi ?? [0, 0, 1, 1]
        let shot = StackGeometry.analyzeShot(StackGeometry.ShotInput(
            gray: gray, cb: cb, cr: cr,
            intrinsics: CameraIntrinsics(fx: k[0], fy: k[1], cx: k[2], cy: k[3]),
            depth: DepthImage(width: dw, height: dh, depth: depth, confidence: conf),
            depthIntrinsics: CameraIntrinsics(fx: kd[0], fy: kd[1], cx: kd[2], cy: kd[3]),
            roi: StackRect(x0: roi[0], y0: roi[1], x1: roi[2], y1: roi[3]),
            material: material, knownThickness: m.known_t, catalog: nil))
        result = shot.count
        print("   rect rows \(shot.rect.face.height) (python \(m.py_rows ?? -1)), sY \(String(format: "%.3f", shot.rect.sY)), plane inliers \(String(format: "%.2f", shot.plane.inliers)), edge score \(String(format: "%.2f", shot.edgeScore)), on-face \(shot.onFace.map { "\($0.filter { $0 }.count)/\($0.count)" } ?? "none")")
    }
    let ms = Date().timeIntervalSince(t0) * 1000
    seconds += ms / 1000
    total += 1
    if result.count == m.truth { swiftExact += 1 }
    if m.py_count == m.truth { pyExact += 1 }
    if m.kind == "face" {
        faceTotal += 1
        if result.count == m.py_count { faceAgree += 1 }
    } else {
        camTotal += 1
        if abs(result.count - m.py_count) <= 1 { camNear += 1 }
    }
    var flag = result.count == m.py_count ? "" : "   <- differs"
    if let n = result.fromFace, n > 0 { flag += "  filled \(n)" }
    if result.byLines == true { flag += "  by lines" }
    print("\(pad(m.name, 12))  \(pad(m.material, 8))  " + String(format: "%5d  %6d  %5d", m.truth, m.py_count, result.count)
          + "  \(pad(m.py_confidence + "/" + result.confidence.rawValue, 16))" + String(format: "%8.0f", ms) + flag)
}
print("")
print("faces: Swift equals Python in \(faceAgree)/\(faceTotal)")
print("cameras: Swift within 1 of Python in \(camNear)/\(camTotal)")
print("exact vs truth: Swift \(swiftExact)/\(total), Python \(pyExact)/\(total)")
print(String(format: "time: %.1f s total", seconds))
let sweepRows = sweepRowParity(dir.appendingPathComponent("sweeprows.txt"))
print("sweep rows: Swift equals Python in \(sweepRows.same)/\(sweepRows.total)")
for line in sweepRows.differ { print("   differs: " + line) }
if sweepRows.total == 0 || sweepRows.same != sweepRows.total {
    print("SWEEP ROWS FAILED")
    exit(1)
}
let faceOK = faceTotal == 0 || Double(faceAgree) >= 0.9 * Double(faceTotal)
let camOK = camTotal == 0 || Double(camNear) >= 0.75 * Double(camTotal)
if !(faceOK && camOK) {
    print("PARITY FAILED")
    exit(1)
}
print("PARITY OK")
if !selfTestFailures.isEmpty {
    print("SELF-TEST FAILED")
    exit(1)
}
