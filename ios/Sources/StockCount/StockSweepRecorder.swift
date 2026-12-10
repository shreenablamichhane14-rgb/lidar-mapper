import ARKit
import CoreImage
import Foundation
import ImageIO
import simd

/// Test stacks: raw camera frames kept while sweeping, so a sweep can be rebuilt and tuned on a
/// computer. In a temporary folder until the test is saved:
///
///   frames/NNNN.heic    the camera image as delivered (landscape, the sensor's orientation)
///   frames/NNNN.depth   LiDAR depth and confidence for that frame (depth.bin format)
///   frames.jsonl        one line per kept frame: time, camera pose, intrinsics, sweep state
///   sweep.json          the locked stack plane and axes (StockSweepMeta)
///
/// One frame is kept for every 10 mm of movement along the stack, or every 0.6 s, at most
/// about three a second and 150 in all. Encoding runs on its own queue, one frame at a time,
/// so the sweep itself never waits for it.
final class StockSweepRecorder {
    let dir: URL
    static let maxFrames = 150

    private let queue = DispatchQueue(label: "stock.sweep.recorder", qos: .utility)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let lock = NSLock()
    private var inFlight = false
    // Used on the sweep queue only.
    private(set) var kept = 0
    private(set) var dropped = 0
    private var lastPos: SIMD3<Double>?
    private var lastTime: TimeInterval = 0
    // Used on the recorder queue only.
    private var lines: [String] = []

    init() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sweep-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("frames", isDirectory: true), withIntermediateDirectories: true)
    }

    /// Offered every processed frame while sweeping (sweep queue). `axis` is the stacking axis
    /// in world coordinates; `info` holds the sweep's state for this frame.
    func offer(_ frame: ARFrame, depth: DepthImage, K: CameraIntrinsics, axis: SIMD3<Double>, info: [String: Double]) {
        let now = frame.timestamp
        let pos = CameraPose(frame.camera.transform).position
        if let last = lastPos {
            let moved = abs(simd_dot(pos - last, axis))
            let dt = now - lastTime
            guard dt >= 0.3, moved >= 0.010 || dt >= 0.6 else { return }
        }
        guard kept < Self.maxFrames else {
            dropped += 1
            return
        }
        lock.lock()
        let free = !inFlight
        if free { inFlight = true }
        lock.unlock()
        guard free else {
            dropped += 1
            return
        }
        lastPos = pos
        lastTime = now
        let index = kept
        kept += 1

        let buffer = frame.capturedImage
        let m = frame.camera.transform
        let pose = [m.columns.0, m.columns.1, m.columns.2, m.columns.3].flatMap { [Double($0.x), Double($0.y), Double($0.z), Double($0.w)] }
        var meta: [String: Any] = ["i": index, "t": now, "pose": pose, "K": [K.fx, K.fy, K.cx, K.cy],
                                   "w": CVPixelBufferGetWidthOfPlane(buffer, 0), "h": CVPixelBufferGetHeightOfPlane(buffer, 0),
                                   "depth_w": depth.width, "depth_h": depth.height,
                                   "exposure_s": frame.camera.exposureDuration]
        for (k, v) in info where v.isFinite { meta[k] = v }
        let frameMeta = meta
        let dir = self.dir
        queue.async {
            let name = String(format: "%04d", index)
            let frames = dir.appendingPathComponent("frames", isDirectory: true)
            let ci = CIImage(cvPixelBuffer: buffer)
            let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let quality = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.9]
            var file = name + ".heic"
            if let data = self.context.heifRepresentation(of: ci, format: .RGBA8, colorSpace: space, options: quality) {
                try? data.write(to: frames.appendingPathComponent(file))
            } else if let data = self.context.jpegRepresentation(of: ci, colorSpace: space, options: quality) {
                file = name + ".jpg"
                try? data.write(to: frames.appendingPathComponent(file))
            } else {
                file = ""
            }
            try? StockEvidence.depthFile(depth).write(to: frames.appendingPathComponent(name + ".depth"))
            var m = frameMeta
            m["image"] = file
            if JSONSerialization.isValidJSONObject(m),
               let line = try? JSONSerialization.data(withJSONObject: m, options: [.sortedKeys]),
               let text = String(data: line, encoding: .utf8) {
                self.lines.append(text)
            }
            self.lock.lock()
            self.inFlight = false
            self.lock.unlock()
        }
    }

    /// Waits for frames still being written, then writes frames.jsonl and sweep.json.
    func finish(meta: StockSweepMeta) -> URL {
        var meta = meta
        meta.framesKept = kept
        meta.framesDropped = dropped
        let data = try? StockSampleFile.encoder().encode(meta)
        queue.sync {
            let text = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
            try? text.data(using: .utf8)?.write(to: dir.appendingPathComponent("frames.jsonl"))
            if let data { try? data.write(to: dir.appendingPathComponent("sweep.json")) }
        }
        LogStore.shared.write("sweep frames kept \(kept), dropped \(dropped)", category: "stock")
        return dir
    }

    func discard() {
        let dir = self.dir
        queue.async { try? FileManager.default.removeItem(at: dir) }
    }
}

/// sweep.json: how the sweep's straightened face maps to the world. Face row r and column c is
/// the world point origin + (r + firstRow) * sY * v + (c - cols / 2) * sX * u (metres), on the
/// plane normal . P + d = 0. A frame's samples for mosaic row R came from R - rowCorrection
/// (per frame in frames.jsonl). Poses are ARKit camera.transform (column-major 4x4; camera x
/// right, y up, z toward the viewer); images are the camera buffer as delivered, and K is for
/// that buffer.
struct StockSweepMeta: Codable {
    var version = 1
    var normal: [Double]
    var d: Double
    var origin: [Double]
    var u: [Double]
    var v: [Double]
    var sY: Double                  // metres per face row
    var sX: Double                  // metres per face column
    var cols: Int
    var firstRow: Int
    var fromDepth: Bool
    var planeInliers: Double
    var planeRmsMM: Double
    var edgeScore: Double
    var lockDistance: Double
    var floorY: Double?
    var guide: [Double]             // the guide box, normalized view coordinates x, y, width, height
    var viewport: [Double]          // the view size in points
    var material: String
    var knownThickness: Double?
    var catalog: [Double]
    var framesProcessed: Int
    var framesKept = 0
    var framesDropped = 0
}
