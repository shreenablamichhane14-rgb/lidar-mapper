import Foundation

/// Which rows of a close-up sweep are stack. The Python reference is
/// tools/stockcount/sweeprows.py: this file mirrors it line by line, the self-test runs the
/// same cases, and CI compares the two on generated sweeps.
///
/// While the phone moves along the stack, every row of the stack plane is probed with the
/// LiDAR on each frame. A hand-built pile is not a plane: sheets stand proud of it or sit back
/// by centimetres. With one tolerance of 8 mm for everything (builds 9 to 14) both real sweeps
/// of 2026-12-10 lost their stack: 44% of a pile's rows were "off the face", the sweep stopped
/// by itself two seconds after it began, and the saved face counted 6 for 24.
///
///   probe   sure: within the depth tolerance of the plane, or behind it by up to `backM`.
///           proud: in front of it by up to `frontM`. deep: behind it by up to `deepM`.
///           near: in front by more. behind: behind by more (air, the wall).
///   row     by its probes over all frames (`rowKind`).
///   stack   sure rows, and runs of rows out of line that belong to the pile: a proud run with
///           stack on one side at least and nothing against it on the other (rows nearer still
///           are the floor in front of the stack); a deep run with stack on both sides. A run
///           that reaches the end of what was swept, or a row the LiDAR never saw, is pending:
///           not stack yet, and no proof that the stack has ended. Rows at floor level are
///           floor when the LiDAR sees something in front of the plane there or nothing.
///   ends    the longest run of stack rows, gaps up to `joinMM` joined (never across a floor
///           row). An end is seen when the sweep went on `joinMM` past it and `endSeenMM` of
///           those rows are surely off the stack, or a floor row is among them.
///   count   the counter gets the stack rows, widened at each end that faces air by the
///           LiDAR's soft edge.
///   finish  the sweep ends by itself when both ends are seen, the view has travelled along
///           the stack and then rested.
enum SweepRows {
    enum Tuning {
        static let frontM = 0.15          // a sheet may stand this far proud of the stack face (as in a photo)
        static let backM = 0.03           // ... or sit back this far (as in a photo)
        static let deepM = 0.10           // ... or this far, when stack lies on both sides of it
        static let joinMM = 30.0          // rows off the stack no longer than this do not end it
        static let endSeenMM = 10.0       // this much of the rows just past an end must be surely off the stack
        static let minStackMM = 20.0      // shorter than this is no stack
        static let faceShare = 4          // the LiDAR is trusted when one voted row in this many is stack
        static let softEnd = 0.025        // a LiDAR edge is soft by this share of the distance
        static let softEndMinMM = 8.0     // ... and by this much at least
        static let restSeconds = 1.5      // the view must rest this long at the end
        static let restMM = 15.0          // ... within this much along the stack
        static let minTravelMM = 40.0     // ... after it has moved at least this far along the stack
    }

    /// What one LiDAR probe, or a row by its probes, shows of the stack plane.
    enum Kind: UInt8 {
        case unseen = 0, sure, proud, deep, near, behind
    }

    /// A row after its neighbours were looked at. The first four are what the coverage bar draws.
    enum State: UInt8 {
        case unseen = 0, face, off, floor, pending
    }

    /// The probes of one row counted by kind, and how many of them lay at floor level.
    struct Votes {
        var sure: Float = 0
        var proud: Float = 0
        var deep: Float = 0
        var near: Float = 0
        var behind: Float = 0
        var floor: Float = 0

        var seen: Float { sure + proud + deep + near + behind }

        mutating func add(_ kind: Kind) {
            switch kind {
            case .sure: sure += 1
            case .proud: proud += 1
            case .deep: deep += 1
            case .near: near += 1
            case .behind: behind += 1
            case .unseen: break
            }
        }

        mutating func add(_ other: Votes) {
            sure += other.sure
            proud += other.proud
            deep += other.deep
            near += other.near
            behind += other.behind
            floor += other.floor
        }
    }

    /// The stack's run of rows and which of its ends the sweep has seen.
    struct Ends: Equatable {
        var top = false               // the end at the low row numbers was seen
        var bottom = false            // the end at the high row numbers was seen
        var floor = false             // the floor lies at one of them
        var first = -1                // first and last row of the run (indices into the states); -1: no stack
        var last = -1

        var found: Bool { first >= 0 }
    }

    /// One LiDAR probe: `delta` is the depth seen minus the depth of the plane point, in metres.
    static func probeKind(delta: Double, planeDepth: Double) -> Kind {
        let tol = max(0.008, 0.015 * planeDepth)
        if delta < -tol { return delta > -Tuning.frontM ? .proud : .near }
        if delta <= max(tol, Tuning.backM) { return .sure }
        return delta <= Tuning.deepM ? .deep : .behind
    }

