import ARKit
import SwiftUI
import UIKit

/// Test a Stack: one real stack counted every way the app can, plus the person's own count and an
/// on-screen check, saved with all the raw data (layout in Core/StockSample.swift).
///
/// Human error is expected on both sides. The person's count is typed before the app shows any
/// number, so the two are independent; when they disagree the person counts again; ends are
/// checked first because that is where counts slip; the LiDAR height and the measured thickness
/// are compared with what was chosen. Every answer is kept for the computer to weigh later.
struct StockSampleView: View {
    @EnvironmentObject var store: StockStore
    @ObservedObject var samples: StockSampleStore
    let onClose: () -> Void

    enum Step: Int, CaseIterable {
        case stack, hand, photo, sweep, check, final
    }

    struct CheckTarget: Identifiable {
        let id = UUID()
        var reading: String
        var variant: String
        var model: StockReviewModel
        var count: StackCount
    }

    @State private var step: Step = .stack
    @State private var sample = StockSample(material: .plywood)
    @State private var handText = ""
    @State private var hand2Text = ""
    @State private var photo: StockReviewModel?
    @State private var sweep: StockReviewModel?
    @State private var check: StockCheckSession?
    @State private var checkedTarget: CheckTarget?
    @State private var checkTarget: CheckTarget?
    @State private var capturing = false
    @State private var sweeping = false
    @State private var picked: Int?
    @State private var pickedUnsure = false
    @State private var addToStocktake = true
    @State private var confirmDiscard = false
    @State private var saving = false
    @State private var saved = false
    @State private var failure: String?

