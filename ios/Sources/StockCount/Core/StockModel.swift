import Foundation

/// A sheet size in feet (8 x 4 ft is 32 sq ft per sheet).
struct SheetSize: Codable, Hashable, Identifiable {
    var widthFt: Double
    var lengthFt: Double

    var id: String { label }
    var label: String { "\(Self.number(widthFt)) x \(Self.number(lengthFt)) ft" }
    var squareFeet: Double { widthFt * lengthFt }

    static func number(_ v: Double) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
    }

    static let defaults: [SheetSize] = [
        SheetSize(widthFt: 8, lengthFt: 4), SheetSize(widthFt: 7, lengthFt: 4), SheetSize(widthFt: 7, lengthFt: 3),
        SheetSize(widthFt: 6, lengthFt: 4), SheetSize(widthFt: 6, lengthFt: 3), SheetSize(widthFt: 8, lengthFt: 6),
        SheetSize(widthFt: 10, lengthFt: 6),
    ]
}

/// One counted stack.
struct StockItem: Codable, Identifiable, Hashable {
    var id = UUID()
    var date = Date()
    var material: StockMaterial
    var thicknessMM: Double?
    var size: SheetSize?
    var count: Int
    var method: String              // "photo", "sweep" or "manual"
    var confidence: StackConfidence
    var adjusted: Bool              // the user changed the counted slots
    var note: String = ""
    var evidence: String?           // folder name with the photo and the straightened face

    var squareFeet: Double { Double(count) * (size?.squareFeet ?? 0) }

    var title: String {
        StockCopy.itemTitle(material: StockCopy.materialName(material),
                            thickness: thicknessMM.map { StockCopy.mm($0) } ?? "",
                            size: size?.label ?? "")
    }
}

/// A counting session: everything counted in one go, such as one godown on one day.
struct Stocktake: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var created = Date()
    var items: [StockItem] = []

    struct Total: Identifiable {
        var material: StockMaterial
        var thicknessMM: Double?
        var size: SheetSize?
        var pieces: Int
        var squareFeet: Double
        var id: String { "\(material.rawValue)-\(thicknessMM ?? -1)-\(size?.label ?? "")" }
    }

    /// Pieces and square feet per material, thickness and size.
    var totals: [Total] {
        var map: [String: Total] = [:]
        for item in items {
            let key = "\(item.material.rawValue)-\(item.thicknessMM ?? -1)-\(item.size?.label ?? "")"
            var t = map[key] ?? Total(material: item.material, thicknessMM: item.thicknessMM, size: item.size, pieces: 0, squareFeet: 0)
            t.pieces += item.count
            t.squareFeet += item.squareFeet
            map[key] = t
        }
        return map.values.sorted {
            ($0.material.rawValue, $0.thicknessMM ?? 0, $0.size?.label ?? "") < ($1.material.rawValue, $1.thicknessMM ?? 0, $1.size?.label ?? "")
        }
    }
}

/// The shop's own lists, kept on the phone.
struct StockSettings: Codable, Equatable {
    var catalogs: [String: [Double]]
    var sizes: [SheetSize]
    var lastMaterial: StockMaterial
    var lastThickness: [String: Double]     // 0 means Auto
    var lastSize: [String: SheetSize]

    static var defaults: StockSettings {
        var catalogs: [String: [Double]] = [:]
        for m in StockMaterial.allCases { catalogs[m.rawValue] = m.defaultCatalog }
        return StockSettings(catalogs: catalogs, sizes: SheetSize.defaults, lastMaterial: .plywood,
                             lastThickness: [:], lastSize: [:])
    }

    func catalog(_ m: StockMaterial) -> [Double] { (catalogs[m.rawValue] ?? m.defaultCatalog).sorted() }

    private static let key = "stock.settings.v1"

    static func load() -> StockSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let s = try? JSONDecoder().decode(StockSettings.self, from: data) else { return .defaults }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}

/// Files saved with a counted item: the photo (with its LiDAR depth), the straightened face and
/// the counter's full result, so a count can be checked or re-run later.
struct StockEvidence {
    var photoHEIC: Data?
    var facePNG: Data?
    var resultJSON: Data?
    /// The LiDAR depth map as the counter saw it (see `depthFile`).
    var depthBin: Data? = nil

    /// depth.bin: width and height (Int32, little-endian), then width x height Float32 depths
    /// in metres, then width x height UInt8 confidences (0 low, 1 medium, 2 high) when known.
    static func depthFile(_ d: DepthImage) -> Data {
        var out = Data(capacity: 8 + d.depth.count * 5)
        var w = Int32(d.width).littleEndian, h = Int32(d.height).littleEndian
        withUnsafeBytes(of: &w) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &h) { out.append(contentsOf: $0) }
        for v in d.depth {
            var bits = v.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        }
        if let c = d.confidence { out.append(contentsOf: c) }
        return out
    }
}

/// What is saved next to an item as result.json: the counter's full output and the geometry.
struct StockResultFile: Codable {
    var count: StackCount
    var geometry: [String: Double]
    var manualOffset: Int
    var knownThickness: Double?
    var method: String
    var material: String? = nil
    /// The thickness list the counter snapped to.
    var catalog: [Double]? = nil
    /// The counter's own sheet flags for `count.slots`, when slots were then changed by hand
    /// (`count.slots` holds the flags as saved).
    var algorithmSheets: [Bool]? = nil
}