    /// A row from its probe votes.
    static func rowKind(_ v: Votes) -> Kind {
        let seen = v.seen
        if seen <= 0 { return .unseen }
        if v.sure * 2 >= seen { return .sure }
        let inLine = v.sure + v.proud + v.deep
        if inLine * 2 >= seen { return v.proud >= v.deep ? .proud : .deep }
        if (inLine + v.near) * 2 >= seen { return .near }
        return .behind
    }

    /// Row states from the row kinds and the floor flags (rows with floor votes).
    static func resolve(kinds: [Kind], floor: [Bool]) -> [State] {
        let n = kinds.count
        var out = [State](repeating: .unseen, count: n)
        var flag = [Bool](repeating: false, count: n)
        for j in 0..<n {
            let k = kinds[j]
            flag[j] = floor[j] && (k == .unseen || k == .proud || k == .near)
            if k == .sure {
                out[j] = .face
            } else if flag[j] {
                out[j] = .floor
            } else if k == .unseen {
                out[j] = .unseen
            } else {
                out[j] = .off
            }
        }
        for kind in [Kind.proud, Kind.deep] {
            var r = 0
            while r < n {
                if kinds[r] != kind || flag[r] {
                    r += 1
                    continue
                }
                var e = r
                while e + 1 < n && kinds[e + 1] == kind && !flag[e + 1] { e += 1 }
                let a: Int, b: Int
                if kind == .proud {
                    a = besideProud(r - 1, kinds: kinds, flag: flag)
                    b = besideProud(e + 1, kinds: kinds, flag: flag)
                } else {
                    a = besideDeep(r - 1, states: out)
                    b = besideDeep(e + 1, states: out)
                }
                let state: State
                if a < 0 || b < 0 {
                    state = .off
                } else if a == 0 || b == 0 {
                    state = .pending
                } else if a == 2 || b == 2 {
                    state = .face
                } else {
                    state = .off
                }
                for k in r...e { out[k] = state }
                r = e + 1
            }
        }
        return out
    }

    /// What a proud run meets at row j: 2 stack, 1 nothing against it, 0 not known yet, -1
    /// against it (rows nearer still, the floor).
    private static func besideProud(_ j: Int, kinds: [Kind], flag: [Bool]) -> Int {
        if j < 0 || j >= kinds.count { return 0 }
        if flag[j] { return -1 }
        switch kinds[j] {
        case .unseen: return 0
        case .sure: return 2
        case .deep, .behind: return 1
        case .proud, .near: return -1
        }
    }

    /// What a deep run meets at row j: 2 stack, 0 not known yet, -1 anything else.
    private static func besideDeep(_ j: Int, states: [State]) -> Int {
        if j < 0 || j >= states.count { return 0 }
        switch states[j] {
        case .face: return 2
        case .unseen, .pending: return 0
        case .off, .floor: return -1
        }
    }

    /// The stack's run of rows and the ends seen. 'Top' is the end at the low row numbers. No
    /// run: the LiDAR saw too little face (glass and mirror can blind it) or the stack is
    /// shorter than `minStackMM`.
    static func stackEnds(states: [State], sYmm: Double) -> Ends {
        let n = states.count
        guard sYmm > 0, sYmm.isFinite else { return Ends() }
        var voted = 0, face = 0
        for s in states {
            if s != .unseen { voted += 1 }
            if s == .face { face += 1 }
        }
        guard voted > 0, face * Tuning.faceShare >= voted else { return Ends() }
        let join = max(1, Int(Tuning.joinMM / sYmm))
        let need = max(1, Int(Tuning.endSeenMM / sYmm))
        var bestStart = -1, bestEnd = -1
        var start = 0, last = -1
        var floorSince = false
        for r in 0..<n {
            let s = states[r]
            if s == .floor { floorSince = true }
            if s != .face { continue }
            if last < 0 || r - last - 1 > join || floorSince { start = r }
            last = r
            floorSince = false
            if bestStart < 0 || r - start > bestEnd - bestStart {
                bestStart = start
                bestEnd = r
            }
        }
        guard bestStart >= 0, Double(bestEnd - bestStart + 1) * sYmm >= Tuning.minStackMM else { return Ends() }
        let top = pastEnd(states, from: bestStart - join - 1, to: bestStart, need: need)
        let bottom = pastEnd(states, from: bestEnd + 1, to: bestEnd + join + 2, need: need)
        return Ends(top: top.seen, bottom: bottom.seen, floor: top.floor || bottom.floor, first: bestStart, last: bestEnd)
    }