    private var sweepSupported: Bool { ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) }
    private var setup: StockSampleSetup { StockSampleSetup(material: sample.material, thicknessMM: sample.thicknessMM) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if saved {
                        savedView
                    } else {
                        Text(StockCopy.stepOf(step.rawValue + 1, Step.allCases.count))
                            .font(.footnote).foregroundStyle(.secondary)
                        switch step {
                        case .stack: stackStep
                        case .hand: handStep
                        case .photo: photoStep
                        case .sweep: sweepStep
                        case .check: checkStep
                        case .final: finalStep
                        }
                        if let failure {
                            Text(failure).font(.callout).foregroundStyle(.red)
                        }
                    }
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(StockCopy.testStack)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(saved ? StockCopy.done : StockCopy.cancel) {
                        if saved || !hasData { close() } else { confirmDiscard = true }
                    }
                }
                if !saved, step != .stack {
                    ToolbarItem(placement: .primaryAction) {
                        Button(StockCopy.back) { go(Step(rawValue: step.rawValue - 1) ?? .stack) }
                    }
                }
            }
            .overlay {
                if saving {
                    ProgressView(StockCopy.preparing)
                        .padding(24)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .alert(StockCopy.discardTitle, isPresented: $confirmDiscard) {
                Button(StockCopy.discard, role: .destructive) { close() }
                Button(StockCopy.keepGoing, role: .cancel) {}
            }
        }
        .interactiveDismissDisabled()
        .onAppear { start() }
        .fullScreenCover(isPresented: $capturing) {
            StockCaptureView(onClose: { capturing = false }, sample: setup, onSample: { model in
                photo = model
                capturing = false
                LogStore.shared.write("sample photo: \(model.count.count) \(model.count.confidence.rawValue), auto \(model.autoCount.map { String($0.count) } ?? "-")", category: "stock")
            })
            .environmentObject(store)
        }
        .fullScreenCover(isPresented: $sweeping) {
            StockSweepView(onClose: { sweeping = false }, sample: setup, onSample: { model in
                if let old = sweep?.sweepDir { try? FileManager.default.removeItem(at: old) }
                sweep = model
                sweeping = false
                LogStore.shared.write("sample sweep: \(model.count.count) \(model.count.confidence.rawValue), auto \(model.autoCount.map { String($0.count) } ?? "-")", category: "stock")
            })
            .environmentObject(store)
        }
        .fullScreenCover(item: $checkTarget) { t in
            StockCheckView(face: t.model.face, cb: t.model.cb, cr: t.model.cr, onFace: t.model.onFace, slots: t.count.slots,
                           pitchPx: t.count.pitchPx, reading: t.reading, variant: t.variant) { session in
                if let session {
                    check = session
                    checkedTarget = t
                    picked = nil
                    pickedUnsure = false
                    LogStore.shared.write("sample check (\(t.reading), \(t.variant)): \(session.record.appCount) -> \(session.record.checkedCount), complete \(session.record.complete), \(session.record.answers.count) answers in \(Int(session.record.seconds)) s", category: "stock")
                }
                checkTarget = nil
            }
        }
    }

    private var hasData: Bool { sample.handCount != nil || photo != nil || sweep != nil || !handText.isEmpty }

    private func start() {
        guard !saved, step == .stack, photo == nil, sweep == nil else { return }
        StockSampleStore.cleanTemporary()
        sample.material = store.settings.lastMaterial
        let t = store.settings.lastThickness[sample.material.rawValue] ?? 0
        sample.thicknessMM = t > 0 ? t : nil
        sample.size = store.settings.lastSize[sample.material.rawValue] ?? store.settings.sizes.first
    }

    private func close() {
        for m in [photo, sweep].compactMap({ $0 }) {
            if let d = m.sweepDir { try? FileManager.default.removeItem(at: d) }
        }
        onClose()
    }

    private func go(_ s: Step) {
        failure = nil
        withAnimation { step = s }
    }

    // MARK: - Steps

    private func title(_ text: String) -> some View {
        Text(text).font(.title2.bold())
    }

    private func primary(_ text: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.headline).frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!enabled)
    }

    private func secondary(_ text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).frame(maxWidth: .infinity, minHeight: 46)
        }
        .buttonStyle(.bordered)
    }

    private var stackStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            title(StockCopy.stepStack)
            Text(StockCopy.stackIntro).font(.callout)
            Picker(StockCopy.material, selection: $sample.material) {
                ForEach(StockMaterial.allCases) { Text(StockCopy.materialName($0)).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(photo != nil || sweep != nil)
            .onChange(of: sample.material) { _, m in
                let t = store.settings.lastThickness[m.rawValue] ?? 0
                sample.thicknessMM = t > 0 ? t : nil
                sample.size = store.settings.lastSize[m.rawValue] ?? sample.size
            }
            HStack {
                Text(StockCopy.thickness)
                Spacer()
                Picker(StockCopy.thickness, selection: Binding(get: { sample.thicknessMM ?? 0 }, set: { sample.thicknessMM = $0 > 0 ? $0 : nil })) {
                    Text(StockCopy.notSure).tag(0.0)
                    ForEach(store.thicknessChoices(sample.material, current: sample.thicknessMM ?? 0), id: \.self) { Text(StockCopy.mm($0)).tag($0) }
                }
                .pickerStyle(.menu)
                .disabled(photo != nil || sweep != nil)
            }
            HStack {
                Text(StockCopy.sizeLabel)
                Spacer()
                Picker(StockCopy.sizeLabel, selection: $sample.size) {
                    Text(StockCopy.noSize).tag(SheetSize?.none)
                    ForEach(store.settings.sizes) { Text($0.label).tag(SheetSize?.some($0)) }
                }
                .pickerStyle(.menu)
            }
            TextField(StockCopy.note, text: $sample.note)
                .textFieldStyle(.roundedBorder)
            primary(StockCopy.next) {
                store.settings.lastMaterial = sample.material
                store.settings.lastThickness[sample.material.rawValue] = sample.thicknessMM ?? 0
                store.settings.lastSize[sample.material.rawValue] = sample.size
                LogStore.shared.write("sample start: \(sample.material.rawValue) \(sample.thicknessMM ?? 0) mm", category: "stock")
                go(.hand)
            }
        }
    }

    private var handNumber: Int? {
        guard let n = Int(handText.trimmingCharacters(in: .whitespaces)), n > 0, n < 100_000 else { return nil }
        return n
    }

    private var handStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            title(StockCopy.stepHand)
            Text(StockCopy.handIntro).font(.callout)
            TextField(StockCopy.handField, text: $handText)
                .keyboardType(.numberPad)
                .font(.system(size: 40, weight: .bold, design: .rounded).monospacedDigit())
                .multilineTextAlignment(.center)
                .padding(10)
                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            Picker(StockCopy.handField, selection: $sample.handSource) {
                Text(StockCopy.handSourceHand).tag("hand")
                Text(StockCopy.handSourceBill).tag("bill")
            }
            .pickerStyle(.segmented)
            Text(StockCopy.handTip).font(.footnote).foregroundStyle(.secondary)
            primary(StockCopy.next, enabled: handNumber != nil) {
                sample.handCount = handNumber
                sample.handCountFirst = photo == nil && sweep == nil && check == nil
                LogStore.shared.write("sample hand count: \(handNumber ?? 0) (\(sample.handSource))", category: "stock")
                hideKeyboard()
                go(.photo)
            }
            secondary(StockCopy.skipHand) {
                sample.handCount = nil
                handText = ""
                hideKeyboard()
                go(.photo)
            }
        }
    }

    private func readingStatus(_ done: Bool, _ doneText: String) -> some View {
        Label(done ? doneText : StockCopy.notDoneYet, systemImage: done ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(done ? Color.green : Color.secondary)
            .font(.headline)
    }

    private var photoStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            title(StockCopy.stepPhoto)
            Text(StockCopy.photoIntro).font(.callout)
            readingStatus(photo != nil, StockCopy.photoDone)
            if photo == nil {
                primary(StockCopy.takePhoto) { capturing = true }
                if StockDemo.enabled {
                    secondary(StockCopy.demoStack) {
                        photo = StockDemo.reading(material: sample.material, knownThickness: sample.thicknessMM,
                                                  catalog: store.settings.catalog(sample.material), method: "photo")
                    }
                }
                secondary(StockCopy.skip) { go(.sweep) }
            } else {
                primary(StockCopy.next) { go(.sweep) }
                secondary(StockCopy.retakePhoto) {
                    resetCheck()
                    capturing = true
                }
            }
        }
    }

    private var sweepStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            title(StockCopy.stepSweep)
            if sweepSupported {
                Text(StockCopy.sweepIntro).font(.callout)
                readingStatus(sweep != nil, StockCopy.sweepDone)
                if sweep == nil {
                    primary(StockCopy.startSweep) { sweeping = true }
                    secondary(StockCopy.skip) { go(.check) }
                } else {
                    primary(StockCopy.next) { go(.check) }
                    secondary(StockCopy.redoSweep) {
                        resetCheck()
                        sweeping = true
                    }
                }
            } else {
                Text(StockCopy.sweepNoDepth).font(.callout)
                primary(StockCopy.next) { go(.check) }
            }
        }
    }

    private func resetCheck() {
        check = nil
        checkedTarget = nil
        picked = nil
        pickedUnsure = false
    }

    /// The reading to check: the one most likely right (a count, then its confidence), the sweep
    /// before the photo when equal; the Auto count when the chosen thickness failed and Auto did not.
    private var target: CheckTarget? {
        func rank(_ c: StackCount) -> Int {
            let conf: Int
            switch c.confidence {
            case .high: conf = 3
            case .medium: conf = 2
            case .low: conf = 1
            case .none: conf = 0
            }
            return (c.count > 0 ? 10 : 0) + conf
        }
        var best: CheckTarget?
        var bestRank = -1
        for (kind, m) in [("sweep", sweep), ("photo", photo)] {
            guard let m else { continue }
            var count = m.count
            var variant = m.knownThickness == nil ? "auto" : "chosen"
            if let a = m.autoCount, rank(m.count) < 12, rank(a) >= 12 {
                count = a
                variant = "auto"
            }
            if rank(count) > bestRank {
                bestRank = rank(count)
                best = CheckTarget(reading: kind, variant: variant, model: m, count: count)
            }
        }
        return best
    }

    private var checkStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            title(StockCopy.stepCheck)
            if let t = target {
                if t.count.count == 0 {
                    Text(StockCopy.checkNothing).font(.callout)
                    primary(StockCopy.next) { go(.final) }
                } else {
                    Text(StockCopy.checkIntro).font(.callout)
                    if let check {
                        readingStatus(true, StockCopy.checkResult(check.checkedCount, complete: check.record.complete))
                        primary(StockCopy.next) { go(.final) }
                        secondary(StockCopy.checkAgain) { checkTarget = t }
                    } else {
                        primary(StockCopy.startCheck) { checkTarget = t }
                        secondary(StockCopy.skip) { go(.final) }
                    }
                }
            } else {
                Text(StockCopy.checkNoReading).font(.callout)
                primary(StockCopy.next) { go(.final) }
            }
        }
    }

    // MARK: - Final count

    private var checkedCount: Int? { check?.checkedCount }
    private var hand2: Int? {
        guard let n = Int(hand2Text.trimmingCharacters(in: .whitespaces)), n > 0, n < 100_000 else { return nil }
        return n
    }
    @State private var hand2Applied = false

    private var outcome: StockConsensus.Outcome {
        StockConsensus.decide(hand: sample.handCount, hand2: hand2Applied ? hand2 : nil, checked: checkedCount)
    }

    /// The count kept: agreed, or picked by the person when the sources disagree.
    private var finalCount: Int? {
        if let c = outcome.count { return c }
        return pickedUnsure ? nil : picked
    }

    private var checkedSlots: [StackSlot]? { check?.slots }

    private var measuredMM: Double? {
        guard let slots = checkedSlots, let t = checkedTarget, let p = StockConsensus.pitchRows(slots) else { return nil }
        return p * t.count.sY
    }

    private var heightSheets: Double? {
        if let slots = checkedSlots, let t = checkedTarget {
            return StockConsensus.heightSheets(onFace: t.model.onFace, slots: slots)
        }
        if let t = target { return StockConsensus.heightSheets(onFace: t.model.onFace, slots: t.count.slots) }
        return nil
    }

    private var thicknessMismatch: (measured: Double, chosen: Double)? {
        guard let chosen = sample.thicknessMM, let m = measuredMM, abs(m - chosen) / chosen > 0.15 else { return nil }
        return (m, chosen)
    }

    private var finalStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            title(StockCopy.stepFinal)
            sources
            decision
            if let n = finalCount, let h = heightSheets,
               StockConsensus.heightDisagrees(count: n, heightSheets: h, thicknessMM: measuredMM ?? sample.thicknessMM ?? 0) {
                Label(StockCopy.heightWarning(h), systemImage: "ruler").font(.callout).foregroundStyle(.orange)
            }
            if let mm = thicknessMismatch {
                VStack(alignment: .leading, spacing: 8) {
                    Text(StockCopy.thicknessQuestion(measured: mm.measured, chosen: mm.chosen)).font(.callout)
                    HStack {
                        answerButton(StockCopy.thicknessIsRight(mm.chosen), selected: sample.thicknessAnswer == "chosen") {
                            sample.thicknessAnswer = "chosen"
                            sample.settledMM = nil
                        }
                        answerButton(StockCopy.thicknessIsRight(snap(mm.measured)), selected: sample.thicknessAnswer == "measured") {
                            sample.thicknessAnswer = "measured"
                            sample.settledMM = snap(mm.measured)
                        }
                        answerButton(StockCopy.notSure, selected: sample.thicknessAnswer == "unsure") {
                            sample.thicknessAnswer = "unsure"
                            sample.settledMM = nil
                        }
                    }
                }
                .padding(10)
                .background(Color.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
            if finalCount != nil {
                Toggle(StockCopy.addToStocktake, isOn: $addToStocktake)
            }
            primary(StockCopy.saveTest, enabled: !saving) { save() }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).font(.body.monospacedDigit().bold())
        }
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let h = sample.handCount {
                row(StockCopy.yourCount, "\(h)")
            }
            if hand2Applied, let h2 = hand2 {
                row(StockCopy.yourCount2, "\(h2)")
            }
            if let c = checkedCount {
                row(StockCopy.checkedOnScreen, "\(c)")
            }
            if let p = photo {
                row(StockCopy.photoReading, readingText(p))
            }
            if let s = sweep {
                row(StockCopy.sweepReading, readingText(s))
            }
            if let h = heightSheets {
                Text(StockCopy.heightReading(h)).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private func readingText(_ m: StockReviewModel) -> String {
        if let a = m.autoCount, a.count != m.count.count {
            return "\(m.count.count) (\(StockCopy.auto) \(a.count))"
        }
        return "\(m.count.count)"
    }

    @ViewBuilder private var decision: some View {
        let o = outcome
        if sample.handCount == nil {
            VStack(alignment: .leading, spacing: 6) {
                Text(StockCopy.addOwnCount).font(.footnote).foregroundStyle(.secondary)
                TextField(StockCopy.handField, text: $handText)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { applyLateHand() }
                if handNumber != nil {
                    secondary(StockCopy.next) { applyLateHand() }
                }
            }
        }
        if let c = o.count {
            Label(o.status == .confirmed ? StockCopy.confirmed(c) : StockCopy.finalChosen(c),
                  systemImage: o.status == .confirmed ? "checkmark.seal.fill" : "number")
                .font(.title3.bold())
                .foregroundStyle(o.status == .confirmed ? Color.green : Color.primary)
        } else if o.askRecount, let h = sample.handCount, let c = checkedCount {
            VStack(alignment: .leading, spacing: 8) {
                Text(StockCopy.disagree(hand: h, checked: c)).font(.callout)
                TextField(StockCopy.recountField, text: $hand2Text)
                    .keyboardType(.numberPad)
                    .font(.title2.monospacedDigit())
                    .textFieldStyle(.roundedBorder)
                primary(StockCopy.next, enabled: hand2 != nil) {
                    hand2Applied = true
                    sample.handCount2 = hand2
                    LogStore.shared.write("sample second count: \(hand2 ?? 0)", category: "stock")
                    hideKeyboard()
                }
            }
            .padding(10)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        } else if sample.handCount != nil || checkedCount != nil {
            VStack(alignment: .leading, spacing: 8) {
                Text(StockCopy.whichIsRight).font(.headline)
                HStack {
                    ForEach(candidates, id: \.self) { n in
                        answerButton("\(n)", selected: picked == n && !pickedUnsure) {
                            picked = n
                            pickedUnsure = false
                        }
                    }
                    answerButton(StockCopy.notSureCount, selected: pickedUnsure) {
                        picked = nil
                        pickedUnsure = true
                    }
                }
            }
            .padding(10)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private var candidates: [Int] {
        var out: [Int] = []
        for n in [sample.handCount, hand2Applied ? hand2 : nil, checkedCount].compactMap({ $0 }) where !out.contains(n) {
            out.append(n)
        }
        return out
    }

    private func applyLateHand() {
        guard let n = handNumber else { return }
        sample.handCount = n
        sample.handCountFirst = false
        LogStore.shared.write("sample hand count (late): \(n) (\(sample.handSource))", category: "stock")
        hideKeyboard()
    }

    private func answerButton(_ text: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(text).font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 40)
        }
        .buttonStyle(.bordered)
        .tint(selected ? Color.green : Color.accentColor)
    }

    /// The nearest thickness in the shop's list (within 10%), else the value to half a mm.
    private func snap(_ t: Double) -> Double {
        let c = store.settings.catalog(sample.material)
        if let best = c.min(by: { abs($0 - t) < abs($1 - t) }), abs(best - t) / t <= 0.10 { return best }
        return (t * 2).rounded() / 2
    }

    // MARK: - Saving

    private func reading(_ kind: String, _ m: StockReviewModel) -> StockSampleReading {
        StockSampleReading(kind: kind, count: m.count.count, confidence: m.count.confidence, thicknessMM: m.count.thicknessMM,
                           knownThickness: m.knownThickness, autoCount: m.autoCount?.count, autoThicknessMM: m.autoCount?.thicknessMM,
                           autoConfidence: m.autoCount?.confidence, seconds: (m.geometry["analysis_ms"] ?? 0) / 1000)
    }

    private func save() {
        guard !saving else { return }
        saving = true
        failure = nil
        var s = sample
        let info = Bundle.main.infoDictionary ?? [:]
        s.appVersion = "\(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))"
        var files: [StockSampleReadingFiles] = []
        if let p = photo { files.append(.init(reading: reading("photo", p), model: p)) }
        if let w = sweep { files.append(.init(reading: reading("sweep", w), model: w)) }
        s.readings = files.map(\.reading)
        s.check = check?.record
        s.handCount2 = hand2Applied ? hand2 : nil
        let o = outcome
        s.finalCount = finalCount
        s.status = o.status
        s.heightSheets = heightSheets
        s.measuredMM = measuredMM
        if thicknessMismatch == nil {
            s.thicknessAnswer = nil
            s.settledMM = nil
        }
        s.addedToStocktake = addToStocktake && s.finalCount != nil
        let kept = s
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<URL, Error> in
                do {
                    return .success(try StockSampleStore.write(kept, readings: files))
                } catch {
                    return .failure(error)
                }
            }.value
            saving = false
            switch result {
            case .failure(let error):
                failure = "\(StockCopy.saveFailed) \(error.localizedDescription)"
                LogStore.shared.write("sample save failed: \(error.localizedDescription)", category: "stock")
            case .success:
                samples.reload()
                if kept.addedToStocktake, let n = kept.finalCount { addItem(kept, count: n) }
                // The next count of this material starts from the thickness settled here.
                store.settings.lastMaterial = kept.material
                store.settings.lastThickness[kept.material.rawValue] = kept.finalThicknessMM ?? 0
                LogStore.shared.write("sample final: \(kept.finalCount.map { String($0) } ?? "none"), \(kept.status.rawValue), hand \(kept.handCount.map { String($0) } ?? "-")/\(kept.handCount2.map { String($0) } ?? "-"), checked \(kept.check.map { String($0.checkedCount) } ?? "-")", category: "stock")
                photo = nil
                sweep = nil
                saved = true
                Haptics.success()
            }
        }
    }

    private func addItem(_ s: StockSample, count: Int) {
        let t = s.finalThicknessMM ?? s.measuredMM.map { snap($0) }
        let m = checkedTarget?.model ?? sweep ?? photo
        let appCount = s.check?.appCount ?? m?.count.count ?? count
        let item = StockItem(material: s.material, thicknessMM: t, size: s.size, count: count,
                             method: checkedTarget?.reading ?? m?.method ?? "manual",
                             confidence: s.status == .confirmed ? .high : .medium, adjusted: count != appCount,
                             note: s.note)
        var evidence: StockEvidence?
        if let m {
            evidence = StockEvidence(photoHEIC: m.photoData,
                                     facePNG: StockImageIO.uiImage(luma: m.face, cb: m.cb, cr: m.cr, maxSide: 3000)?.pngData(),
                                     resultJSON: nil, depthBin: nil)
        }
        store.add(item, evidence: evidence)
    }

    private var savedView: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(StockCopy.savedTitle, systemImage: "checkmark.circle.fill")
                .font(.title2.bold())
                .foregroundStyle(.green)
            Text(StockCopy.savedDetail(samples.entries.count)).font(.callout)
            primary(StockCopy.testAnother) { reset() }
            secondary(StockCopy.done) { close() }
        }
    }

    private func reset() {
        let keep = sample
        sample = StockSample(material: keep.material, thicknessMM: keep.thicknessMM, size: keep.size)
        sample.handSource = keep.handSource
        handText = ""
        hand2Text = ""
        hand2Applied = false
        photo = nil
        sweep = nil
        resetCheck()
        addToStocktake = true
        failure = nil
        saved = false
        step = .stack
    }

    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

