import Foundation

// Test stacks: a few real stacks counted carefully, with everything kept, so the counter can be
// checked and tuned on real sheets. One folder per stack under Documents/Stock/Samples:
//
//   sample.json          this record (StockSample)
//   photo/               the photo reading: photo.heic (with depth), depth.bin, face.bin, face.png,
//                        result.json (the counter's own result, before any check), result-auto.json
//   sweep/               the sweep reading: snapshot.heic, face.bin, face.png, result.json,
//                        result-auto.json, sweep.json and frames/ (camera frames with pose,
//                        intrinsics and LiDAR depth, enough to rebuild the sweep on a computer)
//
// result.json holds what the counter said; sample.json holds what the person said: their own
// counts, every answer of the on-screen check and the final sheet flag of every slot.

/// One test stack.
struct StockSample: Codable, Identifiable {
    var id = UUID()
    var created = Date()
    var appVersion = ""
    var material: StockMaterial
    /// The thickness the person chose (nil: not sure).
    var thicknessMM: Double?
    var size: SheetSize?
    var note = ""
    /// The person's own count: "hand" counted on the stack, "bill" from the bill or stock book.
    var handCount: Int?
    var handSource = "hand"
    /// Whether the count was typed before the app showed any count of its own.
    var handCountFirst = true
    /// A second hand count, asked for when the first one and the check disagree.
    var handCount2: Int?
    var readings: [StockSampleReading] = []
    var check: StockCheckRecord?
    var finalCount: Int?
    var status: StockSampleStatus = .unchecked
    /// How many sheets the LiDAR height of the stack face suggests.
    var heightSheets: Double?
    /// Sheet pitch measured from the checked sheets (mm).
    var measuredMM: Double?
    /// When the measured and the chosen thickness disagree: "chosen", "measured" or "unsure".
    var thicknessAnswer: String?
    /// The thickness the person settled on when they said the measured one is right (snapped to
    /// the shop's list). Nil keeps the one chosen at the start.
    var settledMM: Double?
    var addedToStocktake = false

    func reading(_ kind: String) -> StockSampleReading? { readings.first { $0.kind == kind } }

    /// The thickness for titles and the stocktake line: the settled one, else the chosen one.
    var finalThicknessMM: Double? { settledMM ?? thicknessMM }
}

/// A test stack's fixed choices, when a counting screen is opened from Test a Stack.
struct StockSampleSetup: Equatable {
    var material: StockMaterial
    var thicknessMM: Double?
}

/// How far the final count can be trusted.
enum StockSampleStatus: String, Codable {
    case confirmed      // the person's count and the checked count agree
    case handTwice      // two hand counts agree with each other but not with the check
    case checked        // checked on screen, no hand count to compare with
    case disputed       // the sources disagree; the person picked the final count (or none)
    case unchecked      // nothing was checked
}

/// One counter reading of the stack. Its files are in the folder named like `kind`.
struct StockSampleReading: Codable, Identifiable {
    var kind: String                    // "photo" or "sweep"
    var count: Int                      // with the chosen thickness (Auto when none was chosen)
    var confidence: StackConfidence
    var thicknessMM: Double             // measured pitch
    var knownThickness: Double?
    /// The same face counted again with Auto thickness, when a thickness was chosen.
    var autoCount: Int?
    var autoThicknessMM: Double?
    var autoConfidence: StackConfidence?
    var seconds: Double = 0             // analysis time
    var id: String { kind }
}

/// The on-screen check of one reading. Every answer is kept, so a hurried or wrong answer can
/// be seen later, with the final sheet flag of every slot (the labels the counter learns from).
struct StockCheckRecord: Codable {
    var reading: String                 // "photo" or "sweep"
    var variant: String                 // "chosen" (the chosen thickness) or "auto"
    var appCount: Int                   // the reading's count before the check
    var checkedCount: Int               // after it, sheets outside the picture included
    var complete: Bool                  // false when the check was stopped early
    var answers: [StockCheckAnswer] = []
    var extraAbove = 0                  // sheets the picture missed above the top counted sheet
    var extraBelow = 0                  // ... below the bottom one
    var groupOffset = 0                 // +1 / -1 inside groups (sheets the marks cannot show)
    var slotSheets: [Bool] = []         // final sheet flag of every slot of the checked face
    var seconds = 0.0                   // the whole check
}

