import SwiftUI
import UIKit

/// Check the count: the straightened stack edges with every counted sheet marked. Tap a slot to
/// add or remove a sheet, recount with a chosen thickness, pick the size, save.
struct StockReviewView: View {
    @EnvironmentObject var store: StockStore
    let model: StockReviewModel
    let onDone: (Bool) -> Void

    @State private var count: StackCount
    @State private var faceImage: CGImage?
    @State private var offset = 0
    @State private var zoom: ZoomLevel = .fit
    @State private var thickness: Double
    @State private var usedThickness: Double?
    @State private var size: SheetSize?
    @State private var note = ""
    @State private var busy = false
    @State private var showPhoto = false
    @State private var checking = false
    @State private var checkDone = false
    /// The counter's own sheet flags after the last (re)count, before any change by hand.
    @State private var countedSheets: [Bool]

    enum ZoomLevel: String, CaseIterable, Identifiable {
        case fit, medium, close
        var id: String { rawValue }
    }

    init(model: StockReviewModel, onDone: @escaping (Bool) -> Void) {
        self.model = model
        self.onDone = onDone
        _count = State(initialValue: model.count)
        _countedSheets = State(initialValue: model.count.slots.map(\.sheet))
        _thickness = State(initialValue: model.knownThickness ?? model.count.snappedMM ?? 0)
        _usedThickness = State(initialValue: model.knownThickness)
    }