// MARK: - Saved tests

/// The saved test stacks: what each one found, and sending them as one zip.
struct StockSamplesView: View {
    @ObservedObject var samples: StockSampleStore
    @State private var share: SharedFile?
    @State private var zipping = false

    var body: some View {
        List {
            Section {
                ForEach(samples.entries) { e in
                    NavigationLink {
                        StockSampleDetailView(samples: samples, entry: e)
                    } label: {
                        SampleRow(sample: e.sample)
                    }
                }
                .onDelete { offsets in samples.delete(offsets.map { samples.entries[$0].id }) }
            } footer: {
                Text(StockCopy.testsCount(samples.entries.count, megabytes: Double(samples.totalBytes) / 1_048_576))
            }
            if !samples.entries.isEmpty {
                Section {
                    Button {
                        send(StockSampleStore.root, name: "stock-tests.zip")
                    } label: {
                        Label(StockCopy.sendTests, systemImage: "square.and.arrow.up")
                    }
                    .disabled(zipping)
                }
            }
        }
        .overlay {
            if zipping {
                ProgressView(StockCopy.preparing)
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            } else if samples.entries.isEmpty {
                Text(StockCopy.noTests).foregroundStyle(.secondary)
            }
        }
        .navigationTitle(StockCopy.savedTests)
        .sheet(item: $share) { f in ActivityView(items: [f.url]) }
        .onAppear { samples.reload() }
    }