struct StockCheckAnswer: Codable, Equatable {
    var step: String                    // "top", "bottom", "group 11-20"
    var answer: String                  // "correct", "add", "remove", "toggle", "plus", "minus", "back", "stop"
    var seconds: Double                 // since the previous answer
    var slot: Int?
}

// MARK: - The on-screen check

/// Where counts go wrong, in order: the top end, the bottom end, then the sheets in between in
/// groups of ten. Each step shows a window of the straightened face; the person compares it with
/// the real stack and answers. Pure state, so the whole check is tested without a screen.
struct StockCheckSession {
    enum Step: Equatable {
        case top, bottom
        case group(Int, Int)            // slot range of the group, fixed when the step starts
        case done
    }

    enum Answer: Equatable {
        case correct                    // this end or group is right
        case addAbove, removeTop, addBelow, removeBottom
        case toggle(Int)                // a slot tapped in the picture
        case plus, minus                // in a group: a sheet the marks cannot show, or one too many

        var name: String {
            switch self {
            case .correct: return "correct"
            case .addAbove, .addBelow: return "add"
            case .removeTop, .removeBottom: return "remove"
            case .toggle: return "toggle"
            case .plus: return "plus"
            case .minus: return "minus"
            }
        }

        var slot: Int? {
            if case .toggle(let i) = self { return i }
            return nil
        }
    }

    static let groupSize = 10

    private(set) var slots: [StackSlot]
    private(set) var record: StockCheckRecord
    private(set) var step: Step
    private var history: [(slots: [StackSlot], record: StockCheckRecord, step: Step)] = []
    private var log: [StockCheckAnswer] = []
    private var started: Double
    private var last: Double
    private var stopped = false

    init(slots: [StackSlot], reading: String, variant: String, now: Double) {
        self.slots = slots
        let n = slots.filter(\.sheet).count
        record = StockCheckRecord(reading: reading, variant: variant, appCount: n, checkedCount: n, complete: false,
                                  slotSheets: slots.map(\.sheet))
        step = n == 0 ? .done : .top
        started = now
        last = now
    }

    var canGoBack: Bool { !history.isEmpty }
    var checkedCount: Int { record.checkedCount }

    mutating func answer(_ a: Answer, now: Double) {
        guard valid(a) else { return }
        history.append((slots, record, step))
        log.append(StockCheckAnswer(step: stepLabel, answer: a.name, seconds: now - last, slot: a.slot))
        last = now
        switch (step, a) {
        case (.top, .correct):
            step = .bottom
        case (.top, .addAbove):
            _ = StockCheckPlan.addAbove(&slots, record: &record)
        case (.top, .removeTop):
            StockCheckPlan.removeTop(&slots, record: &record)
        case (.bottom, .correct):
            step = nextGroup(from: 0)
        case (.bottom, .addBelow):
            _ = StockCheckPlan.addBelow(&slots, record: &record)
        case (.bottom, .removeBottom):
            StockCheckPlan.removeBottom(&slots, record: &record)
        case (.group(_, let b), .correct):
            step = nextGroup(from: b + 1)
        case (.group, .plus):
            record.groupOffset += 1
        case (.group, .minus):
            record.groupOffset -= 1
        case (_, .toggle(let i)):
            slots[i].sheet.toggle()
        default:
            break
        }
        refresh(now)
    }

    /// Undo the last answer (the log keeps it, with a "back" entry after it).
    mutating func back(now: Double) {
        guard let h = history.popLast() else { return }
        slots = h.slots
        record = h.record
        step = h.step
        stopped = false
        log.append(StockCheckAnswer(step: stepLabel, answer: "back", seconds: now - last, slot: nil))
        last = now
        refresh(now)
    }

