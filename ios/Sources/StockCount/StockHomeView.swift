import ARKit
import SwiftUI

/// Stock Count home: the two counting modes, a typed count, the current stocktake with its
/// totals, export, earlier stocktakes and the shop's settings.
struct StockHomeView: View {
    @StateObject private var store = StockStore()
    @StateObject private var samples = StockSampleStore()
    @State private var testing = false
    @State private var photoCounting = false
    @State private var sweeping = false
    @State private var manual = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var csvURL: URL?
    @State private var demoReview: StockReviewModel?

    private var sweepSupported: Bool { ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) }

    var body: some View {
        List {
            Section {
                Button { photoCounting = true } label: {
                    modeLabel(StockCopy.photoMode, StockCopy.photoModeDetail, "camera.viewfinder")
                }
                .buttonStyle(.borderedProminent)
                Button { sweeping = true } label: {
                    modeLabel(StockCopy.sweepMode, StockCopy.sweepModeDetail, "arrow.up.and.down.text.horizontal")
                }
                .buttonStyle(.bordered)
                .disabled(!sweepSupported)
                if !sweepSupported {
                    Text(StockCopy.sweepNoDepth).font(.footnote).foregroundStyle(.secondary)
                }
                Button { manual = true } label: {
                    Label(StockCopy.manualMode, systemImage: "keyboard")
                }
            }

            Section {
                Button { testing = true } label: {
                    modeLabel(StockCopy.testStack, StockCopy.testStackDetail, "checklist")
                }
                if !samples.entries.isEmpty {
                    NavigationLink {
                        StockSamplesView(samples: samples)
                    } label: {
                        HStack {
                            Text(StockCopy.savedTests)
                            Spacer()
                            Text(StockCopy.testsCount(samples.entries.count, megabytes: Double(samples.totalBytes) / 1_048_576))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text(StockCopy.testsSection)
            } footer: {
                Text(StockCopy.testsFooter)
            }

            if let current = store.stocktakes.first {
                currentSection(current)
                if !current.items.isEmpty { totalsSection(current) }
            }

            if store.stocktakes.count > 1 {
                Section(StockCopy.pastStocktakes) {
                    ForEach(store.stocktakes.dropFirst()) { s in
                        NavigationLink {
                            StocktakeDetailView(stocktakeID: s.id).environmentObject(store)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(s.name)
                                Text(StockCopy.totalLine(pieces: s.items.reduce(0) { $0 + $1.count },
                                                         sqft: s.items.reduce(0) { $0 + $1.squareFeet }))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            Section {
                Button(StockCopy.newStocktake) { store.startNew() }
                NavigationLink(StockCopy.settings) { StockSettingsView().environmentObject(store) }
            }
        }
        .navigationTitle(StockCopy.title)
        .toolbar {
            if StockDemo.enabled {
                ToolbarItem(placement: .primaryAction) {
                    Button(StockCopy.demoReview) {
                        demoReview = StockDemo.reading(material: .glass, knownThickness: nil, catalog: store.settings.catalog(.glass),
                                                       method: "sweep", extraFaceRowsAbove: 24)
                    }
                }
            }
        }
        .fullScreenCover(item: $demoReview) { model in
            StockReviewView(model: model, onDone: { _ in demoReview = nil }).environmentObject(store)
        }
        .fullScreenCover(isPresented: $photoCounting) {
            StockCaptureView(onClose: { photoCounting = false }).environmentObject(store)
        }
        .fullScreenCover(isPresented: $sweeping) {
            StockSweepView(onClose: { sweeping = false }).environmentObject(store)
        }
        .fullScreenCover(isPresented: $testing) {
            StockSampleView(samples: samples, onClose: {
                testing = false
                samples.reload()
                store.reload()
            })
            .environmentObject(store)
        }
        .sheet(isPresented: $manual) {
            ManualCountView(onDone: { manual = false }).environmentObject(store)
        }
        .alert(StockCopy.renameStocktake, isPresented: $renaming) {
            TextField(StockCopy.stocktakeNameField, text: $newName)
            Button(StockCopy.save) {
                if let s = store.stocktakes.first, !newName.trimmingCharacters(in: .whitespaces).isEmpty {
                    store.rename(s, to: newName.trimmingCharacters(in: .whitespaces))
                }
            }
            Button(StockCopy.cancel, role: .cancel) {}
        }
        .onAppear {
            store.reload()
            samples.reload()
        }
    }

    private func modeLabel(_ title: String, _ detail: String, _ icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title2).frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(detail).font(.caption).multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 56)
    }

    private func currentSection(_ s: Stocktake) -> some View {
        Section {
            if s.items.isEmpty {
                Text(StockCopy.noItems).foregroundStyle(.secondary)
            }
            ForEach(s.items) { item in
                NavigationLink {
                    StockItemView(item: item, stocktake: s).environmentObject(store)
                } label: {
                    ItemRow(item: item)
                }
            }
            .onDelete { store.delete(items: $0, in: s) }
        } header: {
            HStack {
                Text(s.name)
                Spacer()
                Button(StockCopy.rename) { newName = s.name; renaming = true }
                    .font(.caption)
                    .textCase(nil)
            }
        }
    }

    private func totalsSection(_ s: Stocktake) -> some View {
        Section(StockCopy.totals) {
            ForEach(s.totals) { t in
                HStack {
                    Text(StockCopy.itemTitle(material: StockCopy.materialName(t.material),
                                             thickness: t.thicknessMM.map { StockCopy.mm($0) } ?? "",
                                             size: t.size?.label ?? ""))
                    Spacer()
                    Text(StockCopy.totalLine(pieces: t.pieces, sqft: t.squareFeet))
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if let url = store.csvFile(for: s) {
                ShareLink(item: url) { Label(StockCopy.exportCSV, systemImage: "tablecells") }
            }
            ShareLink(item: store.summary(for: s)) { Label(StockCopy.shareSummary, systemImage: "text.bubble") }
        }
    }
}

/// One row of the stocktake list.
struct ItemRow: View {
    let item: StockItem

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.subheadline)
                HStack(spacing: 6) {
                    Text(StockCopy.methodName(item.method))
                    if item.adjusted { Text(StockCopy.adjusted) }
                    if !item.note.isEmpty { Text(item.note).lineLimit(1) }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text("\(item.count)").font(.title3.bold().monospacedDigit())
                if item.squareFeet > 0 {
                    Text(String(format: "%.0f %@", item.squareFeet, StockCopy.squareFeet)).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// An earlier stocktake: its items, totals and export.
struct StocktakeDetailView: View {
    @EnvironmentObject var store: StockStore
    let stocktakeID: UUID

    var body: some View {
        if let s = store.stocktakes.first(where: { $0.id == stocktakeID }) {
            List {
                Section {
                    ForEach(s.items) { item in
                        NavigationLink {
                            StockItemView(item: item, stocktake: s).environmentObject(store)
                        } label: {
                            ItemRow(item: item)
                        }
                    }
                    .onDelete { store.delete(items: $0, in: s) }
                }
                Section(StockCopy.totals) {
                    ForEach(s.totals) { t in
                        HStack {
                            Text(StockCopy.itemTitle(material: StockCopy.materialName(t.material),
                                                     thickness: t.thicknessMM.map { StockCopy.mm($0) } ?? "",
                                                     size: t.size?.label ?? ""))
                            Spacer()
                            Text(StockCopy.totalLine(pieces: t.pieces, sqft: t.squareFeet)).foregroundStyle(.secondary)
                        }
                    }
                    if let url = store.csvFile(for: s) {
                        ShareLink(item: url) { Label(StockCopy.exportCSV, systemImage: "tablecells") }
                    }
                    ShareLink(item: store.summary(for: s)) { Label(StockCopy.shareSummary, systemImage: "text.bubble") }
                }
            }
            .navigationTitle(s.name)
        } else {
            Text(StockCopy.noItems).foregroundStyle(.secondary)
        }
    }
}

/// One saved item: change the count, thickness, size or note; see the saved evidence.
struct StockItemView: View {
    @EnvironmentObject var store: StockStore
    @Environment(\.dismiss) private var dismiss
    @State var item: StockItem
    let stocktake: Stocktake
    @State private var photo: UIImage?
    @State private var face: UIImage?

    var body: some View {
        Form {
            Section {
                Stepper(value: $item.count, in: 0...100_000) {
                    HStack {
                        Text(StockCopy.counted)
                        Spacer()
                        Text("\(item.count)").font(.title3.bold().monospacedDigit())
                    }
                }
                Picker(StockCopy.material, selection: $item.material) {
                    ForEach(StockMaterial.allCases) { Text(StockCopy.materialName($0)).tag($0) }
                }
                Picker(StockCopy.thickness, selection: Binding(get: { item.thicknessMM ?? 0 }, set: { item.thicknessMM = $0 > 0 ? $0 : nil })) {
                    Text(StockCopy.unknownThickness).tag(0.0)
                    ForEach(thicknessChoices, id: \.self) { Text(StockCopy.mm($0)).tag($0) }
                }
                Picker(StockCopy.sizeLabel, selection: $item.size) {
                    Text(StockCopy.noSize).tag(SheetSize?.none)
                    ForEach(sizeChoices) { Text($0.label).tag(SheetSize?.some($0)) }
                }
                TextField(StockCopy.note, text: $item.note)
            } footer: {
                Text("\(StockCopy.methodName(item.method)), \(item.date.formatted(date: .abbreviated, time: .shortened))")
            }
            if photo != nil || face != nil {
                Section(StockCopy.evidence) {
                    if let face {
                        Image(uiImage: face).resizable().scaledToFit().frame(maxHeight: 360)
                    }
                    if let photo {
                        Image(uiImage: photo).resizable().scaledToFit()
                    }
                }
            }
        }
        .navigationTitle(item.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(StockCopy.save) {
                    store.update(item, in: stocktake)
                    dismiss()
                }
            }
        }
        .task {
            if let url = store.evidenceURL(item, in: stocktake, file: "face.png") { face = UIImage(contentsOfFile: url.path) }
            if let url = store.evidenceURL(item, in: stocktake, file: "photo.heic"), let img = UIImage(contentsOfFile: url.path) {
                photo = img
            }
        }
    }

    private var thicknessChoices: [Double] {
        var c = store.settings.catalog(item.material)
        if let t = item.thicknessMM, !c.contains(t) { c.append(t); c.sort() }
        return c
    }

    private var sizeChoices: [SheetSize] {
        var s = store.settings.sizes
        if let z = item.size, !s.contains(z) { s.append(z) }
        return s
    }
}

/// Type a count by hand (a stack the camera cannot see, or loose sheets).
struct ManualCountView: View {
    @EnvironmentObject var store: StockStore
    let onDone: () -> Void
    @State private var material: StockMaterial = .plywood
    @State private var thickness: Double = 0
    @State private var size: SheetSize?
    @State private var count = 1
    @State private var note = ""

    var body: some View {
        NavigationStack {
            Form {
                Picker(StockCopy.material, selection: $material) {
                    ForEach(StockMaterial.allCases) { Text(StockCopy.materialName($0)).tag($0) }
                }
                Picker(StockCopy.thickness, selection: $thickness) {
                    Text(StockCopy.unknownThickness).tag(0.0)
                    ForEach(store.thicknessChoices(material, current: thickness), id: \.self) { Text(StockCopy.mm($0)).tag($0) }
                }
                Picker(StockCopy.sizeLabel, selection: $size) {
                    Text(StockCopy.noSize).tag(SheetSize?.none)
                    ForEach(store.settings.sizes) { Text($0.label).tag(SheetSize?.some($0)) }
                }
                Stepper(value: $count, in: 1...100_000) {
                    HStack {
                        Text(StockCopy.counted)
                        Spacer()
                        TextField("", value: $count, format: .number)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                }
                TextField(StockCopy.note, text: $note)
            }
            .navigationTitle(StockCopy.manualMode)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(StockCopy.cancel) { onDone() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(StockCopy.save) {
                        let item = StockItem(material: material, thicknessMM: thickness > 0 ? thickness : nil, size: size,
                                             count: count, method: "manual", confidence: .high, adjusted: false, note: note)
                        store.add(item, evidence: nil)
                        // The next count of this material starts from this thickness (0, not set,
                        // is Auto for the camera).
                        store.settings.lastMaterial = material
                        store.settings.lastThickness[material.rawValue] = thickness
                        Haptics.success()
                        onDone()
                    }
                    .disabled(count < 1)
                }
            }
            .onAppear {
                material = store.settings.lastMaterial
                thickness = store.settings.lastThickness[material.rawValue] ?? 0
                size = store.settings.lastSize[material.rawValue] ?? store.settings.sizes.first
            }
            .onChange(of: material) { _, m in
                thickness = store.settings.lastThickness[m.rawValue] ?? 0
                size = store.settings.lastSize[m.rawValue] ?? size
            }
        }
    }
}

/// The shop's thickness lists and sheet sizes.
struct StockSettingsView: View {
    @EnvironmentObject var store: StockStore
    @State private var material: StockMaterial = .plywood
    @State private var newThickness = ""
    @State private var newWidth = ""
    @State private var newLength = ""

    var body: some View {
        Form {
            Section {
                Picker(StockCopy.material, selection: $material) {
                    ForEach(StockMaterial.allCases) { Text(StockCopy.materialName($0)).tag($0) }
                }
                .pickerStyle(.segmented)
                ForEach(store.settings.catalog(material), id: \.self) { t in
                    Text(StockCopy.mm(t))
                }
                .onDelete { offsets in
                    var c = store.settings.catalog(material)
                    c.remove(atOffsets: offsets)
                    store.settings.catalogs[material.rawValue] = c
                }
                HStack {
                    TextField(StockCopy.thicknessField, text: $newThickness).keyboardType(.decimalPad)
                    Button(StockCopy.addThickness) {
                        if let t = Double(newThickness.replacingOccurrences(of: ",", with: ".")), t > 0.3, t < 60 {
                            var c = store.settings.catalog(material)
                            if !c.contains(t) { c.append(t) }
                            store.settings.catalogs[material.rawValue] = c.sorted()
                            newThickness = ""
                        }
                    }
                }
            } header: {
                Text(StockCopy.catalogTitle)
            } footer: {
                Text(StockCopy.catalogFooter)
            }

            Section {
                ForEach(store.settings.sizes) { s in
                    HStack {
                        Text(s.label)
                        Spacer()
                        Text(String(format: "%g %@", s.squareFeet, StockCopy.squareFeet)).foregroundStyle(.secondary)
                    }
                }
                .onDelete { store.settings.sizes.remove(atOffsets: $0) }
                HStack {
                    TextField(StockCopy.widthField, text: $newWidth).keyboardType(.decimalPad)
                    Text("x")
                    TextField(StockCopy.lengthField, text: $newLength).keyboardType(.decimalPad)
                    Button(StockCopy.addSize) {
                        if let w = Double(newWidth.replacingOccurrences(of: ",", with: ".")),
                           let l = Double(newLength.replacingOccurrences(of: ",", with: ".")), w > 0, l > 0, w < 40, l < 40 {
                            let s = SheetSize(widthFt: w, lengthFt: l)
                            if !store.settings.sizes.contains(s) { store.settings.sizes.append(s) }
                            newWidth = ""
                            newLength = ""
                        }
                    }
                }
            } header: {
                Text(StockCopy.sizesTitle)
            } footer: {
                Text(StockCopy.sizesFooter)
            }

            Section {
                Button(StockCopy.resetDefaults, role: .destructive) {
                    let last = store.settings
                    var d = StockSettings.defaults
                    d.lastMaterial = last.lastMaterial
                    store.settings = d
                }
            }
        }
        .navigationTitle(StockCopy.settings)
    }
}
