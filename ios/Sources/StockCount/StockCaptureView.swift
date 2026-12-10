import AVFoundation
import SwiftUI
import UIKit

/// Everything the review screen needs about one count.
struct StockReviewModel: Identifiable {
    let id = UUID()
    var count: StackCount
    var face: FloatImage
    var cb: FloatImage?
    var cr: FloatImage?
    var onFace: [Bool]?
    var photo: UIImage?
    var material: StockMaterial
    var knownThickness: Double?
    var method: String
    var photoData: Data?
    var geometry: [String: Double] = [:]
    var depth: DepthImage? = nil
    /// The thickness list the count snapped to.
    var catalog: [Double] = []
    /// The same face counted with Auto thickness (test stacks, when a thickness was chosen).
    var autoCount: StackCount? = nil
    /// Raw sweep frames and sweep.json (test stacks), in a temporary folder.
    var sweepDir: URL? = nil
    /// The rows the sheet pitch was chosen on (see StackAnalyzer.Input.pitchRows), so a recount
    /// on the review screen chooses it the same way.
    var pitchRows: [Bool]? = nil
    /// The rows the LiDAR puts on the stack, not widened (see StackAnalyzer.Input.stackRows), for
    /// the same recount.
    var stackRows: [Bool]? = nil
}

/// Runs the counter on a photo (off the main thread).
enum StockPhotoAnalysis {
    /// `roi` is the guide box as a normalized rectangle (0..1) of the sensor image.
    static func run(photo: StackPhoto, roi: CGRect, material: StockMaterial, knownThickness: Double?, catalog: [Double],
                    alsoAuto: Bool = false) -> StockReviewModel? {
        let W = CGFloat(photo.image.width), H = CGFloat(photo.image.height)
        let roiPx = CGRect(x: roi.minX * W, y: roi.minY * H, width: roi.width * W, height: roi.height * H)
        // The box only points at the stack: the counter looks for the stack's real ends up to one
        // box height beyond it. So the crop is the box grown by its own width to the left and
        // right and by its own height above and below, cut to the photo (often all of it).
        let crop = roiPx.insetBy(dx: -roiPx.width, dy: -roiPx.height)
        let tPlanes = CACurrentMediaTime()
        guard let planes = StockImageIO.planes(from: photo.image, crop: crop) else { return nil }
        let planesMs = (CACurrentMediaTime() - tPlanes) * 1000
        LogStore.shared.write("photo input: \(material.rawValue), thickness \(knownThickness.map { String($0) } ?? "auto"), box \(String(format: "%.0fx%.0f", Double(roiPx.width), Double(roiPx.height))), crop \(planes.luma.width)x\(planes.luma.height) at \(planes.originX),\(planes.originY) of \(photo.image.width)x\(photo.image.height), planes \(Int(planesMs)) ms", category: "stock")
        let ox = Double(planes.originX), oy = Double(planes.originY)
        var K = photo.intrinsics
        K.cx -= ox
        K.cy -= oy
        let local = StackRect(x0: Double(roiPx.minX) - ox, y0: Double(roiPx.minY) - oy, x1: Double(roiPx.maxX) - ox, y1: Double(roiPx.maxY) - oy)
        let t0 = CACurrentMediaTime()
        let shot = StackGeometry.analyzeShot(StackGeometry.ShotInput(
            gray: planes.luma, cb: planes.cb, cr: planes.cr, intrinsics: K, depth: photo.depth,
            depthIntrinsics: photo.depthIntrinsics, roi: local, material: material,
            knownThickness: knownThickness, catalog: catalog))
        let ms = (CACurrentMediaTime() - t0) * 1000
        let c = shot.count
        LogStore.shared.write("photo count: \(c.count) \(c.bundleCounts) \(c.confidence.rawValue), pitch \(String(format: "%.2f", c.thicknessMM)) mm, snapped \(c.snappedMM ?? -1), face \(shot.rect.face.width)x\(shot.rect.face.height), sY \(String(format: "%.3f", shot.rect.sY)), dist \(String(format: "%.2f", shot.rect.distanceM)) m, tilt \(String(format: "%.0f", shot.rect.tiltDeg)), plane \(shot.plane.fromDepth) inliers \(String(format: "%.2f", shot.plane.inliers)) rms \(String(format: "%.1f", shot.plane.rmsMM)) mm, edge score \(String(format: "%.2f", shot.edgeScore)), on-face \(shot.onFace.map { "\($0.filter { $0 }.count)/\($0.count)" } ?? "none"), \(Int(ms)) ms", category: "stock")
        // Test stacks: the same face counted with Auto thickness too, to see whether the chosen
        // thickness was right and how Auto does on real sheets.
        var autoCount: StackCount?
        if alsoAuto, knownThickness != nil {
            let a = StackAnalyzer.analyze(StackAnalyzer.Input(face: shot.rect.face, cb: shot.rect.cb, cr: shot.rect.cr, sY: shot.rect.sY,
                                                              sX: shot.rect.sX, material: material, knownThickness: nil,
                                                              catalog: catalog, onFace: shot.onFace, stackRows: shot.stackRows))
            LogStore.shared.write("photo count auto: \(a.count) \(a.confidence.rawValue), pitch \(String(format: "%.2f", a.thicknessMM)) mm", category: "stock")
            autoCount = a
        }
        let thumb = UIImage(cgImage: photo.image, scale: 1, orientation: .right)
        // Everything needed to replay this shot on a computer from photo.heic (which carries the
        // depth map): the guide box, the crop, the camera and depth intrinsics, the image sizes.
        var geometry: [String: Double] = ["distance_m": shot.rect.distanceM, "tilt_deg": shot.rect.tiltDeg,
                                          "plane_inliers": shot.plane.inliers, "plane_rms_mm": shot.plane.rmsMM,
                                          "edge_score": shot.edgeScore, "s_y_mm": shot.rect.sY, "s_x_mm": shot.rect.sX,
                                          "analysis_ms": ms,
                                          "roi_x0": Double(roi.minX), "roi_y0": Double(roi.minY), "roi_x1": Double(roi.maxX), "roi_y1": Double(roi.maxY),
                                          "image_w": Double(W), "image_h": Double(H),
                                          "fx": photo.intrinsics.fx, "fy": photo.intrinsics.fy, "cx": photo.intrinsics.cx, "cy": photo.intrinsics.cy]
        if let kd = photo.depthIntrinsics {
            geometry["depth_fx"] = kd.fx
            geometry["depth_fy"] = kd.fy
            geometry["depth_cx"] = kd.cx
            geometry["depth_cy"] = kd.cy
        }
        if let d = photo.depth {
            geometry["depth_w"] = Double(d.width)
            geometry["depth_h"] = Double(d.height)
        }
        // The crop the counter was given, normalized to the sensor image like the box.
        geometry["crop_x0"] = ox / Double(W)
        geometry["crop_y0"] = oy / Double(H)
        geometry["crop_x1"] = (ox + Double(planes.luma.width)) / Double(W)
        geometry["crop_y1"] = (oy + Double(planes.luma.height)) / Double(H)
        // What the LiDAR found along the stacking axis: the stack's ends in mm from the box centre
        // on the plane, whether each end was seen, and the sheets that fit in that height.
        if let span = shot.span {
            geometry["span_v0"] = span.v0
            geometry["span_v1"] = span.v1
            geometry["span_far0"] = span.far0
            geometry["span_far1"] = span.far1
            geometry["span_closed_start"] = span.closedStart ? 1 : 0
            geometry["span_closed_end"] = span.closedEnd ? 1 : 0
            geometry["span_cut_start"] = span.cutStart ? 1 : 0
            geometry["span_cut_end"] = span.cutEnd ? 1 : 0
            let fitText = shot.heightSheets.map { "\($0.lowerBound) to \($0.upperBound)" } ?? "none"
            let lineText = (c.lineCounts ?? []).map { String($0) }.joined(separator: " ")
            LogStore.shared.write("photo stack: LiDAR height \(Int(span.heightLo.rounded())) to \(Int(span.heightHi.rounded())) mm, ends seen \(span.closedStart) \(span.closedEnd), picture edge \(span.cutStart) \(span.cutEnd), sheets by height \(fitText), from the face \(c.fromFace ?? 0), averaged count \(c.fusedCount ?? -1), lines [\(lineText)] used \(c.byLines ?? false)", category: "stock")
        }
        if let fit = shot.heightSheets {
            geometry["height_sheets_lo"] = Double(fit.lowerBound)
            geometry["height_sheets_hi"] = Double(fit.upperBound)
        }
        return StockReviewModel(count: c, face: shot.rect.face, cb: shot.rect.cb, cr: shot.rect.cr, onFace: shot.onFace,
                                photo: thumb, material: material, knownThickness: knownThickness, method: "photo",
                                photoData: photo.fileData, geometry: geometry, depth: photo.depth, catalog: catalog, autoCount: autoCount,
                                stackRows: shot.stackRows)
    }
}

