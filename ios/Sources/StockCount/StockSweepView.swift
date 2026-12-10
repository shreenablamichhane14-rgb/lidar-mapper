import ARKit
import RealityKit
import SwiftUI

/// The AR camera view that feeds the sweep engine.
struct SweepARView: UIViewRepresentable {
    let engine: StockSweepEngine

    func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        view.renderOptions = [.disableMotionBlur, .disableDepthOfField, .disableHDR, .disableGroundingShadows]
        view.session.delegateQueue = engine.queue
        view.session.delegate = engine
        view.session.run(StockSweepEngine.configuration(), options: [.resetTracking, .removeExistingAnchors])
        return view
    }

    func updateUIView(_ uiView: ARView, context: Context) {}

    static func dismantleUIView(_ uiView: ARView, coordinator: ()) {
        uiView.session.pause()
    }
}

/// Close-up sweep: hold the phone 25 to 40 cm from the sheet edges, press Start and move slowly
/// along the stack. The count builds up as you go and the sweep ends by itself once both ends
/// of the stack (air or the floor) have been seen. Opened from Test a Stack (`sample` set), the
/// material and thickness are fixed, raw frames are kept, and the result goes back to the test.
struct StockSweepView: View {
    @EnvironmentObject var store: StockStore
    @StateObject private var engine = StockSweepEngine()
    @State private var material: StockMaterial = .plywood
    @State private var thickness: Double = 0
    let onClose: () -> Void
    var sample: StockSampleSetup? = nil
    var onSample: ((StockReviewModel) -> Void)? = nil

