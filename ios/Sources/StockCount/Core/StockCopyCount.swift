import Foundation

/// Counter reasons that came with the LiDAR stack finder, the count along single lines and the
/// thickness checks. The wording follows tools/stockcount/stackcount.py.
extension StockCopy {
    static let stackCut = "The stack face runs to the edge of the picture, so only the sheets inside the box were counted. If the stack is taller than the box, step back and take it again."
    static let beyondBox = "The stack face goes on beyond the box. Only the sheets inside the box were counted."
    static func tiltedView(_ degrees: Double) -> String {
        "The phone is at a slant of \(Int(degrees.rounded())) degrees to the sheet edges. Hold it square in front of them and take it again."
    }

    /// Sheets the slot model dropped but the LiDAR puts on the stack.
    static func fromFace(_ n: Int) -> String {
        "\(n) \(n == 1 ? "sheet sits" : "sheets sit") in shadow or out of line and \(n == 1 ? "was" : "were") counted from the LiDAR face. Check them."
    }

    /// The count taken along single narrow lines overruled the count on the averaged edges.
    static func byLines(agree: Int, lines: Int, count: Int) -> String {
        "The sheets do not lie straight across this stack, so it was counted along \(lines) lines. \(agree) of them agree on \(count)."
    }

    /// A thickness was chosen, but the edges fit another one better.
    static func looksLike(apart: Double, looks: Double, known: Double, count: Int) -> String {
        "The edges are \(String(format: "%.1f", apart)) mm apart: this looks like \(mm(looks)) sheets, not \(mm(known)) (\(count) sheets). Check the thickness."
    }

    /// The count does not fit the height the LiDAR measures.
    static func heightReason(lo: Double, hi: Double, fitLo: Int, fitHi: Int, thickness: Double, count: Int) -> String {
        let a = Int(lo.rounded()), b = Int(hi.rounded())
        let tall = a == b ? "\(a)" : "\(a) to \(b)"
        let sheets = fitLo == fitHi ? "\(fitLo)" : "\(fitLo) to \(fitHi)"
        return "By LiDAR the stack is \(tall) mm tall. That is \(sheets) sheets of \(mm(thickness)), not \(count). Check the thickness and the count."
    }
}