    private func send(_ folder: URL, name: String) {
        zipping = true
        Task {
            let url = await Task.detached(priority: .userInitiated) { StockSampleStore.zip(folder, name: name) }.value
            zipping = false
            if let url { share = SharedFile(url: url) }
        }
    }
}

struct SampleRow: View {
    let sample: StockSample

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(StockCopy.itemTitle(material: StockCopy.materialName(sample.material),
                                         thickness: sample.finalThicknessMM.map { StockCopy.mm($0) } ?? "", size: sample.size?.label ?? ""))
                    .font(.subheadline)
                Text("\(StockCopy.statusName(sample.status)), \(sample.created.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(sample.finalCount.map { String($0) } ?? "?").font(.title3.bold().monospacedDigit())
        }
    }
}

/// One saved test: its counts, the note, and sending it alone.
struct StockSampleDetailView: View {
    @ObservedObject var samples: StockSampleStore
    let entry: StockSampleStore.Entry
    @Environment(\.dismiss) private var dismiss
    @State private var note: String
    @State private var share: SharedFile?
    @State private var zipping = false
    @State private var face: UIImage?

    init(samples: StockSampleStore, entry: StockSampleStore.Entry) {
        self.samples = samples
        self.entry = entry
        _note = State(initialValue: entry.sample.note)
    }