    /// End the check here; what was checked so far is kept.
    mutating func stop(now: Double) {
        guard step != .done else { return }
        log.append(StockCheckAnswer(step: stepLabel, answer: "stop", seconds: now - last, slot: nil))
        last = now
        stopped = true
        step = .done
        refresh(now)
    }

    private func valid(_ a: Answer) -> Bool {
        switch (step, a) {
        case (.done, _): return false
        case (_, .toggle(let i)): return slots.indices.contains(i)
        case (_, .correct): return true
        case (.top, .addAbove), (.top, .removeTop), (.bottom, .addBelow), (.bottom, .removeBottom): return true
        case (.group, .plus): return true
        case (.group, .minus): return record.groupOffset > -Self.groupSize
        default: return false
        }
    }

    private func nextGroup(from start: Int) -> Step {
        guard let (a, b) = Self.group(slots, from: start, size: Self.groupSize) else { return .done }
        return .group(a, b)
    }

    private mutating func refresh(_ now: Double) {
        record.slotSheets = slots.map(\.sheet)
        record.checkedCount = StockCheckPlan.checkedCount(slots, record: record)
        record.answers = log
        record.seconds = now - started
        record.complete = step == .done && !stopped
    }

    /// The slot range holding the next `size` counted sheets from slot `from` on.
    static func group(_ slots: [StackSlot], from: Int, size: Int) -> (Int, Int)? {
        var first: Int?
        var n = 0, lastSheet = 0
        var i = max(0, from)
        while i < slots.count {
            if slots[i].sheet {
                if first == nil { first = i }
                n += 1
                lastSheet = i
                if n == size { break }
            }
            i += 1
        }
        guard let a = first else { return nil }
        return (a, lastSheet)
    }

    /// Number of the sheet in slot `i` counted from the top of the real stack (sheets added
    /// above the picture come first).
    func sheetNumber(_ i: Int) -> Int {
        slots[..<min(max(0, i), slots.count)].filter(\.sheet).count + 1 + record.extraAbove
    }

    var stepLabel: String {
        switch step {
        case .top: return "top"
        case .bottom: return "bottom"
        case .done: return "done"
        case .group(let a, let b):
            let first = sheetNumber(a)
            let n = slots[a...min(b, slots.count - 1)].filter(\.sheet).count
            return "group \(first)-\(first + max(0, n - 1))"
        }
    }

    /// Which group is showing and how many there are (1-based), for "Group 2 of 5".
    var groupProgress: (current: Int, total: Int)? {
        guard case .group(let a, _) = step else { return nil }
        let total = Int((Double(slots.filter(\.sheet).count) / Double(Self.groupSize)).rounded(.up))
        let before = slots[..<a].filter(\.sheet).count
        return (before / Self.groupSize + 1, max(1, total))
    }

    /// Face rows to show for this step and the slots to point at.
    func window(rows: Int, pitch: Double) -> (rows: ClosedRange<Double>, focus: ClosedRange<Int>?) {
        let n = slots.count
        let whole = 0.0...Double(max(1, rows))
        guard n > 0 else { return (whole, nil) }
        func clamp(_ a: Double, _ b: Double) -> ClosedRange<Double> {
            let lo = max(0, min(a, Double(rows) - 1)), hi = min(Double(rows), max(b, lo + 1))
            return lo...hi
        }
        switch step {
        case .top:
            guard let (f, _) = StockCheckPlan.ends(slots) else { return (whole, nil) }
            return (clamp(min(slots[max(0, f - 3)].start, slots[f].start - 3 * pitch), slots[min(n - 1, f + 4)].end), f...f)
        case .bottom:
            guard let (_, l) = StockCheckPlan.ends(slots) else { return (whole, nil) }
            return (clamp(slots[max(0, l - 4)].start, max(slots[min(n - 1, l + 3)].end, slots[l].end + 3 * pitch)), l...l)
        case .group(let a, let b):
            return (clamp(slots[max(0, a - 1)].start - 0.5 * pitch, slots[min(n - 1, b + 1)].end + 0.5 * pitch), a...min(b, n - 1))
        case .done:
            return (whole, nil)
        }
    }
}

