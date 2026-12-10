import ARKit
import AVFoundation
import CoreImage
import Foundation
import simd
import UIKit

/// Close-up sweep: ARKit world tracking with LiDAR scene depth. Aim at the stack edges, press
/// Start, then move slowly along the stack (top to bottom or the other way). Every processed
/// frame is resampled onto the stack's plane, aligned with what was already seen (the sheet
/// edges themselves correct the tracking), and averaged into one long straightened face.
/// LiDAR tells, row by row, what is there: the stack face, a sheet that sits back or stands
/// proud of it, air behind it, or something in front (the rules are in Core/SweepRows.swift);
/// ARKit's floor plane marks rows at floor level. The sweep ends by itself when both ends of
/// the stack were seen and the phone rests.
final class StockSweepEngine: NSObject, ObservableObject, ARSessionDelegate {
    enum Phase: Equatable { case aiming, sweeping, finishing, failed(String) }

    @Published private(set) var phase: Phase = .aiming
    @Published private(set) var hint: String = StockCopy.sweepTracking
    @Published private(set) var distance: Double?
    @Published private(set) var canStart = false
    @Published private(set) var coveredMM: Double = 0
    @Published private(set) var liveCount: Int?
    @Published private(set) var ribbon: [UInt8] = []
    @Published private(set) var torchOn = false
    @Published var result: StockReviewModel?

    /// Normalized rectangle of the guide box in the view.
    let guideRect = CGRect(x: 0.08, y: 0.36, width: 0.84, height: 0.28)
    /// A sweep does not start from farther than this (metres): from there the sheet edges are
    /// too small in the picture to count. Once it runs, moving away only shows a hint.
    static let maxStartDistance = 0.55
    /// The AR view's size, used to map the guide box into the camera image (queue only).
    private var viewportSize = CGSize(width: 390, height: 844)

    let queue = DispatchQueue(label: "stock.sweep", qos: .userInitiated)
    private let analysisQueue = DispatchQueue(label: "stock.sweep.analysis", qos: .utility)

    // Settings for this sweep (copied when Start is pressed).
    private var material: StockMaterial = .plywood
    private var knownThickness: Double?
    private var catalog: [Double] = []

    // State used only on `queue`.
    private var lastProcessed: TimeInterval = 0
    private var wantLock = false
    private var lastFarLog: TimeInterval = 0
    private var lock: Lock?
    private var mosaic: SweepMosaic?
    private var rowCorrection = 0.0
    private var maxSharpness = 0.0
    private var lastCamPos: SIMD3<Double>?
    private var lastTime: TimeInterval = 0
    private var lastLive: TimeInterval = 0
    private var liveBusy = false
    private var lostSince: TimeInterval?
    private var floorY: Double?
    private var frames = 0
    private var snapshot: CGImage?
    private var finishing = false
    private var endSeenAt: TimeInterval?
    private var lastEndHaptic: TimeInterval = 0
    // Where the middle of the view met the stack plane in the last seconds (mm along the stack).
    private var restTimes: [TimeInterval] = []
    private var restViews: [Double] = []
    private var viewLo = Double.infinity
    private var viewHi = -Double.infinity
    // Test stacks: raw frames kept while sweeping.
    private var recording = false
    private var recorder: StockSweepRecorder?

    struct Lock {
        var n: SIMD3<Double>          // world plane normal (unit)
        var d: Double                 // n . P + d = 0
        var origin: SIMD3<Double>     // world point at row 0, centre column
        var u: SIMD3<Double>          // along the sheet edges (columns)
        var v: SIMD3<Double>          // along the stacking axis (rows)
        var sY: Double                // metres per row
        var sX: Double                // metres per column
        var cols: Int
        var fromDepth: Bool
        var planeInliers: Double
        var planeRmsMM: Double
        var edgeScore: Double
        var lockDistance: Double
    }

    // MARK: - Control (main thread)

    func configure(material: StockMaterial, knownThickness: Double?, catalog: [Double]) {
        queue.async {
            self.material = material
            self.knownThickness = knownThickness
            self.catalog = catalog
        }
    }

    /// Test stacks: keep raw camera frames while sweeping (StockSweepRecorder).
    func setRecording(_ on: Bool) {
        queue.async { self.recording = on }
    }

    func setViewport(_ size: CGSize) {
        guard size.width > 10, size.height > 10 else { return }
        queue.async { self.viewportSize = size }
    }

    @MainActor func start() {
        queue.async { self.wantLock = true }
        Haptics.firm()
    }

    func restart() {
        queue.async {
            self.lock = nil
            self.mosaic = nil
            self.wantLock = false
            self.rowCorrection = 0
            self.maxSharpness = 0
            self.lastCamPos = nil
            self.finishing = false
            self.endSeenAt = nil
            self.restTimes = []
            self.restViews = []
            self.viewLo = Double.infinity
            self.viewHi = -Double.infinity
            self.snapshot = nil
            self.recorder?.discard()
            self.recorder = nil
            DispatchQueue.main.async {
                self.phase = .aiming
                self.coveredMM = 0
                self.liveCount = nil
                self.ribbon = []
            }
        }
    }

