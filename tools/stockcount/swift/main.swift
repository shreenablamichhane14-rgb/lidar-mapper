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

// The app's own self-test (Diagnostics > Stock count) first.
let selfTestFailures = StockSelfTest.run()
if selfTestFailures.isEmpty {
    print("self-test: all passed")
} else {
    print("self-test FAILED:")
    for f in selfTestFailures { print("  " + f) }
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
        result = StackAnalyzer.analyze(StackAnalyzer.Input(face: gray, cb: cb, cr: cr, sY: m.s_y ?? 1, sX: m.s_x ?? 2,
                                                           material: material, knownThickness: m.known_t,
                                                           catalog: nil, onFace: nil))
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
    let flag = result.count == m.py_count ? "" : "   <- differs"
    print("\(pad(m.name, 12))  \(pad(m.material, 8))  " + String(format: "%5d  %6d  %5d", m.truth, m.py_count, result.count)
          + "  \(pad(m.py_confidence + "/" + result.confidence.rawValue, 16))" + String(format: "%8.0f", ms) + flag)
}
print("")
print("faces: Swift equals Python in \(faceAgree)/\(faceTotal)")
print("cameras: Swift within 1 of Python in \(camNear)/\(camTotal)")
print("exact vs truth: Swift \(swiftExact)/\(total), Python \(pyExact)/\(total)")
print(String(format: "time: %.1f s total", seconds))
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