    private var total: Int { max(0, count.count + offset) }
    /// Whether any sheet flag differs from the counter's own after the last (re)count. A check
    /// that confirms every mark, or a slot tapped twice, is no change.
    private var slotsChanged: Bool { count.slots.map(\.sheet) != countedSheets }
    private var adjusted: Bool { slotsChanged || offset != 0 }
    /// Which thickness this count used, shown under the count: the chosen one, or Auto with what
    /// it measured.
    private var thicknessLine: String {
        if let t = usedThickness { return StockCopy.countedAs(t) }
        return StockCopy.countedAuto(measured: count.thicknessMM)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    if !count.reasons.isEmpty || !endWarnings.isEmpty { reasons }
                    viewer
                    thicknessControls
                    details
                }
                .padding()
            }
            .navigationTitle(StockCopy.reviewTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(StockCopy.retake) { onDone(false) }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(StockCopy.saveShort) { save() }.bold().disabled(busy)
                }
            }
            .overlay {
                if busy {
                    ProgressView(StockCopy.analysing)
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .sheet(isPresented: $showPhoto) {
                if let photo = model.photo {
                    ZoomableImage(image: photo).ignoresSafeArea()
                }
            }
            .fullScreenCover(isPresented: $checking) {
                StockCheckView(face: model.face, cb: model.cb, cr: model.cr, onFace: model.onFace, slots: count.slots,
                               pitchPx: count.pitchPx, reading: model.method, variant: usedThickness == nil ? "auto" : "chosen") { session in
                    if let session {
                        for i in count.slots.indices where i < session.slots.count { count.slots[i].sheet = session.slots[i].sheet }
                        count.recount()
                        offset = session.record.extraAbove + session.record.extraBelow + session.record.groupOffset
                        checkDone = true
                        LogStore.shared.write("review check: \(session.record.appCount) -> \(session.record.checkedCount), complete \(session.record.complete), \(session.record.answers.count) answers in \(Int(session.record.seconds)) s", category: "stock")
                    }
                    checking = false
                }
            }
        }
        .onAppear {
            if size == nil { size = store.settings.lastSize[model.material.rawValue] ?? store.settings.sizes.first }
            if faceImage == nil { faceImage = StockImageIO.uiImage(luma: model.face, cb: model.cb, cr: model.cr, maxSide: 8192)?.cgImage }
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("\(total)")
                    .font(.system(size: 56, weight: .bold, design: .rounded).monospacedDigit())
                Text(total == 1 ? StockCopy.sheet : StockCopy.sheets).font(.title3)
                Spacer()
                VStack(spacing: 6) {
                    Button { offset += 1; Haptics.selection() } label: {
                        Text(StockCopy.plusOne).font(.headline).frame(width: 52, height: 34)
                    }
                    .buttonStyle(.bordered)
                    Button { offset -= 1; Haptics.selection() } label: {
                        Text(StockCopy.minusOne).font(.headline).frame(width: 52, height: 34)
                    }
                    .buttonStyle(.bordered)
                    .disabled(total == 0)
                }
            }
            Text(thicknessLine).font(.headline)
            HStack(spacing: 8) {
                confidenceBadge
                Text("\(StockCopy.materialName(model.material)), \(StockCopy.methodName(model.method).lowercased())")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            // With Auto the line above already gives the measured thickness.
            if usedThickness != nil, count.thicknessMM > 0 {
                Text(StockCopy.measuredThickness(count.thicknessMM)).font(.footnote)
            }
            if count.heightMM > 0 {
                Text(StockCopy.stackHeight(count.heightMM)).font(.footnote)
            }
            if count.bundleCounts.count > 1 {
                Text(StockCopy.bundles(count.bundleCounts, total: count.count)).font(.footnote)
            }
            if adjusted {
                Label(StockCopy.adjusted, systemImage: "hand.tap").font(.footnote).foregroundStyle(.orange)
            }
        }
    }

    private var confidenceBadge: some View {
        let (text, color): (String, Color) = {
            switch count.confidence {
            case .high: return (StockCopy.confidenceHigh, .green)
            case .medium: return (StockCopy.confidenceMedium, .orange)
            case .low: return (StockCopy.confidenceLow, .red)
            case .none: return (StockCopy.confidenceNone, .gray)
            }
        }()
        return Text(text)
            .font(.caption.bold())
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }

    /// LiDAR sees stack face beyond the counted sheets (hidden once the check was done).
    private var endWarnings: [String] {
        guard !checkDone, let u = StockConsensus.uncountedFace(onFace: model.onFace, slots: count.slots, sY: count.sY,
                                                                blurMM: model.method == "sweep" ? 5 : 12) else { return [] }
        var out: [String] = []
        if u.above >= 0.75 { out.append(StockCopy.moreAbove(u.above)) }
        if u.below >= 0.75 { out.append(StockCopy.moreBelow(u.below)) }
        return out
    }

    private var reasons: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array((endWarnings + count.reasons).enumerated()), id: \.offset) { _, r in
                Label(r, systemImage: "exclamationmark.triangle").font(.footnote)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Face viewer

    private var viewer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(StockCopy.face).font(.headline)
                Spacer()
                if model.photo != nil {
                    Button(StockCopy.photo) { showPhoto = true }.font(.footnote)
                }
            }
            Picker(StockCopy.zoom, selection: $zoom) {
                Text(StockCopy.zoomFit).tag(ZoomLevel.fit)
                Text(StockCopy.zoomMedium).tag(ZoomLevel.medium)
                Text(StockCopy.zoomClose).tag(ZoomLevel.close)
            }
            .pickerStyle(.segmented)
            Text(StockCopy.tapHint).font(.caption).foregroundStyle(.secondary)
            Button { checking = true } label: {
                Label(StockCopy.checkSheetBySheet, systemImage: "checklist").frame(maxWidth: .infinity, minHeight: 40)
            }
            .buttonStyle(.bordered)
            .disabled(count.count == 0 || busy)
            FaceSlotsView(image: faceImage, rows: model.face.height, slots: count.slots, onFace: model.onFace,
                          scale: rowScale, onTap: toggleSlot(atRow:))
                .frame(height: 440)
                .background(Color.black, in: RoundedRectangle(cornerRadius: 10))
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    /// Points per face row for the chosen zoom.
    private var rowScale: CGFloat {
        let rows = CGFloat(max(1, model.face.height))
        let fit = 440 / rows
        let pitch = CGFloat(max(count.pitchPx, 1))
        switch zoom {
        case .fit: return fit
        case .medium: return max(fit, 10 / pitch)
        case .close: return max(fit, 24 / pitch)
        }
    }

    private func toggleSlot(atRow row: Double) {
        guard let i = count.slots.firstIndex(where: { row >= $0.start && row < $0.end }) else { return }
        count.slots[i].sheet.toggle()
        count.recount()
        Haptics.selection()
    }

    // MARK: - Thickness

    private var thicknessControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(StockCopy.thickness).font(.headline)
            HStack {
                Picker(StockCopy.thickness, selection: $thickness) {
                    Text(StockCopy.auto).tag(0.0)
                    ForEach(catalog, id: \.self) { Text(StockCopy.mm($0)).tag($0) }
                }
                .pickerStyle(.menu)
                Spacer()
                Button(StockCopy.recount) { recount(thickness > 0 ? thickness : nil) }
                    .buttonStyle(.bordered)
                    .disabled(busy)
            }
            if !count.alternatives.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(count.alternatives, id: \.self) { alt in
                            Button(StockCopy.alternative(alt.thicknessMM, alt.count)) {
                                thickness = alt.thicknessMM
                                recount(alt.thicknessMM)
                            }
                            .buttonStyle(.bordered)
                            .font(.footnote)
                        }
                    }
                }
            }
        }
    }

    private var catalog: [Double] {
        var c = store.settings.catalog(model.material)
        if thickness > 0, !c.contains(thickness) { c.append(thickness); c.sort() }
        return c
    }

    private func recount(_ t: Double?) {
        busy = true
        let input = StackAnalyzer.Input(face: model.face, cb: model.cb, cr: model.cr, sY: count.sY, sX: count.sX,
                                        material: model.material, knownThickness: t,
                                        catalog: store.settings.catalog(model.material), onFace: model.onFace,
                                        pitchRows: model.pitchRows, stackRows: model.stackRows)
        DispatchQueue.global(qos: .userInitiated).async {
            let c = StackAnalyzer.analyze(input)
            DispatchQueue.main.async {
                LogStore.shared.write("recount at \(t.map { String($0) } ?? "auto"): \(c.count) \(c.confidence.rawValue)", category: "stock")
                count = c
                countedSheets = c.slots.map(\.sheet)
                offset = 0
                checkDone = false
                usedThickness = t
                busy = false
                Haptics.success()
            }
        }
    }

    // MARK: - Details and save

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker(StockCopy.sizeLabel, selection: $size) {
                Text(StockCopy.noSize).tag(SheetSize?.none)
                ForEach(store.settings.sizes) { Text($0.label).tag(SheetSize?.some($0)) }
            }
            .pickerStyle(.menu)
            if let size, total > 0 {
                Text(StockCopy.totalLine(pieces: total, sqft: Double(total) * size.squareFeet))
                    .font(.subheadline.monospacedDigit())
            }
            TextField(StockCopy.note, text: $note)
                .textFieldStyle(.roundedBorder)
            Button {
                save()
            } label: {
                Text(StockCopy.save).font(.headline).frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(.borderedProminent)
            .disabled(busy)
        }
    }

    private func save() {
        let t: Double? = usedThickness ?? count.snappedMM ?? (count.thicknessMM > 0 ? (count.thicknessMM * 2).rounded() / 2 : nil)
        let item = StockItem(material: model.material, thicknessMM: t, size: size, count: total, method: model.method,
                             confidence: count.confidence, adjusted: adjusted, note: note.trimmingCharacters(in: .whitespacesAndNewlines))
        let encoder = StockSampleFile.encoder()
        let result = StockResultFile(count: count, geometry: model.geometry, manualOffset: offset,
                                     knownThickness: usedThickness, method: model.method, material: model.material.rawValue,
                                     catalog: store.settings.catalog(model.material), algorithmSheets: slotsChanged ? countedSheets : nil)
        let face = StockImageIO.uiImage(luma: model.face, cb: model.cb, cr: model.cr, maxSide: 3000)?.pngData()
        store.add(item, evidence: StockEvidence(photoHEIC: model.photoData, facePNG: face, resultJSON: try? encoder.encode(result),
                                                depthBin: model.depth.map(StockEvidence.depthFile)))
        store.settings.lastSize[model.material.rawValue] = size
        // The next count of this material starts from the thickness given for this one (picked
        // before the count or recounted here), as the shop lists it. A count on Auto leaves the
        // next one on Auto: what Auto measured is not a thickness anybody chose, and on plywood
        // it can be the plies.
        let shopList = store.settings.catalog(model.material)
        let given = usedThickness.map { StackAnalyzer.snapThickness($0, catalog: shopList) ?? $0 }
        store.settings.lastMaterial = model.material
        store.settings.lastThickness[model.material.rawValue] = given ?? 0
        Haptics.success()
        onDone(true)
    }
}

