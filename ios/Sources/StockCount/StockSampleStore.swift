import Foundation
import SwiftUI
import UIKit

/// Test stacks on disk: Documents/Stock/Samples/<folder>/ with sample.json and one subfolder per
/// reading (see Core/StockSample.swift for the layout). Visible in the Files app, pulled over USB
/// by tools/stockcount/pull_samples.py, or sent as one zip from the app.
@MainActor
final class StockSampleStore: ObservableObject {
    struct Entry: Identifiable {
        var sample: StockSample
        var folder: URL
        var bytes: Int64
        var id: UUID { sample.id }
    }

    @Published private(set) var entries: [Entry] = []

    nonisolated static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Stock", isDirectory: true)
            .appendingPathComponent("Samples", isDirectory: true)
    }

    init() { reload() }

    func reload() {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []
        entries = folders.compactMap { url in
            guard let data = try? Data(contentsOf: url.appendingPathComponent("sample.json")),
                  let s = try? StockSampleFile.decode(data) else { return nil }
            return Entry(sample: s, folder: url, bytes: Self.size(of: url))
        }
        .sorted { $0.sample.created > $1.sample.created }
    }

    /// Writes a finished test stack (off the main thread; call `reload()` afterwards). Files go
    /// into a hidden folder first and are moved into place at the end, so a half-written test
    /// never shows up as a test.
    nonisolated static func write(_ sample: StockSample, readings: [StockSampleReadingFiles]) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.root, withIntermediateDirectories: true)
        let final = Self.root.appendingPathComponent(StockSampleFile.folderName(sample), isDirectory: true)
        let temp = Self.root.appendingPathComponent(".writing-" + sample.id.uuidString, isDirectory: true)
        try? fm.removeItem(at: temp)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        let encoder = StockSampleFile.encoder()
        for r in readings {
            let dir = temp.appendingPathComponent(r.reading.kind, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let m = r.model
            if let d = m.photoData {
                try d.write(to: dir.appendingPathComponent(r.reading.kind == "photo" ? "photo.heic" : "snapshot.heic"), options: .atomic)
            }
            if let depth = m.depth {
                try StockEvidence.depthFile(depth).write(to: dir.appendingPathComponent("depth.bin"), options: .atomic)
            }
            try StockFaceFile.encode(luma: m.face, cb: m.cb, cr: m.cr, onFace: m.onFace, sY: m.count.sY, sX: m.count.sX)
                .write(to: dir.appendingPathComponent("face.bin"), options: .atomic)
            if let png = StockImageIO.uiImage(luma: m.face, cb: m.cb, cr: m.cr, maxSide: 4096)?.pngData() {
                try png.write(to: dir.appendingPathComponent("face.png"), options: .atomic)
            }
            let result = StockResultFile(count: m.count, geometry: m.geometry, manualOffset: 0, knownThickness: m.knownThickness,
                                         method: m.method, material: m.material.rawValue, catalog: m.catalog)
            try encoder.encode(result).write(to: dir.appendingPathComponent("result.json"), options: .atomic)
            if let auto = m.autoCount {
                let a = StockResultFile(count: auto, geometry: m.geometry, manualOffset: 0, knownThickness: nil,
                                        method: m.method, material: m.material.rawValue, catalog: m.catalog)
                try encoder.encode(a).write(to: dir.appendingPathComponent("result-auto.json"), options: .atomic)
            }
            if let sweep = m.sweepDir, fm.fileExists(atPath: sweep.path) {
                for name in (try? fm.contentsOfDirectory(atPath: sweep.path)) ?? [] {
                    try fm.moveItem(at: sweep.appendingPathComponent(name), to: dir.appendingPathComponent(name))
                }
                try? fm.removeItem(at: sweep)
            }
        }
        try StockSampleFile.encode(sample).write(to: temp.appendingPathComponent("sample.json"), options: .atomic)
        try? fm.removeItem(at: final)
        try fm.moveItem(at: temp, to: final)
        LogStore.shared.write("sample saved: \(final.lastPathComponent), \(Self.size(of: final) / 1024) KB", category: "stock")
        return final
    }

    /// Changes sample.json of a saved test (the readings and their files stay).
    func update(_ sample: StockSample) {
        guard let e = entries.first(where: { $0.id == sample.id }) else { return }
        do {
            try StockSampleFile.encode(sample).write(to: e.folder.appendingPathComponent("sample.json"), options: .atomic)
        } catch {
            LogStore.shared.write("sample update failed: \(error.localizedDescription)", category: "stock")
        }
        reload()
    }

    func delete(_ ids: [UUID]) {
        for e in entries where ids.contains(e.id) {
            try? FileManager.default.removeItem(at: e.folder)
            LogStore.shared.write("sample deleted: \(e.folder.lastPathComponent)", category: "stock")
        }
        reload()
    }

    var totalBytes: Int64 { entries.reduce(0) { $0 + $1.bytes } }

    // MARK: - Sending

    /// One zip of the given folder in the temporary folder, made by the system's file
    /// coordinator (it zips a folder read "for uploading"). Runs off the main thread.
    nonisolated static func zip(_ folder: URL, name: String) -> URL? {
        var out: URL?
        var coordError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: [.forUploading], error: &coordError) { zipped in
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: dest)
            do {
                try FileManager.default.copyItem(at: zipped, to: dest)
                out = dest
            } catch {
                LogStore.shared.write("zip copy failed: \(error.localizedDescription)", category: "stock")
            }
        }
        if let coordError { LogStore.shared.write("zip failed: \(coordError.localizedDescription)", category: "stock") }
        return out
    }

    nonisolated static func size(of folder: URL) -> Int64 {
        var total: Int64 = 0
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        if let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) {
            for case let url as URL in e {
                if let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true { total += Int64(v.fileSize ?? 0) }
            }
        }
        return total
    }

    /// Leftovers of an interrupted save or sweep.
    nonisolated static func cleanTemporary() {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where name.hasPrefix(".writing-") {
            try? fm.removeItem(at: root.appendingPathComponent(name))
        }
        let tmp = fm.temporaryDirectory
        for name in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? [] where name.hasPrefix("sweep-") {
            try? fm.removeItem(at: tmp.appendingPathComponent(name))
        }
    }
}

/// One reading of a test stack and the model it came from (its files are written from the model).
struct StockSampleReadingFiles {
    var reading: StockSampleReading
    var model: StockReviewModel
}

/// The system share sheet for files made on demand (ShareLink needs the file up front).
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// A file to share, for `.sheet(item:)`.
struct SharedFile: Identifiable {
    let url: URL
    var id: String { url.path }
}