// MARK: - Deciding the final count

/// Combines the person's counts and the on-screen check into the count that is kept, and says
/// when the sources disagree. People slip by one or by a whole ten when counting by hand, and
/// can wave a check through: two independent ways of counting that agree are the evidence.
enum StockConsensus {
    struct Outcome: Equatable {
        var count: Int?                 // nil: the person has to choose
        var status: StockSampleStatus
        var askRecount: Bool            // ask for one more hand count before choosing
    }

    static func decide(hand: Int?, hand2: Int?, checked: Int?) -> Outcome {
        switch (hand, checked) {
        case let (h?, c?):
            if h == c { return Outcome(count: c, status: .confirmed, askRecount: false) }
            guard let h2 = hand2 else { return Outcome(count: nil, status: .disputed, askRecount: true) }
            if h2 == c { return Outcome(count: c, status: .confirmed, askRecount: false) }
            if h2 == h { return Outcome(count: nil, status: .handTwice, askRecount: false) }
            return Outcome(count: nil, status: .disputed, askRecount: false)
        case let (nil, c?):
            return Outcome(count: c, status: .checked, askRecount: false)
        case let (h?, nil):
            return Outcome(count: h, status: .unchecked, askRecount: false)
        default:
            return Outcome(count: nil, status: .unchecked, askRecount: false)
        }
    }

    /// Median rows per counted sheet.
    static func pitchRows(_ slots: [StackSlot]) -> Double? {
        let sizes = slots.filter(\.sheet).map { $0.end - $0.start }
        guard sizes.count >= 3 else { return nil }
        let p = StackMath.median(sizes)
        return p > 0 ? p : nil
    }

    /// Sheets the stack face's LiDAR height suggests: the longest stretch of face rows on the
    /// stack plane (gaps under one and a half sheets bridged) divided by the counted sheets'
    /// median pitch. Independent of where the counter put the sheets. Nil without LiDAR.
    static func heightSheets(onFace: [Bool]?, slots: [StackSlot]) -> Double? {
        guard let onFace, !onFace.isEmpty, let pitch = pitchRows(slots) else { return nil }
        let gap = Int(1.5 * pitch)
        var bestStart = -1, bestEnd = -1, runStart = -1, last = -1
        for (r, on) in onFace.enumerated() where on {
            if last < 0 || r - last > gap + 1 { runStart = r }
            last = r
            if r - runStart > bestEnd - bestStart {
                bestStart = runStart
                bestEnd = r
            }
        }
        guard bestStart >= 0 else { return nil }
        let rows = Double(bestEnd - bestStart + 1)
        guard rows >= 2 * pitch else { return nil }
        return rows / pitch
    }

    /// Whether a count and the height estimate disagree by more than the LiDAR can explain:
    /// a centimetre of edge blur plus 1% of the height, at least one and a half sheets.
    static func heightDisagrees(count: Int, heightSheets: Double?, thicknessMM: Double) -> Bool {
        guard let h = heightSheets, thicknessMM > 0, count > 0 else { return false }
        let tolerance = max(1.5, (10 + 0.01 * h * thicknessMM) / thicknessMM)
        return abs(h - Double(count)) > tolerance
    }

    /// Stack face (LiDAR) beyond the counted sheets, in sheets above and below. A count that
    /// stops short of the end of the face leaves sheets out. The LiDAR edge blurs over about
    /// `blurMM`, so only a longer stretch counts.
    static func uncountedFace(onFace: [Bool]?, slots: [StackSlot], sY: Double, blurMM: Double) -> (above: Double, below: Double)? {
        guard let onFace, !onFace.isEmpty, sY > 0, let pitch = pitchRows(slots),
              let (f, l) = StockCheckPlan.ends(slots) else { return nil }
        let maxGap = max(1, Int(0.5 * pitch))
        func run(from start: Int, step: Int) -> Int {
            var r = start, n = 0, gap = 0
            while r >= 0 && r < onFace.count {
                if onFace[r] {
                    n += gap + 1
                    gap = 0
                } else {
                    gap += 1
                    if gap > maxGap { break }
                }
                r += step
            }
            return n
        }
        let blurRows = blurMM / sY
        let above = Double(run(from: Int(slots[f].start.rounded(.down)) - 1, step: -1)) - blurRows
        let below = Double(run(from: Int(slots[l].end.rounded(.up)), step: 1)) - blurRows
        return (max(0, above) / pitch, max(0, below) / pitch)
    }
}