    /// The rows lo..<hi just past an end of the stack: is the end seen, and is the floor among them?
    private static func pastEnd(_ states: [State], from lo: Int, to hi: Int, need: Int) -> (seen: Bool, floor: Bool) {
        let n = states.count
        var off = 0
        var floor = false
        let a = max(0, lo), b = min(n, hi)
        if a < b {
            for r in a..<b {
                if states[r] == .off {
                    off += 1
                } else if states[r] == .floor {
                    off += 1
                    floor = true
                }
            }
        }
        let whole = lo >= 0 && hi <= n          // the sweep went on far enough past the end
        return ((whole && off >= need) || floor, floor)
    }

    /// Rows by which a LiDAR edge is soft at this distance (metres).
    static func softRows(distance: Double, sYmm: Double) -> Int {
        guard sYmm > 0, sYmm.isFinite, distance.isFinite else { return 0 }
        return Int(max(Tuning.softEndMinMM, Tuning.softEnd * distance * 1000.0) / sYmm)
    }

    /// The rows the counter may count on (and fills, and chooses the pitch on): stack rows and
    /// rows the LiDAR never saw, widened by up to `soft` rows where a stack row has air beside
    /// it. Nil when the LiDAR saw too little of the face to be trusted: glass and mirror edges
    /// can defeat it, the mask would then hide the stack itself, and the counter goes by the
    /// picture alone.
    static func counterRows(states: [State], kinds: [Kind], soft: Int) -> [Bool]? {
        let n = states.count
        var voted = 0, face = 0
        for s in states {
            if s != .unseen { voted += 1 }
            if s == .face { face += 1 }
        }
        guard voted * 2 >= n, face * Tuning.faceShare >= voted else { return nil }
        var rows = [Bool](repeating: false, count: n)
        for j in 0..<n { rows[j] = states[j] == .face || states[j] == .unseen }
        for forward in [true, false] {
            var budget = 0
            for i in 0..<n {
                let j = forward ? i : n - 1 - i
                let air = (states[j] == .off || states[j] == .pending) && (kinds[j] == .deep || kinds[j] == .behind)
                if states[j] == .face {
                    budget = soft
                } else if budget > 0 && air {
                    rows[j] = true
                    budget -= 1
                } else {
                    budget = 0
                }
            }
        }
        return rows
    }

    /// Has the view stayed within `restMM` along the stack for the last `restSeconds`? `times`
    /// and `positionsMM` are the samples kept, oldest first.
    static func rested(times: [Double], positionsMM: [Double], now: Double) -> Bool {
        guard let first = times.first, now - first >= Tuning.restSeconds else { return false }
        var lo = Double.infinity, hi = -Double.infinity
        let count = min(times.count, positionsMM.count)
        for i in 0..<count where now - times[i] <= Tuning.restSeconds {
            lo = min(lo, positionsMM[i])
            hi = max(hi, positionsMM[i])
        }
        return lo <= hi && hi - lo < Tuning.restMM
    }

    // MARK: Text forms (the log, the self-test, the parity test)

    static let kindChars: [Character] = ["-", "s", "p", "d", "n", "x"]
    static let floorKindChars: [Character] = ["=", "S", "P", "D", "N", "X"]
    static let stateChars: [Character] = [".", "F", "o", "L", "p"]

    static func kinds(_ text: String) -> [Kind] {
        text.map { ch -> Kind in
            guard let i = kindChars.firstIndex(of: ch), let k = Kind(rawValue: UInt8(i)) else { return .unseen }
            return k
        }
    }

    static func states(_ text: String) -> [State] {
        text.map { ch -> State in
            guard let i = stateChars.firstIndex(of: ch), let s = State(rawValue: UInt8(i)) else { return .unseen }
            return s
        }
    }

    static func text(_ states: [State]) -> String {
        String(states.map { stateChars[Int($0.rawValue)] })
    }

    static func text(_ kind: Kind) -> String {
        String(kindChars[Int(kind.rawValue)])
    }

    static func bits(_ rows: [Bool]?) -> String {
        guard let rows else { return "-" }
        return String(rows.map { $0 ? Character("1") : Character("0") })
    }

    /// The rows as runs for the log, e.g. "x620 s40 d95 s30 P40": a letter per kind (capital,
    /// or "=" for an unseen row, when the row is at floor level) and the number of rows.
    static func runLengths(kinds: [Kind], floor: [Bool], limit: Int = 900) -> String {
        var out: [String] = []
        var size = 0
        var r = 0
        let n = min(kinds.count, floor.count)
        while r < n {
            var e = r
            while e + 1 < n && kinds[e + 1] == kinds[r] && floor[e + 1] == floor[r] { e += 1 }
            let i = Int(kinds[r].rawValue)
            let ch = floor[r] ? floorKindChars[i] : kindChars[i]
            let piece = "\(ch)\(e - r + 1)"
            if size + piece.count + 1 > limit {
                out.append("...")
                break
            }
            out.append(piece)
            size += piece.count + 1
            r = e + 1
        }
        return out.joined(separator: " ")
    }
}