    var body: some View {
        ZStack {
            SweepARView(engine: engine).ignoresSafeArea()
            GeometryReader { geo in
                let r = engine.guideRect
                let box = CGRect(x: r.minX * geo.size.width, y: r.minY * geo.size.height,
                                 width: r.width * geo.size.width, height: r.height * geo.size.height)
                ZStack(alignment: .topLeading) {
                    Path { p in
                        p.addRect(CGRect(origin: .zero, size: geo.size))
                        p.addRect(box)
                    }
                    .fill(.black.opacity(engine.phase == .aiming ? 0.3 : 0.12), style: FillStyle(eoFill: true))
                    Rectangle()
                        .stroke(engine.phase == .sweeping ? Color.green : Color.yellow, lineWidth: 2)
                        .frame(width: box.width, height: box.height)
                        .offset(x: box.minX, y: box.minY)
                }
                .allowsHitTesting(false)
                .onAppear { engine.setViewport(geo.size) }
                .onChange(of: geo.size) { _, s in engine.setViewport(s) }
            }
            .ignoresSafeArea()

            VStack(spacing: 10) {
                topBar
                Spacer()
                status
                counting
                buttons
            }
            .padding()

            HStack {
                Spacer()
                CoverageRibbon(states: engine.ribbon)
                    .frame(width: 14, height: 260)
                    .padding(.trailing, 6)
            }
            .allowsHitTesting(false)

            if engine.phase == .finishing {
                ZStack {
                    Color.black.opacity(0.45).ignoresSafeArea()
                    ProgressView(StockCopy.analysing).tint(.white).foregroundStyle(.white)
                        .padding(24).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
        .statusBarHidden()
        .onAppear {
            if let sample {
                material = sample.material
                thickness = sample.thicknessMM ?? 0
                engine.setRecording(true)
            } else {
                material = store.settings.lastMaterial
                thickness = store.settings.lastThickness[material.rawValue] ?? 0
            }
            configure()
        }
        .onDisappear { engine.setTorch(false) }
        .fullScreenCover(item: Binding(get: { sample == nil ? engine.result : nil }, set: { engine.result = $0 })) { model in
            StockReviewView(model: model, onDone: { saved in
                engine.result = nil
                if saved { onClose() } else { engine.restart() }
            })
            .environmentObject(store)
        }
        .onChange(of: engine.result?.id) { _, _ in
            guard sample != nil, let model = engine.result else { return }
            engine.result = nil
            onSample?(model)
        }
    }

    private func configure() {
        engine.configure(material: material, knownThickness: thickness > 0 ? thickness : nil, catalog: store.settings.catalog(material))
    }

    private var topBar: some View {
        VStack(spacing: 8) {
            HStack {
                Button { onClose() } label: {
                    Image(systemName: "xmark").font(.headline).padding(10).background(.ultraThinMaterial, in: Circle())
                }
                Spacer()
                Button { engine.setTorch(!engine.torchOn) } label: {
                    Label(StockCopy.torch, systemImage: engine.torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                        .padding(.horizontal, 12).padding(.vertical, 8).background(.ultraThinMaterial, in: Capsule())
                }
            }
            if let sample {
                // Before the sweep runs this is shown above Start (`counting`).
                if !showsStart {
                    Text(StockCopy.sampleSetupLine(sample))
                        .font(.headline)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                }
            } else if engine.phase == .aiming {
                Picker(StockCopy.material, selection: $material) {
                    ForEach(StockMaterial.allCases) { Text(StockCopy.materialName($0)).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: material) { _, m in
                    thickness = store.settings.lastThickness[m.rawValue] ?? 0
                    store.settings.lastMaterial = m
                    configure()
                }
            }
        }
        .foregroundStyle(.white)
    }

    /// True while the Start button is on the screen (see `buttons`).
    private var showsStart: Bool {
        switch engine.phase {
        case .aiming, .failed: return true
        case .sweeping, .finishing: return false
        }
    }

    /// What this sweep will be counted as, right above Start where it cannot be missed: the
    /// material and the thickness. Tapping it opens the thickness choice. In a test the choices
    /// were made on the first step and are only shown. Left out once the sweep runs: the status
    /// lines need the room then.
    @ViewBuilder private var counting: some View {
        if showsStart {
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
                .onChange(of: thickness) { _, t in
                    store.settings.lastThickness[material.rawValue] = t
                    configure()
                }
            }
        }
    }

    private var status: some View {
        VStack(spacing: 6) {
            if case .failed(let message) = engine.phase {
                Text(message).font(.callout.bold()).foregroundStyle(.yellow)
            }
            Text(engine.hint).font(.headline)
            if let d = engine.distance {
                Text(StockCopy.distance(d)).font(.subheadline.monospacedDigit())
            }
            if engine.phase == .sweeping {
                if let n = engine.liveCount {
                    Text("\(n)").font(.system(size: 44, weight: .bold, design: .rounded).monospacedDigit())
                }
                Text(StockCopy.sweepProgress(engine.coveredMM, sheets: engine.liveCount ?? 0))
                    .font(.footnote.monospacedDigit())
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }

    private var buttons: some View {
        HStack(spacing: 14) {
            switch engine.phase {
            case .aiming, .failed:
                Button { engine.start() } label: {
                    Text(StockCopy.sweepStart).font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!engine.canStart)
            case .sweeping:
                Button { engine.restart() } label: {
                    Text(StockCopy.sweepRestart).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                Button { engine.finish() } label: {
                    Text(StockCopy.sweepFinish).font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.borderedProminent)
            case .finishing:
                EmptyView()
            }
        }
    }
}

/// What the sweep has covered, one mark per 5 mm: green stack face, grey air or background,
/// brown floor.
struct CoverageRibbon: View {
    let states: [UInt8]

    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 4), with: .color(.black.opacity(0.35)))
            guard !states.isEmpty else { return }
            let h = size.height / CGFloat(max(states.count, 60))
            for (i, s) in states.enumerated() {
                let color: Color
                switch s {
                case 1: color = .green
                case 2: color = .gray
                case 3: color = .brown
                default: continue
                }
                ctx.fill(Path(CGRect(x: 2, y: CGFloat(i) * h, width: size.width - 4, height: max(1, h))), with: .color(color))
            }
        }
    }
}
