import SwiftUI
import UIKit

/// The on-screen check of a count (StockCheckSession): compare the marks with the real stack,
/// first the top end, then the bottom end, then ten sheets at a time. Every answer can be taken
/// back, and the check can stop early; what was checked is kept either way.
struct StockCheckView: View {
    let face: FloatImage
    let cb: FloatImage?
    let cr: FloatImage?
    let onFace: [Bool]?
    let pitchPx: Double
    /// The finished (or stopped) check, or nil when cancelled.
    let onDone: (StockCheckSession?) -> Void

    @State private var session: StockCheckSession
    @State private var image: CGImage?

    init(face: FloatImage, cb: FloatImage?, cr: FloatImage?, onFace: [Bool]?, slots: [StackSlot], pitchPx: Double,
         reading: String, variant: String, onDone: @escaping (StockCheckSession?) -> Void) {
        self.face = face
        self.cb = cb
        self.cr = cr
        self.onFace = onFace
        self.pitchPx = pitchPx
        self.onDone = onDone
        _session = State(initialValue: StockCheckSession(slots: slots, reading: reading, variant: variant, now: Self.now()))
    }

    static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                header
                let w = session.window(rows: face.height, pitch: max(pitchPx, 1))
                FaceWindowView(image: image, rows: face.height, slots: session.slots, onFace: onFace, window: w.rows,
                               focus: w.focus, number: { session.sheetNumber($0) },
                               onTap: { i in
                                   session.answer(.toggle(i), now: Self.now())
                                   Haptics.selection()
                               })
                    .background(Color.black, in: RoundedRectangle(cornerRadius: 10))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .frame(maxHeight: .infinity)
                tally
                buttons
            }
            .padding()
            .navigationTitle(StockCopy.checkTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(StockCopy.cancel) { onDone(nil) }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(StockCopy.back) {
                        session.back(now: Self.now())
                        Haptics.selection()
                    }
                    .disabled(!session.canGoBack)
                }
            }
        }
        .onAppear {
            if image == nil { image = StockImageIO.uiImage(luma: face, cb: cb, cr: cr, maxSide: 8192)?.cgImage }
        }
    }

    // MARK: - Parts

    private var ends: (first: Int, last: Int)? { StockCheckPlan.ends(session.slots) }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch session.step {
            case .top:
                Text(StockCopy.checkTop).font(.title3.bold())
                Text(topQuestion).font(.callout)
            case .bottom:
                Text(StockCopy.checkBottom).font(.title3.bold())
                Text(bottomQuestion).font(.callout)
            case .group(let a, let b):
                HStack {
                    Text(StockCopy.groupTitle(session.sheetNumber(a), session.sheetNumber(b))).font(.title3.bold())
                    Spacer()
                    if let p = session.groupProgress {
                        Text(StockCopy.groupProgress(p.current, p.total)).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Text(StockCopy.groupHint).font(.callout)
            case .done:
                Text(StockCopy.checkFinished(session.checkedCount)).font(.title3.bold())
            }
        }
    }

    private var topQuestion: String {
        let n = ends.map { session.sheetNumber($0.first) } ?? 1
        if session.record.extraAbove > 0 {
            return "\(StockCopy.outsideAbove(session.record.extraAbove)). \(StockCopy.checkTopQuestion(n))"
        }
        return StockCopy.checkTopQuestion(n)
    }

    private var bottomQuestion: String {
        let n = ends.map { session.sheetNumber($0.last) } ?? 1
        if session.record.extraBelow > 0 {
            return "\(StockCopy.outsideBelow(session.record.extraBelow)). \(StockCopy.checkBottomQuestion(n))"
        }
        return StockCopy.checkBottomQuestion(n)
    }

    private var tally: some View {
        HStack(spacing: 8) {
            Text(StockCopy.runningCount(session.checkedCount)).font(.headline.monospacedDigit())
            Spacer()
            if session.record.extraAbove > 0 { chip(StockCopy.outsideAbove(session.record.extraAbove)) }
            if session.record.extraBelow > 0 { chip(StockCopy.outsideBelow(session.record.extraBelow)) }
            if session.record.groupOffset != 0 { chip(StockCopy.groupFixes(session.record.groupOffset)) }
        }
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.caption.bold())
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.orange.opacity(0.18), in: Capsule())
            .foregroundStyle(.orange)
    }

    @ViewBuilder private var buttons: some View {
        VStack(spacing: 8) {
            switch session.step {
            case .top:
                big(StockCopy.checkCorrect, prominent: true) { answer(.correct) }
                HStack(spacing: 8) {
                    big(StockCopy.addOnTop) { answer(.addAbove) }
                    big(session.record.extraAbove > 0 ? StockCopy.minusExtra : StockCopy.notASheet) { answer(.removeTop) }
                }
            case .bottom:
                big(StockCopy.checkCorrect, prominent: true) { answer(.correct) }
                HStack(spacing: 8) {
                    big(StockCopy.addBelowLast) { answer(.addBelow) }
                    big(session.record.extraBelow > 0 ? StockCopy.minusExtra : StockCopy.notASheet) { answer(.removeBottom) }
                }
            case .group:
                big(StockCopy.groupCorrect, prominent: true) { answer(.correct) }
                HStack(spacing: 8) {
                    big(StockCopy.plusHidden) { answer(.plus) }
                    big(StockCopy.minusExtra) { answer(.minus) }
                }
            case .done:
                big(StockCopy.useCheck, prominent: true) { onDone(session) }
            }
            if session.step != .done {
                Button(StockCopy.stopCheck) {
                    session.stop(now: Self.now())
                    Haptics.warning()
                }
                .font(.footnote)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func answer(_ a: StockCheckSession.Answer) {
        let before = session.step
        session.answer(a, now: Self.now())
        if session.step != before { Haptics.success() } else { Haptics.selection() }
    }

    private func big(_ title: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Group {
            if prominent {
                Button(action: action) {
                    Text(title).font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button(action: action) {
                    Text(title).font(.subheadline).multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.bordered)
            }
        }
    }
}

/// A window of the straightened face, fitted to the view's height: the picture with the slot
/// boundaries, and a bar at the right with every slot (green counted, red box not counted, grey
/// off the stack face) and the sheet numbers. The slots being asked about are outlined.
struct FaceWindowView: View {
    let image: CGImage?
    let rows: Int
    let slots: [StackSlot]
    let onFace: [Bool]?
    let window: ClosedRange<Double>
    let focus: ClosedRange<Int>?
    let number: (Int) -> Int
    let onTap: (Int) -> Void

    private let barWidth: CGFloat = 58

    var body: some View {
        GeometryReader { geo in
            let faceWidth = max(60, geo.size.width - barWidth)
            let span = max(1, window.upperBound - window.lowerBound)
            let scale = geo.size.height / CGFloat(span)
            ZStack(alignment: .topLeading) {
                if let image, let part = crop(image) {
                    Image(decorative: part.image, scale: 1)
                        .resizable()
                        .interpolation(scale > 2 ? .none : .medium)
                        .frame(width: faceWidth, height: CGFloat(part.rows.upperBound - part.rows.lowerBound) * scale)
                        .offset(y: CGFloat(part.rows.lowerBound - window.lowerBound) * scale)
                }
                Canvas { ctx, size in
                    draw(&ctx, size: size, faceWidth: faceWidth, scale: scale)
                }
                .allowsHitTesting(false)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .clipped()
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { p in
                let row = window.lowerBound + Double(p.y / scale)
                if let i = slots.firstIndex(where: { row >= $0.start && row < $0.end }) { onTap(i) }
            }
        }
    }

    private func draw(_ ctx: inout GraphicsContext, size: CGSize, faceWidth: CGFloat, scale: CGFloat) {
        func y(_ row: Double) -> CGFloat { CGFloat(row - window.lowerBound) * scale }
        if let onFace {
            let r0 = max(0, Int(window.lowerBound)), r1 = min(onFace.count, Int(window.upperBound.rounded(.up)))
            if r1 > r0 {
                for r in r0..<r1 where !onFace[r] {
                    ctx.fill(Path(CGRect(x: faceWidth + 2, y: y(Double(r)), width: 6, height: max(0.5, scale))), with: .color(.gray))
                }
            }
        }
        for (i, slot) in slots.enumerated() where slot.end > window.lowerBound && slot.start < window.upperBound {
            let y0 = y(slot.start), y1 = y(slot.end)
            let h = max(1, y1 - y0)
            if slot.sheet {
                ctx.fill(Path(CGRect(x: 0, y: y0, width: faceWidth, height: h)), with: .color(.green.opacity(0.12)))
            }
            var line = Path()
            line.move(to: CGPoint(x: 0, y: y0))
            line.addLine(to: CGPoint(x: faceWidth, y: y0))
            ctx.stroke(line, with: .color(.yellow.opacity(0.45)), lineWidth: 0.7)
            let box = CGRect(x: faceWidth + 10, y: y0 + min(1, h / 4), width: 16, height: max(1, h - min(2, h / 2)))
            if slot.sheet {
                ctx.fill(Path(box), with: .color(.green))
                if h >= 11 || number(i) % 5 == 0 {
                    ctx.draw(Text("\(number(i))").font(.system(size: min(13, max(9, h * 0.6)), weight: .semibold).monospacedDigit())
                                .foregroundColor(.white),
                             at: CGPoint(x: faceWidth + 30, y: (y0 + y1) / 2), anchor: .leading)
                }
            } else {
                ctx.stroke(Path(box.insetBy(dx: 1, dy: min(1, h / 4))), with: .color(.red), lineWidth: 1.2)
            }
        }
        if let focus, focus.lowerBound < slots.count {
            let a = slots[focus.lowerBound], b = slots[min(focus.upperBound, slots.count - 1)]
            let rect = CGRect(x: 1, y: y(a.start), width: size.width - 2, height: max(2, y(b.end) - y(a.start)))
            ctx.stroke(Path(roundedRect: rect, cornerRadius: 4), with: .color(.cyan), lineWidth: 2)
        }
    }

    /// The image rows covering the window, cut on whole image pixels, and the face rows they span.
    private func crop(_ image: CGImage) -> (image: CGImage, rows: ClosedRange<Double>)? {
        let k = Double(image.height) / Double(max(rows, 1))
        let p0 = max(0, Int((window.lowerBound * k).rounded(.down)))
        let p1 = min(image.height, Int((window.upperBound * k).rounded(.up)))
        guard p1 > p0, let part = image.cropping(to: CGRect(x: 0, y: p0, width: image.width, height: p1 - p0)) else { return nil }
        return (part, (Double(p0) / k)...(Double(p1) / k))
    }
}