// MARK: - Editing the ends

enum StockCheckPlan {
    /// Slot index of the first and the last counted sheet.
    static func ends(_ slots: [StackSlot]) -> (first: Int, last: Int)? {
        guard let a = slots.firstIndex(where: \.sheet), let b = slots.lastIndex(where: \.sheet) else { return nil }
        return (a, b)
    }

    /// "There is a sheet above the top one": the uncounted slot just above becomes a sheet when
    /// the picture shows stack face there; otherwise the sheet is outside the picture and is
    /// added as an extra. Returns whether a slot was turned on.
    static func addAbove(_ slots: inout [StackSlot], record: inout StockCheckRecord) -> Bool {
        if record.extraAbove == 0, let (first, _) = ends(slots), first > 0, !slots[first - 1].sheet, slots[first - 1].onFace {
            slots[first - 1].sheet = true
            return true
        }
        record.extraAbove += 1
        return false
    }

    static func addBelow(_ slots: inout [StackSlot], record: inout StockCheckRecord) -> Bool {
        if record.extraBelow == 0, let (_, last) = ends(slots), last + 1 < slots.count, !slots[last + 1].sheet, slots[last + 1].onFace {
            slots[last + 1].sheet = true
            return true
        }
        record.extraBelow += 1
        return false
    }

    /// "The top (bottom) mark is not a sheet": undoes an extra first, else turns the slot off.
    static func removeTop(_ slots: inout [StackSlot], record: inout StockCheckRecord) {
        if record.extraAbove > 0 {
            record.extraAbove -= 1
            return
        }
        if let (first, _) = ends(slots) { slots[first].sheet = false }
    }

    static func removeBottom(_ slots: inout [StackSlot], record: inout StockCheckRecord) {
        if record.extraBelow > 0 {
            record.extraBelow -= 1
            return
        }
        if let (_, last) = ends(slots) { slots[last].sheet = false }
    }

    /// The count after the check: sheets in the picture plus those added outside it.
    static func checkedCount(_ slots: [StackSlot], record: StockCheckRecord) -> Int {
        max(0, slots.filter(\.sheet).count + record.extraAbove + record.extraBelow + record.groupOffset)
    }
}

// MARK: - Files

/// face.bin: a straightened face at full precision (face.png is only for looking at).
///
///   "SCF1", then Int32 LE width, height, channels; Float32 LE sY mm, sX mm (24 bytes)
///   channels planes of width x height UInt16 LE, row major: luma x 65534, Cb and Cr as
///   (v + 0.5) x 65534; 65535 marks a pixel with no data
///   height bytes: 1 on the stack face (LiDAR), 0 off it, 255 unknown
enum StockFaceFile {
    struct Face {
        var luma: FloatImage
        var cb: FloatImage?
        var cr: FloatImage?
        var onFace: [Bool]?
        var sY: Double
        var sX: Double
    }