    func finish() {
        queue.async { self.finishNow() }
    }

    func setTorch(_ on: Bool) {
        guard let device = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera, device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if on, device.isTorchModeSupported(.on) {
                try device.setTorchModeOn(level: min(0.7, AVCaptureDevice.maxAvailableTorchLevel))
            } else {
                device.torchMode = .off
            }
            torchOn = on && device.torchMode == .on
        } catch {
            LogStore.shared.write("sweep torch failed: \(error.localizedDescription)", category: "stock")
        }
    }

    static func configuration() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { config.frameSemantics = [.sceneDepth] }
        config.planeDetection = [.horizontal]
        config.isAutoFocusEnabled = true
        config.environmentTexturing = .none
        return config
    }

    // MARK: - Frames (queue)

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let now = frame.timestamp
        guard !finishing, now - lastProcessed >= 0.07 else { return }
        lastProcessed = now
        process(frame)
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        LogStore.shared.write("sweep session failed: \(error.localizedDescription)", category: "stock")
        DispatchQueue.main.async { self.phase = .failed(error.localizedDescription) }
    }

    private func publish(hint h: String? = nil, distance d: Double?? = nil, canStart c: Bool? = nil) {
        DispatchQueue.main.async {
            if let h, self.hint != h { self.hint = h }
            if let d { self.distance = d }
            if let c, self.canStart != c { self.canStart = c }
        }
    }

    private func process(_ frame: ARFrame) {
        guard case .normal = frame.camera.trackingState else {
            publish(hint: StockCopy.sweepTracking, canStart: false)
            return
        }
        guard let sceneDepth = frame.sceneDepth,
              let depth = StockImageIO.depthImage(from: sceneDepth.depthMap, confidence: sceneDepth.confidenceMap) else {
            publish(hint: StockCopy.sweepNoDepth, canStart: false)
            return
        }
        updateFloor(frame)
        let cam = CameraPose(frame.camera.transform)
        let image = frame.capturedImage
        let W = Double(CVPixelBufferGetWidthOfPlane(image, 0)), H = Double(CVPixelBufferGetHeightOfPlane(image, 0))
        let k = frame.camera.intrinsics
        let res = frame.camera.imageResolution
        // Intrinsics are given for imageResolution; scale to the buffer actually delivered.
        let K = CameraIntrinsics(fx: Double(k[0][0]), fy: Double(k[1][1]), cx: Double(k[2][0]), cy: Double(k[2][1]))
            .scaled(x: W / Double(res.width), y: H / Double(res.height))
        let Kd = K.scaled(x: Double(depth.width) / W, y: Double(depth.height) / H)
        let display = frame.displayTransform(for: .portrait, viewportSize: viewportSize)
        let guide = imageRect(fromView: guideRect, display: display, width: W, height: H)

        if lock == nil {
            aim(frame: frame, depth: depth, K: K, Kd: Kd, guide: guide, cam: cam, display: display, W: W, H: H)
            return
        }
        sweep(frame: frame, depth: depth, K: K, Kd: Kd, cam: cam, W: W, H: H)
    }

    /// The guide box (normalized view coordinates) as a pixel rectangle of the camera image.
    private func imageRect(fromView r: CGRect, display: CGAffineTransform, width W: Double, height H: Double) -> StackRect {
        let inv = display.inverted()
        let pts = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)]
            .map { $0.applying(inv) }
        let xs = pts.map { Double($0.x) * W }, ys = pts.map { Double($0.y) * H }
        return StackRect(x0: max(0, xs.min() ?? 0), y0: max(0, ys.min() ?? 0), x1: min(W, xs.max() ?? W), y1: min(H, ys.max() ?? H))
    }

    // MARK: Aiming and lock

    private func aim(frame: ARFrame, depth: DepthImage, K: CameraIntrinsics, Kd: CameraIntrinsics, guide: StackRect,
                     cam: CameraPose, display: CGAffineTransform, W: Double, H: Double) {
        let plane = StackGeometry.planeFromDepth(depth, intrinsics: Kd, roi: StackGeometry.mapRect(guide, from: K, to: Kd), iterations: 150)
        let c = guide.center
        let centre = plane.intersect(K.ray(c.x, c.y))
        let dist = simd_length(centre)
        let good = plane.fromDepth && plane.inliers >= 0.45 && dist.isFinite
        // Too far to start. Only when the LiDAR measured the distance: where it is blind (some
        // glass and mirror) the distance is a guess and must not block the sweep.
        let tooFar = plane.fromDepth && dist.isFinite && dist > Self.maxStartDistance
        var h = StockCopy.sweepAim
        if tooFar {
            h = StockCopy.sweepMoveCloser(dist)
        } else if !good {
            h = StockCopy.sweepLocking
        } else if dist < 0.15 {
            h = StockCopy.sweepTooClose
        }
        // The hint carries the distance while too far, so the distance line is left out then.
        publish(hint: h, distance: .some(good && !tooFar ? dist : nil), canStart: !tooFar)
        if tooFar, frame.timestamp - lastFarLog > 3 {
            lastFarLog = frame.timestamp
            LogStore.shared.write("sweep aim: too far to start, \(String(format: "%.3f", dist)) m (limit \(Self.maxStartDistance) m), plane inliers \(String(format: "%.2f", plane.inliers))", category: "stock")
        }
        guard wantLock else { return }
        wantLock = false
        // Start is disabled while too far; this catches a press that was already on its way.
        guard !tooFar else {
            LogStore.shared.write("sweep start refused: \(String(format: "%.3f", dist)) m is farther than \(Self.maxStartDistance) m", category: "stock")
            DispatchQueue.main.async { Haptics.error() }
            return
        }

        // Lock even without a clean plane: a frontal plane at the measured (or a typical)
        // distance still counts; only the thickness reading suffers.
        var p = plane
        if !good { p = .frontal(at: dist.isFinite && dist > 0.1 ? dist : 0.3) }
        guard let planes = StockImageIO.planes(from: frame.capturedImage, crop: CGRect(x: guide.x0, y: guide.y0, width: guide.width, height: guide.height)) else { return }
        let localRoi = StackRect(x0: 0, y0: 0, x1: Double(planes.luma.width), y1: Double(planes.luma.height))
        var native = simd_length(p.intersect(K.ray(c.x, c.y))) / K.fx * 1000
        if !native.isFinite || native <= 0 { native = 0.3 / K.fx * 1000 }
        let range: ClosedRange<Double> = knownThickness.map { (0.8 * $0)...(1.1 * $0) } ?? material.thicknessRange
        let lo = 0.8 * range.lowerBound / native, hi = 1.25 * range.upperBound / native
        let edge = StackGeometry.edgeDirection(planes.luma, roi: localRoi, lagPx: lo...max(lo, hi))

        // World plane and axes.
        let nW = simd_normalize(cam.dirToWorld(p.normal))
        let P0 = cam.toWorld(p.intersect(K.ray(c.x, c.y)))
        let dW = -simd_dot(nW, P0)
        let P1 = cam.toWorld(p.intersect(K.ray(c.x + 60 * edge.direction.x, c.y + 60 * edge.direction.y)))
        var u = P1 - P0
        u -= simd_dot(u, nW) * nW
        guard simd_length(u) > 1e-6 else { return }
        u = simd_normalize(u)
        var v = simd_normalize(simd_cross(nW, u))
        // Rows should run down the screen (or to the right for sheets standing on edge), and
        // columns to the right (or down), so the review shows the stack as the user saw it.
        func screen(_ P: SIMD3<Double>) -> CGPoint {
            let q = K.project(cam.toCamera(P))
            return CGPoint(x: q.x / W, y: q.y / H).applying(display)
        }
        let s0 = screen(P0), sv = screen(P0 + 0.01 * v), su = screen(P0 + 0.01 * u)
        let dv = CGPoint(x: sv.x - s0.x, y: sv.y - s0.y), du = CGPoint(x: su.x - s0.x, y: su.y - s0.y)
        if abs(dv.y) >= abs(dv.x) ? dv.y < 0 : dv.x < 0 { v = -v }
        if abs(du.x) >= abs(du.y) ? du.x < 0 : du.y < 0 { u = -u }

        let distance = simd_length(cam.toCamera(P0))
        let sY = min(0.00035, max(0.00012, distance / K.fx / 1.25))
        let sX = 0.0005
        let cols = 200
        lock = Lock(n: nW, d: dW, origin: P0, u: u, v: v, sY: sY, sX: sX, cols: cols, fromDepth: good,
                    planeInliers: p.inliers, planeRmsMM: p.rmsMM, edgeScore: edge.score, lockDistance: distance)
        mosaic = SweepMosaic(cols: cols)
        rowCorrection = 0
        maxSharpness = 0
        lastCamPos = nil
        frames = 0
        endSeenAt = nil
        restTimes = []
        restViews = []
        viewLo = Double.infinity
        viewHi = -Double.infinity
        snapshot = Self.cgImage(frame.capturedImage)
        recorder?.discard()
        recorder = recording ? StockSweepRecorder() : nil
        LogStore.shared.write("sweep lock: plane depth \(good) inliers \(String(format: "%.2f", p.inliers)) rms \(String(format: "%.1f", p.rmsMM)) mm, dist \(String(format: "%.3f", distance)) m, edge score \(String(format: "%.2f", edge.score)), sY \(String(format: "%.3f", sY * 1000)) mm, image \(Int(W))x\(Int(H)), v world y \(String(format: "%.2f", v.y)), material \(material.rawValue), known \(knownThickness ?? 0)", category: "stock")
        DispatchQueue.main.async {
            self.phase = .sweeping
            self.hint = StockCopy.sweepGo
        }
    }

    // MARK: Sweeping

    private func sweep(frame: ARFrame, depth: DepthImage, K: CameraIntrinsics, Kd: CameraIntrinsics, cam: CameraPose, W: Double, H: Double) {
        guard let L = lock, let mosaic else { return }
        frames += 1
        let now = frame.timestamp
        // Plane in camera coordinates.
        let nC = cam.dirToCamera(L.n)
        let dC = L.d + simd_dot(L.n, cam.position)
        let plane = StackPlane(normal: nC, d: dC, inliers: L.planeInliers, rmsMM: L.planeRmsMM, fromDepth: L.fromDepth)

        // Where the face is in this frame: the plane coordinates of the central image region.
        let inset = 0.13
        let corners = [(inset * W, inset * H), ((1 - inset) * W, inset * H), (inset * W, (1 - inset) * H), ((1 - inset) * W, (1 - inset) * H)]
        var rLo = Double.infinity, rHi = -Double.infinity
        for (x, y) in corners {
            let ray = K.ray(x, y)
            let den = simd_dot(nC, ray)
            guard abs(den) > 1e-6 else { continue }
            let t = -dC / den
            guard t > 0 else { continue }
            let P = cam.toWorld(ray * t)
            let r = simd_dot(P - L.origin, L.v) / L.sY
            rLo = min(rLo, r)
            rHi = max(rHi, r)
        }
        guard rLo.isFinite, rHi > rLo else { return }
        let r0 = Int(rLo.rounded(.up)), r1 = Int(rHi.rounded(.down))
        guard r1 - r0 >= 20, r1 - r0 < 40_000 else { return }

        // Distance and speed along the stack.
        let centre = plane.intersect(K.ray(W / 2, H / 2))
        let dist = simd_length(centre)
        var speed = 0.0
        if let last = lastCamPos, now > lastTime {
            speed = abs(simd_dot(cam.position - last, L.v)) / (now - lastTime)
        }
        lastCamPos = cam.position
        lastTime = now

        // Mapping from face cells to camera coordinates: p(r, c) = A + r * Br + (c - c0) * Bc.
        let A = cam.toCamera(L.origin)
        let Br = cam.dirToCamera(L.v * L.sY)
        let Bc = cam.dirToCamera(L.u * L.sX)
        let c0 = Double(L.cols) / 2
        let xMin = inset * W, xMax = (1 - inset) * W, yMin = inset * H, yMax = (1 - inset) * H

        let image = frame.capturedImage
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(image, 0), let cBase = CVPixelBufferGetBaseAddressOfPlane(image, 1) else { return }
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(image, 0), cRow = CVPixelBufferGetBytesPerRowOfPlane(image, 1)
        let yp = yBase.assumingMemoryBound(to: UInt8.self), cp = cBase.assumingMemoryBound(to: UInt8.self)
        let iw = Int(W), ih = Int(H)

        func pixel(_ r: Double, _ c: Double) -> (Double, Double)? {
            let p = A + r * Br + (c - c0) * Bc
            guard p.z > 0.05 else { return nil }
            let x = K.fx * p.x / p.z + K.cx, y = K.fy * p.y / p.z + K.cy
            guard x >= xMin, x <= xMax, y >= yMin, y <= yMax else { return nil }
            return (x, y)
        }
        func luma(_ x: Double, _ y: Double) -> Float {
            let xi = min(iw - 2, max(0, Int(x))), yi = min(ih - 2, max(0, Int(y)))
            let fx = Float(x - Double(xi)), fy = Float(y - Double(yi))
            let i = yi * yRow + xi
            let a = Float(yp[i]) * (1 - fx) + Float(yp[i + 1]) * fx
            let b = Float(yp[i + yRow]) * (1 - fx) + Float(yp[i + yRow + 1]) * fx
            return (a * (1 - fy) + b * fy) / 255
        }

        // 1. Registration profile from the centre columns, sampled with the current correction.
        let regCols = stride(from: -20.0, through: 20.0, by: 4.0).map { c0 + $0 * (0.001 / L.sX) }
        var q = [Double](repeating: .nan, count: r1 - r0 + 1)
        for j in 0..<q.count {
            let r = Double(r0 + j) - rowCorrection
            var s = 0.0, n = 0.0
            for c in regCols {
                if let px = pixel(r, c) { s += Double(luma(px.0, px.1)); n += 1 }
            }
            if n >= 4 { q[j] = s / n }
        }
        let sharp = Self.sharpness(q)
        maxSharpness = max(sharp, maxSharpness * 0.985)
        var e = 0.0
        if let est = registration(q: q, r0: r0, mosaic: mosaic, cols: regCols.map { Int($0.rounded()) }, sY: L.sY) {
            e = est
            rowCorrection += e
        }

        // 2. Sample the whole band with the corrected mapping and add it, weighted by sharpness
        // and feathered towards the frame edges.
        let rel = maxSharpness > 0 ? min(1, sharp / maxSharpness) : 1
        var w = Float(pow(rel, 3))
        if speed > 0.08 { w *= 0.3 }
        let feather = max(1.0, 0.025 / L.sY)
        var rowY = [Float](repeating: .nan, count: L.cols)
        var rowCb = rowY, rowCr = rowY
        if w > 0.01 {
            for row in r0...r1 {
                let r = Double(row) - rowCorrection
                let edgeDist = Double(min(row - r0, r1 - row))
                let fw = w * Float(min(1, (edgeDist + 1) / feather))
                var any = false
                for col in 0..<L.cols {
                    guard let px = pixel(r, Double(col)) else { rowY[col] = .nan; continue }
                    let (x, y) = px
                    rowY[col] = luma(x, y)
                    let ci = (Int(y) / 2) * cRow + (Int(x) / 2) * 2
                    rowCb[col] = (Float(cp[ci]) - 128) / 255
                    rowCr[col] = (Float(cp[ci + 1]) - 128) / 255
                    any = true
                }
                if any { mosaic.addRow(row, y: rowY, cb: rowCb, cr: rowCr, weight: fw) }
            }
        }

        // 3. LiDAR: what each row shows of the stack plane (SweepRows): the face, a sheet out
        // of line, air behind it, or something in front. ARKit's floor plane marks rows at
        // floor level.
        var sureRows = 0, outRows = 0, offRows = 0
        let probeCols = [c0 - 0.03 / L.sX, c0, c0 + 0.03 / L.sX]
        for row in stride(from: r0, through: r1, by: 2) {
            let r = Double(row) - rowCorrection
            var votes = SweepRows.Votes()
            for c in probeCols {
                let p = A + r * Br + (c - c0) * Bc
                guard p.z > 0.05 else { continue }
                let x = Kd.fx * p.x / p.z + Kd.cx, y = Kd.fy * p.y / p.z + Kd.cy
                let xi = Int(x), yi = Int(y)
                guard xi >= 0, yi >= 0, xi < depth.width, yi < depth.height else { continue }
                let i = yi * depth.width + xi
                if let conf = depth.confidence, conf[i] < 1 { continue }
                let z = Double(depth.depth[i])
                guard z.isFinite, z > 0 else { continue }
                votes.add(SweepRows.probeKind(delta: z - p.z, planeDepth: p.z))
                if let floorY, abs(L.v.y) > 0.6 {
                    let P = L.origin + r * L.sY * L.v + (c - c0) * L.sX * L.u
                    if P.y < floorY + 0.004 { votes.floor += 1 }
                }
            }
            if votes.seen > 0 {
                mosaic.vote(row, votes)
                if row + 1 <= r1 { mosaic.vote(row + 1, votes) }
                switch SweepRows.rowKind(votes) {
                case .sure: sureRows += 1
                case .proud, .deep: outRows += 1
                default: offRows += 1
                }
            }
        }

        // 4. Guidance.
        var h = StockCopy.sweepGo
        if speed > 0.08 {
            h = StockCopy.sweepSlowDown
        } else if dist > 0.55 {
            h = StockCopy.sweepTooFar
        } else if dist < 0.15 {
            h = StockCopy.sweepTooClose
        }
        if sureRows + outRows == 0 && offRows > 0 {
            if lostSince == nil { lostSince = now }
            if let since = lostSince, now - since > 0.8 { h = StockCopy.sweepLost }
        } else {
            lostSince = nil
        }
        // A person moves along the stack and stops at its end: the middle of the view must have
        // travelled, and then rest, before the sweep ends by itself. A phone held still after
        // Start, or still moving where a gap splits a pile, does not end it.
        let viewMM = simd_dot(cam.toWorld(centre) - L.origin, L.v) * 1000
        if viewMM.isFinite {
            restTimes.append(now)
            restViews.append(viewMM)
            viewLo = min(viewLo, viewMM)
            viewHi = max(viewHi, viewMM)
        }
        while let t = restTimes.first, now - t > 2.5 {
            restTimes.removeFirst()
            restViews.removeFirst()
        }
        let rested = SweepRows.rested(times: restTimes, positionsMM: restViews, now: now)
        let travelled = viewHi - viewLo >= SweepRows.Tuning.minTravelMM
        let seen = mosaic.rowKinds()
        let states = SweepRows.resolve(kinds: seen.kinds, floor: seen.floor)
        let ends = SweepRows.stackEnds(states: states, sYmm: L.sY * 1000)
        let bothEnds = ends.top && ends.bottom
        if bothEnds && travelled {
            h = ends.floor ? StockCopy.sweepFloor : StockCopy.sweepEnd
            if endSeenAt == nil {
                endSeenAt = now
                if now - lastEndHaptic > 3 {
                    lastEndHaptic = now
                    DispatchQueue.main.async { Haptics.tap() }
                }
            }
        } else {
            endSeenAt = nil
        }

        if frames % 15 == 0 {
            let run = ends.found ? "\(Int(Double(ends.first) * L.sY * 1000))..\(Int(Double(ends.last) * L.sY * 1000)) mm" : "none"
            let floorText = floorY.map { String(format: "%.3f", $0) } ?? "none"
            LogStore.shared.write("sweep frame \(frames): rows \(r0)...\(r1), corr \(String(format: "%.1f", rowCorrection)) (+\(String(format: "%.1f", e))), sharp \(String(format: "%.4f", sharp)) rel \(String(format: "%.2f", rel)), speed \(String(format: "%.3f", speed)) m/s, dist \(String(format: "%.3f", dist)), rows sure/out/off \(sureRows)/\(outRows)/\(offRows), floor \(floorText), stack \(run), ends \(ends.top)/\(ends.bottom) floor \(ends.floor), travelled \(travelled), rested \(rested)", category: "stock")
        }

        recorder?.offer(frame, depth: depth, K: K, axis: L.v,
                        info: ["row_correction": rowCorrection, "row_step": e, "r0": Double(r0), "r1": Double(r1),
                               "weight": Double(w), "sharpness": sharp, "speed": speed, "distance": dist,
                               "face_rows": Double(sureRows), "out_rows": Double(outRows), "off_rows": Double(offRows)])

        let covered = mosaic.isEmpty ? 0 : Double(mosaic.rowMax - mosaic.rowMin + 1) * L.sY * 1000
        let rib = ribbon(states: states, sY: L.sY)
        DispatchQueue.main.async {
            if self.hint != h { self.hint = h }
            self.distance = dist
            self.coveredMM = covered
            self.ribbon = rib
        }

        // 5. Live count every 1.5 s. The sweep ends by itself when both ends of the stack were
        // seen and the view has rested since.
        let soft = SweepRows.softRows(distance: L.lockDistance, sYmm: L.sY * 1000)
        if now - lastLive > 1.5, !liveBusy, let face = mosaic.build(softRows: soft) {
            lastLive = now
            liveBusy = true
            let input = StackAnalyzer.Input(face: face.luma, cb: face.cb, cr: face.cr, sY: L.sY * 1000, sX: L.sX * 1000,
                                            material: material, knownThickness: knownThickness, catalog: catalog, onFace: face.onFace,
                                            pitchRows: face.onFace, stackRows: face.onFace)
            analysisQueue.async {
                let c = StackAnalyzer.analyze(input)
                self.queue.async { self.liveBusy = false }
                DispatchQueue.main.async { self.liveCount = c.count }
            }
        }
        if let since = endSeenAt, now - since > SweepRows.Tuning.restSeconds, rested, covered > 40 {
            LogStore.shared.write("sweep ends by itself: both ends seen for \(String(format: "%.1f", now - since)) s, view at rest", category: "stock")
            finishNow()
        }
    }

    /// Sharpness of a profile: mean squared difference between neighbouring rows.
    private static func sharpness(_ q: [Double]) -> Double {
        var s = 0.0, n = 0.0
        for i in 1..<max(1, q.count) where q[i].isFinite && q[i - 1].isFinite {
            let d = q[i] - q[i - 1]
            s += d * d
            n += 1
        }
        return n > 0 ? s / n : 0
    }

    /// Row shift (sub-row) that best aligns this frame's profile with what is already in the
    /// mosaic, searched within about 0.8 mm of the tracking's prediction. Nil when there is too
    /// little overlap or no structure to align on.
    private func registration(q: [Double], r0: Int, mosaic: SweepMosaic, cols: [Int], sY: Double) -> Double? {
        guard !mosaic.isEmpty else { return nil }
        let S = max(3, Int((0.0008 / sY).rounded()))
        let lo = max(r0, mosaic.rowMin - S), hi = min(r0 + q.count - 1, mosaic.rowMax + S)
        guard hi - lo >= Int(0.03 / sY) else { return nil }
        let colRange = (cols.min() ?? 0)..<((cols.max() ?? 0) + 1)
        var m: [Int: Double] = [:]
        for r in (lo - S)...(hi + S) {
            if let v = mosaic.rowMean(r, cols: colRange) { m[r] = v }
        }
        // Gradients make the match ignore slow brightness changes between frames.
        func grad(_ f: (Int) -> Double?, _ r: Int) -> Double? {
            guard let a = f(r + 1), let b = f(r - 1) else { return nil }
            return a - b
        }
        let qf: (Int) -> Double? = { r in
            let j = r - r0
            guard j >= 0, j < q.count, q[j].isFinite else { return nil }
            return q[j]
        }
        let mf: (Int) -> Double? = { m[$0] }
        var scores: [Double] = []
        for e in -S...S {
            var sab = 0.0, saa = 0.0, sbb = 0.0, n = 0
            for r in lo...hi {
                guard let a = grad(qf, r), let b = grad(mf, r + e) else { continue }
                sab += a * b
                saa += a * a
                sbb += b * b
                n += 1
            }
            if n < Int(0.02 / sY) || saa <= 1e-9 || sbb <= 1e-9 {
                scores.append(-1)
            } else {
                scores.append(sab / (saa * sbb).squareRoot() - 0.02 * Double(abs(e)))
            }
        }
        guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[best] > 0.3 else { return nil }
        var shift = Double(best - S)
        if best > 0, best < scores.count - 1, scores[best - 1] > -1, scores[best + 1] > -1 {
            let a = scores[best - 1], b = scores[best], c = scores[best + 1]
            let den = a - 2 * b + c
            if abs(den) > 1e-9 { shift += max(-0.5, min(0.5, 0.5 * (a - c) / den)) }
        }
        return shift
    }

    /// One state per 5 mm of the sweep for the coverage bar (rows that wait are drawn as off).
    private func ribbon(states: [SweepRows.State], sY: Double) -> [UInt8] {
        guard !states.isEmpty else { return [] }
        let bin = max(1, Int(0.005 / sY))
        var out: [UInt8] = []
        var r = 0
        while r < states.count {
            var counts = [0, 0, 0, 0]
            for k in r..<min(states.count, r + bin) {
                let st = states[k] == .pending ? SweepRows.State.off : states[k]
                counts[Int(st.rawValue)] += 1
            }
            let best = counts.indices.max(by: { counts[$0] < counts[$1] }) ?? 0
            out.append(UInt8(best))
            r += bin
        }
        return out
    }

    private func updateFloor(_ frame: ARFrame) {
        var best: Double?
        for case let a as ARPlaneAnchor in frame.anchors where a.alignment == .horizontal {
            let y = Double(a.transform.columns.3.y)
            let isFloor = a.classification == .floor
            let big = a.planeExtent.width * a.planeExtent.height > 0.25
            guard isFloor || (big && y < Double(frame.camera.transform.columns.3.y) - 0.4) else { continue }
            best = min(best ?? y, y)
        }
        if let best { floorY = best }
    }

    // MARK: Finish

    private func finishNow() {
        guard !finishing else { return }
        finishing = true
        guard let L = lock, let mosaic,
              let face = mosaic.build(softRows: SweepRows.softRows(distance: L.lockDistance, sYmm: L.sY * 1000)) else {
            finishing = false
            DispatchQueue.main.async { self.phase = .aiming }
            return
        }
        DispatchQueue.main.async { self.phase = .finishing; Haptics.success() }
        // What the LiDAR made of the rows, for the log and the saved result: the next rule
        // change can be tried on it.
        let sYmm = L.sY * 1000
        let ends = SweepRows.stackEnds(states: face.states, sYmm: sYmm)
        let softMM = Double(SweepRows.softRows(distance: L.lockDistance, sYmm: sYmm)) * sYmm
        var stateMM = [Double](repeating: 0, count: 5)
        for st in face.states { stateMM[Int(st.rawValue)] += sYmm }
        let runText = ends.found ? "rows \(ends.first)..\(ends.last)" : "none"
        LogStore.shared.write("sweep rows: \(face.states.count) of \(String(format: "%.3f", sYmm)) mm, stack \(Int(stateMM[1])) mm, off \(Int(stateMM[2])), floor \(Int(stateMM[3])), waiting \(Int(stateMM[4])), unseen \(Int(stateMM[0])), run \(runText), ends \(ends.top)/\(ends.bottom) floor \(ends.floor), soft end \(String(format: "%.1f", softMM)) mm, LiDAR trusted \(face.onFace != nil)", category: "stock")
        LogStore.shared.write("sweep row kinds: \(SweepRows.runLengths(kinds: face.kinds, floor: face.floor))", category: "stock")
        let rowInfo: [String: Double] = [
            "soft_end_mm": softMM, "stack_first_row": Double(ends.first), "stack_last_row": Double(ends.last),
            "stack_top_seen": ends.top ? 1.0 : 0.0, "stack_bottom_seen": ends.bottom ? 1.0 : 0.0,
            "stack_floor": ends.floor ? 1.0 : 0.0, "rows_stack_mm": stateMM[1], "rows_off_mm": stateMM[2],
            "rows_floor_mm": stateMM[3], "rows_waiting_mm": stateMM[4], "rows_unseen_mm": stateMM[0],
        ]
        let material = self.material, known = self.knownThickness, catalog = self.catalog
        let snapshot = self.snapshot
        let recorder = self.recorder
        self.recorder = nil
        let sweepDir: URL? = recorder.map { rec in
            let meta = StockSweepMeta(normal: [L.n.x, L.n.y, L.n.z], d: L.d, origin: [L.origin.x, L.origin.y, L.origin.z],
                                      u: [L.u.x, L.u.y, L.u.z], v: [L.v.x, L.v.y, L.v.z], sY: L.sY, sX: L.sX, cols: L.cols,
                                      firstRow: face.firstRow, fromDepth: L.fromDepth, planeInliers: L.planeInliers,
                                      planeRmsMM: L.planeRmsMM, edgeScore: L.edgeScore, lockDistance: L.lockDistance,
                                      floorY: floorY,
                                      guide: [Double(guideRect.minX), Double(guideRect.minY), Double(guideRect.width), Double(guideRect.height)],
                                      viewport: [Double(viewportSize.width), Double(viewportSize.height)],
                                      material: material.rawValue, knownThickness: known, catalog: catalog, framesProcessed: frames)
            return rec.finish(meta: meta)
        }
        analysisQueue.async {
            let t0 = CACurrentMediaTime()
            let input = StackAnalyzer.Input(face: face.luma, cb: face.cb, cr: face.cr, sY: L.sY * 1000, sX: L.sX * 1000,
                                            material: material, knownThickness: known, catalog: catalog, onFace: face.onFace,
                                            pitchRows: face.onFace, stackRows: face.onFace)
            var c = StackAnalyzer.analyze(input)
            if !L.fromDepth { c.reasons.append(StockCopy.noDepth) }
            let ms = (CACurrentMediaTime() - t0) * 1000
            // Test stacks: the same face with Auto thickness as well.
            var auto: StackCount?
            if sweepDir != nil, known != nil {
                var autoInput = input
                autoInput.knownThickness = nil
                let a = StackAnalyzer.analyze(autoInput)
                LogStore.shared.write("sweep count auto: \(a.count) \(a.confidence.rawValue), pitch \(String(format: "%.2f", a.thicknessMM)) mm", category: "stock")
                auto = a
            }
            LogStore.shared.write("sweep count: \(c.count) \(c.bundleCounts) \(c.confidence.rawValue), pitch \(String(format: "%.2f", c.thicknessMM)) mm, snapped \(c.snappedMM ?? -1), face \(face.luma.width)x\(face.luma.height), on-face \(face.onFace.map { "\($0.filter { $0 }.count)/\($0.count)" } ?? "none"), \(Int(ms)) ms", category: "stock")
            var photo: UIImage?
            var data: Data?
            if let snapshot {
                photo = UIImage(cgImage: snapshot, scale: 1, orientation: .right)
                let ci = CIImage(cgImage: snapshot)
                data = CIContext().heifRepresentation(of: ci, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB(), options: [:])
            }
            var geometry: [String: Double] = ["lock_distance_m": L.lockDistance, "plane_inliers": L.planeInliers,
                                              "plane_rms_mm": L.planeRmsMM, "edge_score": L.edgeScore,
                                              "s_y_mm": L.sY * 1000, "s_x_mm": L.sX * 1000, "analysis_ms": ms,
                                              "first_row": Double(face.firstRow)]
            for (key, value) in rowInfo { geometry[key] = value }
            let model = StockReviewModel(count: c, face: face.luma, cb: face.cb, cr: face.cr, onFace: face.onFace, photo: photo,
                                         material: material, knownThickness: known, method: "sweep", photoData: data,
                                         geometry: geometry,
                                         catalog: catalog, autoCount: auto, sweepDir: sweepDir, pitchRows: face.onFace,
                                         stackRows: face.onFace)
            DispatchQueue.main.async { self.result = model }
        }
    }

    private static func cgImage(_ buffer: CVPixelBuffer) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: buffer)
        return CIContext().createCGImage(ci, from: ci.extent)
    }
}

/// Camera pose helpers. ARKit's camera axes are x right, y up, z towards the viewer; the
/// counter's camera axes are x right, y down, z forward (like the image).
struct CameraPose {
    let R: simd_double3x3
    let position: SIMD3<Double>

    init(_ m: simd_float4x4) {
        func d3(_ c: SIMD4<Float>) -> SIMD3<Double> { SIMD3(Double(c.x), Double(c.y), Double(c.z)) }
        R = simd_double3x3(columns: (d3(m.columns.0), d3(m.columns.1), d3(m.columns.2)))
        position = d3(m.columns.3)
    }

    @inline(__always) private func flip(_ p: SIMD3<Double>) -> SIMD3<Double> { SIMD3(p.x, -p.y, -p.z) }

    func toWorld(_ p: SIMD3<Double>) -> SIMD3<Double> { R * flip(p) + position }
    func dirToWorld(_ d: SIMD3<Double>) -> SIMD3<Double> { R * flip(d) }
    func toCamera(_ P: SIMD3<Double>) -> SIMD3<Double> { flip(R.transpose * (P - position)) }
    func dirToCamera(_ D: SIMD3<Double>) -> SIMD3<Double> { flip(R.transpose * D) }
}