    var body: some View {
        let s = entry.sample
        Form {
            Section {
                line(StockCopy.stepFinal, s.finalCount.map { String($0) } ?? "?")
                line(StockCopy.statusName(s.status), "")
                if let h = s.handCount { line(StockCopy.yourCount, "\(h)") }
                if let h2 = s.handCount2 { line(StockCopy.yourCount2, "\(h2)") }
                if let c = s.check { line(StockCopy.checkedOnScreen, "\(c.checkedCount)") }
                ForEach(s.readings) { r in
                    line(r.kind == "sweep" ? StockCopy.sweepReading : StockCopy.photoReading,
                         r.autoCount.map { "\(r.count) (\(StockCopy.auto) \($0))" } ?? "\(r.count)")
                }
                if let h = s.heightSheets { Text(StockCopy.heightReading(h)).font(.footnote) }
                if let m = s.measuredMM { Text(StockCopy.measuredThickness(m)).font(.footnote) }
            }
            Section {
                TextField(StockCopy.note, text: $note)
                    .onSubmit { saveNote() }
            }
            if let face {
                Section(StockCopy.evidence) {
                    Image(uiImage: face).resizable().scaledToFit().frame(maxHeight: 360)
                }
            }
            Section {
                Button {
                    saveNote()
                    zipping = true
                    let folder = entry.folder
                    Task {
                        let url = await Task.detached(priority: .userInitiated) {
                            StockSampleStore.zip(folder, name: folder.lastPathComponent + ".zip")
                        }.value
                        zipping = false
                        if let url { share = SharedFile(url: url) }
                    }
                } label: {
                    Label(StockCopy.sendTest, systemImage: "square.and.arrow.up")
                }
                .disabled(zipping)
                Button(StockCopy.deleteTest, role: .destructive) {
                    samples.delete([entry.id])
                    dismiss()
                }
            }
        }
        .navigationTitle(StockCopy.itemTitle(material: StockCopy.materialName(s.material),
                                             thickness: s.finalThicknessMM.map { StockCopy.mm($0) } ?? "", size: ""))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $share) { f in ActivityView(items: [f.url]) }
        .onDisappear { saveNote() }
        .task {
            let kind = s.check?.reading ?? s.readings.first?.kind ?? "photo"
            let url = entry.folder.appendingPathComponent(kind).appendingPathComponent("face.png")
            face = UIImage(contentsOfFile: url.path)
        }
    }

    private func line(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(value).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private func saveNote() {
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard n != entry.sample.note else { return }
        var s = entry.sample
        s.note = n
        samples.update(s)
    }
}