    static func encode(luma: FloatImage, cb: FloatImage?, cr: FloatImage?, onFace: [Bool]?, sY: Double, sX: Double) -> Data {
        var colour = false
        if let cb, let cr {
            colour = cb.width == luma.width && cb.height == luma.height && cr.width == luma.width && cr.height == luma.height
        }
        let channels = colour ? 3 : 1
        let n = luma.width * luma.height
        var out = Data(capacity: 24 + channels * n * 2 + luma.height)
        out.append(contentsOf: Array("SCF1".utf8))
        func u32(_ x: UInt32) {
            out.append(contentsOf: [UInt8(x & 0xFF), UInt8((x >> 8) & 0xFF), UInt8((x >> 16) & 0xFF), UInt8(x >> 24)])
        }
        u32(UInt32(bitPattern: Int32(luma.width)))
        u32(UInt32(bitPattern: Int32(luma.height)))
        u32(UInt32(bitPattern: Int32(channels)))
        u32(Float(sY).bitPattern)
        u32(Float(sX).bitPattern)
        func plane(_ img: FloatImage, offset: Float) {
            var bytes = [UInt8](repeating: 0, count: n * 2)
            for i in 0..<n {
                let v = img.pixels[i]
                let q: UInt16 = v.isFinite ? UInt16(max(0, min(65534, ((v + offset) * 65534).rounded()))) : 65535
                bytes[2 * i] = UInt8(q & 0xFF)
                bytes[2 * i + 1] = UInt8(q >> 8)
            }
            out.append(contentsOf: bytes)
        }
        plane(luma, offset: 0)
        if colour, let cb, let cr {
            plane(cb, offset: 0.5)
            plane(cr, offset: 0.5)
        }
        var flags = [UInt8](repeating: 255, count: luma.height)
        if let onFace {
            for r in 0..<min(onFace.count, luma.height) { flags[r] = onFace[r] ? 1 : 0 }
        }
        out.append(contentsOf: flags)
        return out
    }

    static func decode(_ data: Data) -> Face? {
        let b = [UInt8](data)
        guard b.count >= 24, b[0] == 0x53, b[1] == 0x43, b[2] == 0x46, b[3] == 0x31 else { return nil }
        func u32(_ o: Int) -> UInt32 { UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24 }
        let w = Int(Int32(bitPattern: u32(4))), h = Int(Int32(bitPattern: u32(8))), channels = Int(Int32(bitPattern: u32(12)))
        guard w > 0, h > 0, channels == 1 || channels == 3 else { return nil }
        let n = w * h
        guard b.count == 24 + channels * n * 2 + h else { return nil }
        func plane(_ k: Int, offset: Float) -> FloatImage {
            var px = [Float](repeating: .nan, count: n)
            let base = 24 + k * n * 2
            for i in 0..<n {
                let q = UInt16(b[base + 2 * i]) | UInt16(b[base + 2 * i + 1]) << 8
                if q != 65535 { px[i] = Float(q) / 65534 - offset }
            }
            return FloatImage(width: w, height: h, pixels: px)
        }
        let flagsAt = 24 + channels * n * 2
        let flags = Array(b[flagsAt..<(flagsAt + h)])
        let onFace: [Bool]? = flags.allSatisfy { $0 == 255 } ? nil : flags.map { $0 == 1 }
        return Face(luma: plane(0, offset: 0), cb: channels == 3 ? plane(1, offset: 0.5) : nil,
                    cr: channels == 3 ? plane(2, offset: 0.5) : nil, onFace: onFace,
                    sY: Double(Float(bitPattern: u32(16))), sX: Double(Float(bitPattern: u32(20))))
    }
}

/// sample.json and result files: ISO 8601 dates, sorted keys, so they read well in a diff. A
/// number that is not finite is written as the string "nan", "inf" or "-inf" instead of failing
/// the whole file.
enum StockSampleFile {
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        d.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return d
    }

    static func encode(_ s: StockSample) throws -> Data { try encoder().encode(s) }
    static func decode(_ data: Data) throws -> StockSample { try decoder().decode(StockSample.self, from: data) }

    /// A folder name people can read in the Files app: "2026-12-10 1432 glass 5mm 1A2B".
    static func folderName(_ s: StockSample) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HHmm"
        var parts = [f.string(from: s.created), s.material.rawValue]
        if let t = s.thicknessMM { parts.append(t == t.rounded() ? "\(Int(t))mm" : String(format: "%.1fmm", t)) }
        parts.append(String(s.id.uuidString.prefix(4)))
        return parts.joined(separator: " ")
    }
}
