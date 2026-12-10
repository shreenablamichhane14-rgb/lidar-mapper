import Foundation
import SwiftUI

/// Stocktakes on disk: Documents/Stock/<id>/stocktake.json plus one folder per item with its
/// evidence. Visible in the Files app.
@MainActor
final class StockStore: ObservableObject {
    @Published private(set) var stocktakes: [Stocktake] = []
    @Published var settings = StockSettings.load() {
        didSet { if settings != oldValue { settings.save() } }
    }

    static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Stock", isDirectory: true)
    }

    init() {
        reload()
        if stocktakes.isEmpty { startNew() }
    }

    func folder(_ s: Stocktake) -> URL { Self.root.appendingPathComponent(s.id.uuidString, isDirectory: true) }

    /// The thickness choices for a material: the shop's list, with `current` added when it is not
    /// on it (a remembered thickness that was settled in a test or came from a recount).
    func thicknessChoices(_ material: StockMaterial, current: Double) -> [Double] {
        var c = settings.catalog(material)
        if current > 0, !c.contains(current) { c.append(current); c.sort() }
        return c
    }

    func reload() {
        let fm = FileManager.default
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let folders = (try? fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []
        stocktakes = folders.compactMap { url in
            guard let data = try? Data(contentsOf: url.appendingPathComponent("stocktake.json")) else { return nil }
            return try? decoder.decode(Stocktake.self, from: data)
        }
        .sorted { $0.created > $1.created }
    }

    /// The newest stocktake (one is created at start when there is none).
    var current: Stocktake { stocktakes.first ?? Stocktake(name: StockCopy.title) }

    @discardableResult
    func startNew() -> Stocktake {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        let s = Stocktake(name: StockCopy.stocktakeName(f.string(from: Date())))
        write(s)
        reload()
        return s
    }

    func write(_ s: Stocktake) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: folder(s), withIntermediateDirectories: true)
            try encoder.encode(s).write(to: folder(s).appendingPathComponent("stocktake.json"), options: .atomic)
        } catch {
            LogStore.shared.write("stocktake save failed: \(error.localizedDescription)", category: "stock")
        }
    }

    /// Adds an item to the current stocktake and writes its evidence next to it.
    func add(_ item: StockItem, evidence: StockEvidence?) {
        var s = stocktakes.first ?? startNew()
        var item = item
        if let evidence {
            let name = "item-" + item.id.uuidString.prefix(8)
            let dir = folder(s).appendingPathComponent(String(name), isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                if let d = evidence.photoHEIC { try d.write(to: dir.appendingPathComponent("photo.heic"), options: .atomic) }
                if let d = evidence.facePNG { try d.write(to: dir.appendingPathComponent("face.png"), options: .atomic) }
                if let d = evidence.resultJSON { try d.write(to: dir.appendingPathComponent("result.json"), options: .atomic) }
                if let d = evidence.depthBin { try d.write(to: dir.appendingPathComponent("depth.bin"), options: .atomic) }
                item.evidence = String(name)
            } catch {
                LogStore.shared.write("evidence save failed: \(error.localizedDescription)", category: "stock")
            }
        }
        s.items.insert(item, at: 0)
        write(s)
        reload()
        LogStore.shared.write("saved item: \(item.material.rawValue) \(item.thicknessMM ?? 0) mm x\(item.count) (\(item.method), \(item.confidence.rawValue), adjusted \(item.adjusted))", category: "stock")
    }

    func update(_ item: StockItem, in stocktake: Stocktake) {
        guard var s = stocktakes.first(where: { $0.id == stocktake.id }),
              let i = s.items.firstIndex(where: { $0.id == item.id }) else { return }
        s.items[i] = item
        write(s)
        reload()
    }

    func delete(items offsets: IndexSet, in stocktake: Stocktake) {
        guard var s = stocktakes.first(where: { $0.id == stocktake.id }) else { return }
        s.items.remove(atOffsets: offsets)
        write(s)
        reload()
    }

    func rename(_ stocktake: Stocktake, to name: String) {
        guard var s = stocktakes.first(where: { $0.id == stocktake.id }) else { return }
        s.name = name
        write(s)
        reload()
    }

    func evidenceURL(_ item: StockItem, in stocktake: Stocktake, file: String) -> URL? {
        guard let e = item.evidence else { return nil }
        let url = folder(stocktake).appendingPathComponent(e, isDirectory: true).appendingPathComponent(file)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Export

    /// A CSV file of the stocktake (one row per counted stack, then the totals).
    func csvFile(for s: Stocktake) -> URL? {
        func field(_ v: String) -> String {
            v.contains(",") || v.contains("\"") || v.contains("\n") ? "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : v
        }
        let iso = ISO8601DateFormatter()
        var lines = ["Stocktake,Counted at,Material,Thickness mm,Size,Pieces,Sq ft each,Total sq ft,Method,Confidence,Adjusted,Note"]
        for item in s.items.reversed() {
            lines.append([s.name, iso.string(from: item.date), StockCopy.materialName(item.material),
                          item.thicknessMM.map { String(format: "%g", $0) } ?? "", item.size?.label ?? "",
                          String(item.count), item.size.map { String(format: "%g", $0.squareFeet) } ?? "",
                          String(format: "%.1f", item.squareFeet), StockCopy.methodName(item.method),
                          item.confidence.rawValue, item.adjusted ? "yes" : "no", item.note].map(field).joined(separator: ","))
        }
        lines.append("")
        lines.append("Totals,,Material,Thickness mm,Size,Pieces,,Total sq ft,,,,")
        for t in s.totals {
            lines.append(["", "", StockCopy.materialName(t.material), t.thicknessMM.map { String(format: "%g", $0) } ?? "",
                          t.size?.label ?? "", String(t.pieces), "", String(format: "%.1f", t.squareFeet), "", "", "", ""].map(field).joined(separator: ","))
        }
        let safe = s.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe).csv")
        do {
            try (lines.joined(separator: "\n") + "\n").data(using: .utf8)?.write(to: url, options: .atomic)
            return url
        } catch {
            LogStore.shared.write("csv export failed: \(error.localizedDescription)", category: "stock")
            return nil
        }
    }

    /// Plain text for WhatsApp or Telegram.
    func summary(for s: Stocktake) -> String {
        var out = [s.name]
        for t in s.totals {
            let name = StockCopy.itemTitle(material: StockCopy.materialName(t.material),
                                           thickness: t.thicknessMM.map { StockCopy.mm($0) } ?? "",
                                           size: t.size?.label ?? "")
            out.append("\(name): \(StockCopy.totalLine(pieces: t.pieces, sqft: t.squareFeet))")
        }
        let pcs = s.totals.reduce(0) { $0 + $1.pieces }
        let sqft = s.totals.reduce(0) { $0 + $1.squareFeet }
        out.append("\(StockCopy.totals): \(StockCopy.totalLine(pieces: pcs, sqft: sqft))")
        return out.joined(separator: "\n")
    }
}