/// The camera preview layer inside SwiftUI.
final class PreviewBridge {
    weak var layer: AVCaptureVideoPreviewLayer?

    /// Normalized sensor rectangle of a rectangle in the preview's own coordinates.
    func sensorRect(fromViewRect rect: CGRect) -> CGRect? {
        guard let layer else { return nil }
        let r = layer.metadataOutputRectConverted(fromLayerRect: rect)
        return r.isNull || r.isEmpty ? nil : r
    }
}

struct StockCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let bridge: PreviewBridge

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspectFill
        if let c = v.previewLayer.connection, c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        bridge.layer = v.previewLayer
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        if let c = uiView.previewLayer.connection, c.isVideoRotationAngleSupported(90), c.videoRotationAngle != 90 {
            c.videoRotationAngle = 90
        }
        bridge.layer = uiView.previewLayer
    }
}

/// Photo Count: frame the stack's edges in the box, pick the material (and the thickness if
/// known), take one photo, check the count. Opened from Test a Stack (`sample` set), the material
/// and thickness are fixed and the result goes back to the test instead of the review screen.
struct StockCaptureView: View {
    @EnvironmentObject var store: StockStore
    @StateObject private var camera = StockCamera()
    @State private var bridge = PreviewBridge()
    @State private var material: StockMaterial = .plywood
    @State private var thickness: Double = 0          // 0 = Auto
    @State private var box: CGRect = .zero
    @State private var busy = false
    @State private var review: StockReviewModel?
    @State private var failure: String?
    let onClose: () -> Void
    var sample: StockSampleSetup? = nil
    var onSample: ((StockReviewModel) -> Void)? = nil

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()
                StockCameraPreview(session: camera.session, bridge: bridge)
                    .ignoresSafeArea()
                // The box lives in the preview's own coordinates (the whole screen, like the
                // preview), so what is counted is what is inside the box as drawn. In the safe
                // area's coordinates the counted part sat higher than the drawn box, by the top
                // inset, and the lowest sheets in the box were left out.
                GeometryReader { screen in
                    GuideBox(box: $box, bounds: screen.frame(in: .local))
                }
                .ignoresSafeArea()
                VStack(spacing: 10) {
                    topBar
                    Spacer()
                    status
                    counting
                    bottomBar
                }
                .padding()
                if busy {
                    ZStack {
                        Color.black.opacity(0.45).ignoresSafeArea()
                        ProgressView(StockCopy.analysing).tint(.white).foregroundStyle(.white)
                            .padding(24).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                    }
                }
            }
            .onAppear {
                if box == .zero { box = Self.defaultBox(safe: geo.size, insets: geo.safeAreaInsets) }
                if let sample {
                    material = sample.material
                    thickness = sample.thicknessMM ?? 0
                } else {
                    material = store.settings.lastMaterial
                    thickness = store.settings.lastThickness[material.rawValue] ?? 0
                }
                camera.start()
            }
            .onChange(of: box) { _, newBox in
                if let r = bridge.sensorRect(fromViewRect: newBox) { camera.setDistanceROI(r) }
            }
        }
        .onDisappear { camera.setTorch(false); camera.stop() }
        .statusBarHidden()
        .fullScreenCover(item: $review) { model in
            StockReviewView(model: model, onDone: { saved in
                review = nil
                if saved { onClose() }
            })
            .environmentObject(store)
        }
    }

    private var topBar: some View {
        VStack(spacing: 8) {
            HStack {
                Button { onClose() } label: {
                    Image(systemName: "xmark").font(.headline).padding(10).background(.ultraThinMaterial, in: Circle())
                }
                Spacer()
                Button { camera.setTorch(!camera.torchOn) } label: {
                    Label(StockCopy.torch, systemImage: camera.torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                        .padding(.horizontal, 12).padding(.vertical, 8).background(.ultraThinMaterial, in: Capsule())
                }
            }
            if sample == nil {
                Picker(StockCopy.material, selection: $material) {
                    ForEach(StockMaterial.allCases) { Text(StockCopy.materialName($0)).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: material) { _, m in
                    thickness = store.settings.lastThickness[m.rawValue] ?? 0
                    store.settings.lastMaterial = m
                }
            }
        }
        .foregroundStyle(.white)
    }

    /// What this photo will be counted as, right above the shutter where it cannot be missed: the
    /// material and the thickness. Tapping it opens the thickness choice. In a test the choices
    /// were made on the first step and are only shown.
    @ViewBuilder private var counting: some View {
        if let sample {
            CountingCapsule(text: StockCopy.sampleSetupLine(sample))
        } else {
            Menu {
                Picker(StockCopy.thickness, selection: $thickness) {
                    Text(StockCopy.auto).tag(0.0)
                    ForEach(store.thicknessChoices(material, current: thickness), id: \.self) { Text(StockCopy.mm($0)).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                CountingCapsule(text: StockCopy.countingAs(material, thickness: thickness > 0 ? thickness : nil), choice: true)
            }
            .onChange(of: thickness) { _, t in store.settings.lastThickness[material.rawValue] = t }
        }
    }

    /// The default box, in the preview's coordinates (`safe` is the safe area's size, `insets`
    /// its insets on the screen). It fills the part of the preview that the controls leave free,
    /// below the material row and above the status lines, because that is where people aim the
    /// stack.
    private static func defaultBox(safe: CGSize, insets: EdgeInsets) -> CGRect {
        // What the controls take inside the safe area, with their padding and room for the box's
        // corner handles: the close button and the material row above; the status lines, the
        // capsule and the shutter below.
        let above: CGFloat = 124, below: CGFloat = 282
        let w = safe.width * 0.84
        let h = max(160, safe.height - above - below)
        return CGRect(x: insets.leading + (safe.width - w) / 2, y: insets.top + above, width: w, height: h)
    }

    private var status: some View {
        VStack(spacing: 4) {
            if let e = camera.errorText ?? failure {
                Text(e).font(.callout.bold()).foregroundStyle(.yellow)
            } else if !camera.hasLiDAR && camera.ready {
                Text(StockCopy.noLiDAR).font(.footnote).foregroundStyle(.yellow)
            }
            if let d = camera.distance {
                let hint = distanceHint(d)
                Text("\(StockCopy.distance(d))  \(hint)").font(.headline.monospacedDigit())
                    .foregroundStyle(hint == StockCopy.goodDistance ? Color.white : Color.yellow)
            }
            Text(StockCopy.guideHint).font(.footnote)
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .padding(10)
        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
    }

    private func distanceHint(_ d: Double) -> String {
        if d < 0.35 { return StockCopy.tooClose }
        if d > 2.2 { return StockCopy.tooFar }
        // Thin sheets need the phone closer: each sheet should cover about six photo pixels.
        if thickness > 0 {
            let limit = StackGeometry.maxPhotoDistance(thicknessMM: thickness)
            if d > limit { return StockCopy.closerForThin(thicknessMM: thickness, limit: limit) }
        }
        return StockCopy.goodDistance
    }

    private var bottomBar: some View {
        Button {
            shoot()
        } label: {
            ZStack {
                Circle().fill(.white).frame(width: 74, height: 74)
                Circle().stroke(.white, lineWidth: 4).frame(width: 86, height: 86)
                Text(StockCopy.shoot).font(.caption.bold()).foregroundStyle(.black)
            }
        }
        .disabled(!camera.ready || busy)
        .padding(.bottom, 8)
    }

    private func shoot() {
        guard let roi = bridge.sensorRect(fromViewRect: box) else { return }
        busy = true
        failure = nil
        Haptics.tap()
        let m = material, t = thickness > 0 ? thickness : nil, catalog = store.settings.catalog(material)
        let testing = sample != nil
        // What the screen showed when the shutter was pressed.
        let shown = camera.distance.map { "\(StockCopy.distance($0)) (\(distanceHint($0)))" } ?? "no reading"
        LogStore.shared.write("photo shot: live distance \(shown)", category: "stock")
        camera.capture { result in
            switch result {
            case .failure(let error):
                busy = false
                failure = error.localizedDescription
                Haptics.error()
            case .success(let photo):
                DispatchQueue.global(qos: .userInitiated).async {
                    let model = StockPhotoAnalysis.run(photo: photo, roi: roi, material: m, knownThickness: t, catalog: catalog,
                                                       alsoAuto: testing)
                    DispatchQueue.main.async {
                        busy = false
                        if let model {
                            Haptics.success()
                            if let onSample {
                                onSample(model)
                            } else {
                                review = model
                            }
                        } else {
                            failure = StockCopy.photoFailed
                            Haptics.error()
                        }
                    }
                }
            }
        }
    }
}

/// What the next count will use, drawn large right above the shutter or the sweep's Start
/// button: the material and the thickness. `choice` adds the mark of a menu.
struct CountingCapsule: View {
    let text: String
    var choice = false

    var body: some View {
        HStack(spacing: 6) {
            Text(text).font(.title3.bold())
            if choice {
                Image(systemName: "chevron.up.chevron.down").font(.footnote.bold())
            }
        }
        .foregroundStyle(.black)
        .padding(.horizontal, 18).padding(.vertical, 10)
        .background(Color.yellow, in: Capsule())
    }
}

/// The framing box with draggable corners.
struct GuideBox: View {
    @Binding var box: CGRect
    let bounds: CGRect
    @State private var start: CGRect?

    var body: some View {
        ZStack(alignment: .topLeading) {
            Path { p in
                p.addRect(bounds)
                p.addRect(box)
            }
            .fill(.black.opacity(0.35), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)
            Rectangle()
                .stroke(.yellow, lineWidth: 2)
                .frame(width: max(box.width, 1), height: max(box.height, 1))
                .offset(x: box.minX, y: box.minY)
                .allowsHitTesting(false)
            handle(at: CGPoint(x: box.minX, y: box.minY), corner: 0)
            handle(at: CGPoint(x: box.maxX, y: box.minY), corner: 1)
            handle(at: CGPoint(x: box.minX, y: box.maxY), corner: 2)
            handle(at: CGPoint(x: box.maxX, y: box.maxY), corner: 3)
        }
        .frame(width: bounds.width, height: bounds.height, alignment: .topLeading)
    }

    private func handle(at p: CGPoint, corner: Int) -> some View {
        Circle()
            .fill(.yellow)
            .frame(width: 26, height: 26)
            .contentShape(Rectangle().size(width: 56, height: 56).offset(x: -15, y: -15))
            .offset(x: p.x - 13, y: p.y - 13)
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { g in
                    let s = start ?? box
                    if start == nil { start = box }
                    var r = s
                    let minSide: CGFloat = 80
                    switch corner {
                    case 0:
                        r.origin.x = min(s.maxX - minSide, max(bounds.minX, s.minX + g.translation.width))
                        r.origin.y = min(s.maxY - minSide, max(bounds.minY, s.minY + g.translation.height))
                        r.size = CGSize(width: s.maxX - r.minX, height: s.maxY - r.minY)
                    case 1:
                        let maxX = max(s.minX + minSide, min(bounds.maxX, s.maxX + g.translation.width))
                        r.origin.y = min(s.maxY - minSide, max(bounds.minY, s.minY + g.translation.height))
                        r.size = CGSize(width: maxX - s.minX, height: s.maxY - r.minY)
                    case 2:
                        r.origin.x = min(s.maxX - minSide, max(bounds.minX, s.minX + g.translation.width))
                        let maxY = max(s.minY + minSide, min(bounds.maxY, s.maxY + g.translation.height))
                        r.size = CGSize(width: s.maxX - r.minX, height: maxY - s.minY)
                    default:
                        let maxX = max(s.minX + minSide, min(bounds.maxX, s.maxX + g.translation.width))
                        let maxY = max(s.minY + minSide, min(bounds.maxY, s.maxY + g.translation.height))
                        r.size = CGSize(width: maxX - s.minX, height: maxY - s.minY)
                    }
                    box = r
                }
                .onEnded { _ in start = nil })
    }
}
