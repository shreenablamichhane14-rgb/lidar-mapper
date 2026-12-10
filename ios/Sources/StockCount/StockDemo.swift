import Foundation
import UIKit

/// Simulator test runs only (launch argument `-stockDemo YES`, set by MapperUITests): a
/// synthetic stack of 14 sheets of 5 mm stands in for the camera, so every Stock Count screen
/// can be tapped through and photographed without a phone. Nothing here shows without that
/// argument.
enum StockDemo {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "stockDemo") }
    static let sheets = 14
    static let thicknessMM = 5.0

    /// The demo stack counted the way a photo or sweep would be. `extraFaceRowsAbove` marks that
    /// many rows above the stack as stack face too, as when the LiDAR sees sheets the camera
    /// missed (the review screen then warns).
    static func reading(material: StockMaterial, knownThickness: Double?, catalog: [Double], method: String,
                        extraFaceRowsAbove: Int = 0) -> StockReviewModel {
        let pitch = 9.0, top = 40, bottom = 30
        let face = StockSelfTest.face(material, sheets: sheets, pitch: pitch, width: 120, top: top, bottom: bottom, seed: 7)
        let sY = thicknessMM / pitch, sX = 0.5
        let stackEnd = top + Int(Double(sheets) * pitch)
        let firstFaceRow = max(0, top - extraFaceRowsAbove)
        let onFace = (0..<face.height).map { $0 >= firstFaceRow && $0 < stackEnd }
        // A sweep marks its face rows tightly and chooses the pitch on them; a photo does not.
        let pitchRows: [Bool]? = method == "sweep" ? onFace : nil
        let started = Date()
        func count(_ known: Double?) -> StackCount {
            // The rows on the stack are passed by a photo and by a sweep alike.
            StackAnalyzer.analyze(StackAnalyzer.Input(face: face, cb: nil, cr: nil, sY: sY, sX: sX, material: material,
                                                      knownThickness: known, catalog: catalog.isEmpty ? nil : catalog,
                                                      onFace: onFace, pitchRows: pitchRows, stackRows: onFace))
        }
        let c = count(knownThickness)
        let auto = knownThickness == nil ? nil : count(nil)
        let ms = Date().timeIntervalSince(started) * 1000
        LogStore.shared.write("demo stack (\(method)): \(c.count) \(c.confidence.rawValue)", category: "stock")
        return StockReviewModel(count: c, face: face, cb: nil, cr: nil, onFace: onFace, photo: nil, material: material,
                                knownThickness: knownThickness, method: method, photoData: nil,
                                geometry: ["s_y_mm": sY, "s_x_mm": sX, "analysis_ms": ms, "demo": 1],
                                catalog: catalog, autoCount: auto, pitchRows: pitchRows, stackRows: onFace)
    }
}