/// The straightened face drawn in tiles (a long face at high zoom would be one huge layer),
/// with the slots on a bar at the right: green counted, red not counted, grey off the face.
struct FaceSlotsView: View {
    let image: CGImage?
    let rows: Int
    let slots: [StackSlot]
    let onFace: [Bool]?
    let scale: CGFloat
    let onTap: (Double) -> Void

    private let tileRows = 256
    private let barWidth: CGFloat = 46

    var body: some View {
        GeometryReader { geo in
            let faceWidth = max(60, geo.size.width - barWidth)
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(Array(stride(from: 0, to: max(rows, 1), by: tileRows)), id: \.self) { r0 in
                        tile(r0: r0, r1: min(rows, r0 + tileRows), faceWidth: faceWidth)
                    }
                }
            }
        }
    }

    private func tile(r0: Int, r1: Int, faceWidth: CGFloat) -> some View {
        let height = CGFloat(r1 - r0) * scale
        let numbers = sheetNumbers
        return HStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                if let image, let crop = crop(image, r0: r0, r1: r1) {
                    Image(decorative: crop, scale: 1)
                        .resizable()
                        .interpolation(scale > 2 ? .none : .medium)
                        .frame(width: faceWidth, height: height)
                } else {
                    Color.black.frame(width: faceWidth, height: height)
                }
                Canvas { ctx, size in
                    for slot in slots where slot.end > Double(r0) && slot.start < Double(r1) {
                        let y0 = CGFloat(slot.start - Double(r0)) * scale, y1 = CGFloat(slot.end - Double(r0)) * scale
                        if slot.sheet {
                            ctx.fill(Path(CGRect(x: 0, y: y0, width: size.width, height: max(0.5, y1 - y0))), with: .color(.green.opacity(0.10)))
                        }
                        if scale * CGFloat(slot.end - slot.start) >= 6 {
                            var line = Path()
                            line.move(to: CGPoint(x: 0, y: y0))
                            line.addLine(to: CGPoint(x: size.width, y: y0))
                            ctx.stroke(line, with: .color(.yellow.opacity(0.35)), lineWidth: 0.5)
                        }
                    }
                }
                .frame(width: faceWidth, height: height)
                .allowsHitTesting(false)
            }
            Canvas { ctx, size in
                if let onFace {
                    for r in r0..<r1 where r < onFace.count && !onFace[r] {
                        let y = CGFloat(r - r0) * scale
                        ctx.fill(Path(CGRect(x: 0, y: y, width: 6, height: max(0.5, scale))), with: .color(.gray))
                    }
                }
                for (i, slot) in slots.enumerated() where slot.end > Double(r0) && slot.start < Double(r1) {
                    let y0 = CGFloat(slot.start - Double(r0)) * scale, y1 = CGFloat(slot.end - Double(r0)) * scale
                    let h = max(0.5, y1 - y0 - (scale * CGFloat(slot.end - slot.start) >= 4 ? 1 : 0))
                    let rect = CGRect(x: 8, y: y0, width: 12, height: h)
                    if slot.sheet {
                        ctx.fill(Path(rect), with: .color(.green))
                    } else {
                        ctx.stroke(Path(rect.insetBy(dx: 1, dy: min(1, h / 3))), with: .color(.red), lineWidth: 1)
                    }
                    if let n = numbers[i], scale * CGFloat(slot.end - slot.start) >= 3 {
                        ctx.draw(Text("\(n)").font(.system(size: 10, weight: .semibold).monospacedDigit()).foregroundColor(.white),
                                 at: CGPoint(x: 23, y: (y0 + y1) / 2), anchor: .leading)
                    }
                }
            }
            .frame(width: barWidth, height: height)
        }
        .contentShape(Rectangle())
        .onTapGesture(coordinateSpace: .local) { location in
            onTap(Double(r0) + Double(location.y / scale))
        }
    }

    /// Running sheet number shown next to every 5th counted sheet (every 10th when slots are small).
    private var sheetNumbers: [Int: Int] {
        var out: [Int: Int] = [:]
        var n = 0
        let pitch = slots.isEmpty ? 1 : slots.map { $0.end - $0.start }.reduce(0, +) / Double(slots.count)
        let every = scale * CGFloat(pitch) >= 14 ? 5 : 10
        for (i, s) in slots.enumerated() where s.sheet {
            n += 1
            if n % every == 0 { out[i] = n }
        }
        return out
    }

    private func crop(_ image: CGImage, r0: Int, r1: Int) -> CGImage? {
        let k = Double(image.height) / Double(max(rows, 1))
        let y0 = Int((Double(r0) * k).rounded(.down)), y1 = Int((Double(r1) * k).rounded(.up))
        return image.cropping(to: CGRect(x: 0, y: y0, width: image.width, height: max(1, min(image.height, y1) - y0)))
    }
}

/// A photo that can be pinched and dragged.
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.backgroundColor = .black
        scroll.maximumZoomScale = 8
        scroll.minimumZoomScale = 1
        scroll.delegate = context.coordinator
        let view = UIImageView(image: image)
        view.contentMode = .scaleAspectFit
        view.frame = scroll.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.addSubview(view)
        context.coordinator.imageView = view
        return scroll
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    }
}
