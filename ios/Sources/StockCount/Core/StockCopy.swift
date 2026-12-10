import Foundation

/// Every user-facing string of the stock counter. `Copy.Stock` points here, so views follow the
/// app rule (text comes from Copy) while the counting core still compiles on its own in CI.
/// Plain words for a shop floor: say what to do, not how the maths works.
enum StockCopy {
    // MARK: Counter reasons (shown under the count)
    static let tooShort = "The stack is too short in this picture."
    static let noEdges = "No repeating sheet edges found. Point at the side of the stack where the sheet edges show."
    static let tooFaint = "The sheet edges were too faint to count."
    static let uneven = "The sheets are not evenly spaced. Mixed thicknesses or a messy stack?"
    static let plywoodLayers = "Plywood layers can look like sheets. Choose the thickness to be sure."
    static let noDepth = "No usable LiDAR depth here, so the thickness is a guess. The count does not need it."
    static let depthIgnored = "The LiDAR could not see the stack face clearly (glass or mirror), so the ends were found from the picture alone. Check the top and bottom."

    static func tooFewPixels(_ px: Double) -> String {
        "Each sheet is only \(String(format: "%.1f", px)) pixels thick in this picture. Move closer or use the close-up sweep."
    }

    static func nearMiss(_ n: Int) -> String {
        "\(n) \(n == 1 ? "slot" : "slots") next to the counted sheets looked almost like sheets. Check both ends."
    }

    static func bundles(_ counts: [Int], total: Int) -> String {
        "Bundles: " + counts.map(String.init).joined(separator: " + ") + " = \(total)."
    }

    static func filled(_ n: Int) -> String {
        "\(n) \(n == 1 ? "sheet was" : "sheets were") hard to see and counted from the neighbours. Check them."
    }

    static func notKnown(measured: Double, known: Double) -> String {
        "Measured \(String(format: "%.1f", measured)) mm per sheet, not \(mm(known)). Check the thickness."
    }

    static func unusual(_ measured: Double) -> String {
        "Measured \(String(format: "%.1f", measured)) mm per sheet, which is not one of the usual thicknesses."
    }

    static func alternative(_ t: Double, _ n: Int) -> String {
        "Could also be \(String(format: "%.1f", t)) mm sheets (\(n)). Pick the thickness if you know it."
    }

    /// "18 mm", "3.5 mm".
    static func mm(_ value: Double) -> String {
        value == value.rounded() ? "\(Int(value)) mm" : String(format: "%.1f mm", value)
    }

    // MARK: Home
    static let title = "Stock Count"
    static let homeButton = "Count Sheet Stock"
    static let homeButtonDetail = "Plywood, glass and mirror stacks"
    static let photoMode = "Photo Count"
    static let photoModeDetail = "Stand about 1 m from the stack and take one photo of its edges."
    static let sweepMode = "Close-Up Sweep"
    static let sweepModeDetail = "Hold the phone 25 to 40 cm from the edges and move slowly from top to bottom."
    static let manualMode = "Type a Count"
    static let currentStocktake = "This Stocktake"
    static let pastStocktakes = "Earlier Stocktakes"
    static let newStocktake = "Start New Stocktake"
    static let noItems = "Nothing counted yet. Count a stack and save it here."
    static let settings = "Stock Settings"
    static let export = "Export"
    static let exportCSV = "Spreadsheet (CSV)"
    static let shareSummary = "Share Summary"
    static let totals = "Totals"
    static let delete = "Delete"
    static let noLiDAR = "This iPhone has no LiDAR scanner. Photo Count still counts, but the thickness is a guess."

    static func stocktakeName(_ date: String) -> String { "Stocktake \(date)" }

    // MARK: Capture
    static let material = "Material"
    static let thickness = "Thickness"
    static let auto = "Auto"
    static let shoot = "Count"
    static let analysing = "Counting..."
    static let torch = "Light"
    static let guideHint = "Fit the edges of the stack inside the box. Sheets can run across or up and down."
    static let cameraOff = "Camera access is off. Turn it on in Settings > Mapper."
    static let cameraFailed = "The camera could not be started."
    static let photoFailed = "The photo could not be taken. Try again."
    static let resizeHint = "Drag the box corners to fit the stack."

    static func distance(_ metres: Double) -> String { String(format: "%.2f m", metres) }

    static let tooClose = "Too close for a photo count. Step back, or use the close-up sweep."
    static let tooFar = "Too far. Move closer so the stack fills the box."
    static let goodDistance = "Good distance"
    static func closerForThin(thicknessMM: Double, limit: Double) -> String {
        "Move closer: \(mm(thicknessMM)) sheets need \(String(format: "%.1f", limit)) m or less."
    }

    /// What the next count will use, shown above the shutter and above the sweep's Start button:
    /// "Plywood, 8 mm", or "Plywood, Auto" when no thickness is chosen.
    static func countingAs(_ m: StockMaterial, thickness: Double?) -> String {
        "\(materialName(m)), \(thickness.map { mm($0) } ?? auto)"
    }

    // MARK: Sweep
    static let sweepStart = "Start Sweep"
    static let sweepFinish = "Finish"
    static let sweepRestart = "Start Again"
    static let sweepAim = "Hold the phone 25 to 40 cm from the sheet edges, edges level across the screen."
    static let sweepLocking = "Finding the stack face..."
    static let sweepGo = "Move slowly along the stack. Keep the edges inside the band."
    static let sweepSlowDown = "Slow down"
    static let sweepTooFar = "Move closer to the edges"
    static let sweepTooClose = "Move back a little"
    static let sweepLost = "Lost the stack face. Go back a little and hold steady."
    static let sweepFloor = "Reached the floor. Hold still."
    static let sweepEnd = "Reached the end of the stack. Hold still."
    static let sweepTracking = "Hold still for a second so tracking can start."
    static let sweepNoDepth = "This iPhone has no LiDAR scanner, so the close-up sweep is not available."

    static func sweepProgress(_ mm: Double, sheets: Int) -> String {
        "\(Int(mm.rounded())) mm covered, about \(sheets) sheets so far"
    }

    /// Shown while the stack face is too far away for the sweep to start, with the distance now.
    static func sweepMoveCloser(_ metres: Double) -> String {
        guard metres.isFinite, metres < 10 else { return sweepTooFar }
        return "Move closer: \(Int((metres * 100).rounded())) cm now. 25 to 40 cm is best."
    }

    // MARK: Review
    static let reviewTitle = "Check the Count"
    static let sheets = "sheets"
    static let sheet = "sheet"
    static let tapHint = "Tap a slot to add or remove a sheet. Green is counted."
    static let confidenceHigh = "High confidence"
    static let confidenceMedium = "Check the ends"
    static let confidenceLow = "Low confidence: check it"
    static let confidenceNone = "Could not count"
    static let recount = "Recount with This Thickness"
    static let measured = "Measured"
    static let sizeLabel = "Sheet size"
    static let customSize = "Custom size"
    static let note = "Note (brand, grade, place)"
    static let save = "Save to Stocktake"
    /// The same action in the review screen's top bar, short so the title is not cut off.
    static let saveShort = "Save"
    static let retake = "Retake"
    static let plusOne = "+1"
    static let minusOne = "-1"
    static let photo = "Photo"
    static let face = "Straightened edges"
    static let zoom = "Zoom"
    static let adjusted = "Adjusted by hand"

    static func count(_ n: Int) -> String { "\(n) \(n == 1 ? sheet : sheets)" }
    static func measuredThickness(_ value: Double) -> String { "Measured \(String(format: "%.1f", value)) mm per sheet" }
    static func stackHeight(_ value: Double) -> String { "Stack height \(Int(value.rounded())) mm" }

    /// Which thickness the count used, under the count: a chosen one, or Auto with what it measured.
    static func countedAs(_ thickness: Double) -> String { "Counted as \(mm(thickness)) sheets" }

    static func countedAuto(measured: Double) -> String {
        measured > 0 ? "Thickness: Auto, measured \(String(format: "%.1f", measured)) mm" : "Thickness: Auto"
    }

    // MARK: Items and totals
    static let pieces = "pcs"
    static let squareFeet = "sq ft"
    static let method = "Method"
    static let counted = "Counted"

    static func itemTitle(material: String, thickness: String, size: String) -> String {
        [material, thickness, size].filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func totalLine(pieces: Int, sqft: Double) -> String {
        "\(pieces) pcs, \(String(format: "%.1f", sqft)) sq ft"
    }

    // MARK: Lists and editing
    static let renameStocktake = "Rename Stocktake"
    static let stocktakeNameField = "Name"
    static let rename = "Rename"
    static let cancel = "Cancel"
    static let unknownThickness = "Not set"
    static let noSize = "No size"
    static let evidence = "Saved pictures"
    static let zoomFit = "Whole stack"
    static let zoomMedium = "Closer"
    static let zoomClose = "Sheet by sheet"

    // MARK: Settings
    static let catalogTitle = "Thicknesses"
    static let thicknessField = "Thickness in mm"
    static let widthField = "Width ft"
    static let lengthField = "Length ft"
    static let catalogFooter = "The thicknesses your shop stocks. Counting snaps to the nearest one."
    static let sizesTitle = "Sheet Sizes"
    static let sizesFooter = "Width x length in feet, like 8 x 4. Square feet are worked out from these."
    static let addThickness = "Add Thickness"
    static let addSize = "Add Size"
    static let resetDefaults = "Reset to Defaults"

    static func materialName(_ m: StockMaterial) -> String {
        switch m {
        case .plywood: return "Plywood"
        case .glass: return "Glass"
        case .mirror: return "Mirror"
        case .other: return "Other sheets"
        }
    }

    static func methodName(_ raw: String) -> String {
        switch raw {
        case "photo": return "Photo count"
        case "sweep": return "Close-up sweep"
        default: return "Typed in"
        }
    }

    // MARK: Test stacks (home)
    static let testsSection = "Test Stacks"
    static let testsFooter = "Count a few real stacks carefully. They show how well the counter works on your own stock and help tune it. Best: each material once, in two or three thicknesses."
    static let testStack = "Test a Stack"
    static let testStackDetail = "Your own count, a photo, a sweep, then a quick check. About 5 minutes."
    static let savedTests = "Saved Tests"
    static let sendTests = "Send All Tests"
    static let sendTest = "Send This Test"
    static let preparing = "Preparing the file..."
    static let noTests = "No tests yet."
    static let deleteTest = "Delete Test"

    static func testsCount(_ n: Int, megabytes: Double) -> String {
        let size = megabytes < 0.1 ? "under 0.1 MB"
            : String(format: megabytes < 10 ? "%.1f MB" : "%.0f MB", megabytes)
        return "\(n) \(n == 1 ? "test" : "tests"), \(size)"
    }

    // MARK: Test a Stack (steps)
    static func stepOf(_ i: Int, _ n: Int) -> String { "Step \(i) of \(n)" }
    static let stepStack = "What is in the stack?"
    static let stepHand = "Your own count"
    static let stepPhoto = "Photo from 1 m"
    static let stepSweep = "Close-up sweep"
    static let stepCheck = "Check the marks"
    static let stepFinal = "Final count"
    static let next = "Next"
    static let skip = "Skip"
    static let notSure = "Not sure"
    static let stackIntro = "Choose what is in this stack. If you do not know the thickness, choose Not sure."
    static let handIntro = "Count the sheets yourself now, before the app counts. If the number is on the bill or in the stock book, you can use that."
    static let handField = "Number of sheets"
    static let handSourceHand = "Counted by hand"
    static let handSourceBill = "From the bill"
    static let skipHand = "Skip, I have no count"
    static let handTip = "Your count and the app's count are checked against each other, so a slip by either one is caught."
    static let photoIntro = "Stand about 1 m from the stack. Fit the sheet edges in the box, with both ends of the stack inside, and take one photo."
    static let takePhoto = "Take the Photo"
    static let retakePhoto = "Take It Again"
    static let photoDone = "Photo saved."
    static let sweepIntro = "Hold the phone 25 to 40 cm from the sheet edges. Start above the top sheet, move slowly down past the bottom one, then hold still. It stops by itself."
    static let startSweep = "Start the Sweep"
    static let redoSweep = "Sweep Again"
    static let sweepDone = "Sweep saved."
    static let notDoneYet = "Not done yet."
    static let checkIntro = "Compare the green marks with the real stack: first the top and the bottom, then ten sheets at a time. Fix any mark that is wrong."
    static let startCheck = "Start the Check"
    static let checkAgain = "Check Again"
    static let checkNothing = "The app found no sheets here, so there is nothing to check. Your own count will be used."
    static let checkNoReading = "Take the photo or the sweep first."

    static func checkResult(_ n: Int, complete: Bool) -> String {
        complete ? "Checked: \(n) sheets." : "Checked part of the stack: \(n) sheets so far."
    }

    static func sampleSetupLine(_ s: StockSampleSetup) -> String {
        "\(materialName(s.material)), \(s.thicknessMM.map { mm($0) } ?? notSure.lowercased())"
    }

    // MARK: Test a Stack (final count)
    static let yourCount = "Your count"
    static let yourCount2 = "Your second count"
    static let checkedOnScreen = "Checked on screen"
    static let photoReading = "Photo count"
    static let sweepReading = "Sweep count"
    static let addOwnCount = "Add your own count (optional)"
    static let recountField = "Second count"
    static let whichIsRight = "Which number is right?"
    static let notSureCount = "Not sure"
    static let addToStocktake = "Also add to this stocktake"
    static let saveTest = "Save Test"
    static let discardTitle = "Discard this test?"
    static let discard = "Discard"
    static let keepGoing = "Keep Going"
    static let savedTitle = "Test saved"
    static let testAnother = "Test Another Stack"
    static let done = "Done"
    static let saveFailed = "The test could not be saved."

    static func heightReading(_ n: Double) -> String { "LiDAR height: about \(Int(n.rounded())) sheets" }
    static func confirmed(_ n: Int) -> String { "\(n) sheets, confirmed" }
    static func finalChosen(_ n: Int) -> String { "Final count: \(n) sheets" }

    static func disagree(hand: Int, checked: Int) -> String {
        "Your count (\(hand)) and the check (\(checked)) are different. Count the stack once more, slowly, and type the number."
    }

    static func heightWarning(_ n: Double) -> String {
        "The LiDAR height of the stack fits about \(Int(n.rounded())) sheets. Look at both ends once more."
    }

    static func thicknessQuestion(measured: Double, chosen: Double) -> String {
        "The sheets measure about \(String(format: "%.1f", measured)) mm each, but \(mm(chosen)) was chosen. Which is right?"
    }

    static func thicknessIsRight(_ t: Double) -> String { "\(mm(t)) is right" }

    static func savedDetail(_ n: Int) -> String {
        "\(n) \(n == 1 ? "test" : "tests") saved. A new material or thickness helps most."
    }

    static func statusName(_ s: StockSampleStatus) -> String {
        switch s {
        case .confirmed: return "Confirmed"
        case .handTwice: return "Your counts differ from the check"
        case .checked: return "Checked on screen"
        case .disputed: return "Counts disagree"
        case .unchecked: return "Not checked"
        }
    }

    // MARK: The on-screen check
    static let checkTitle = "Check the Marks"
    static let checkTop = "Top of the stack"
    static let checkBottom = "Bottom of the stack"
    static let checkCorrect = "Yes, Correct"
    static let addOnTop = "Another Sheet on Top"
    static let addBelowLast = "Another Sheet Below"
    static let notASheet = "This Mark Is Not a Sheet"
    static let groupHint = "Count the green marks against the real sheets. Tap a mark to remove it, or a red box to add a sheet there."
    static let groupCorrect = "All Correct"
    static let plusHidden = "+1 Missing"
    static let minusExtra = "-1 Extra"
    static let back = "Back"
    static let stopCheck = "Stop Here"
    static let useCheck = "Use This Count"

    static func checkTopQuestion(_ n: Int) -> String { "Look at the real stack. Is mark \(n) the top sheet?" }
    static func checkBottomQuestion(_ n: Int) -> String { "Look at the real stack. Is mark \(n) the bottom sheet?" }
    static func groupTitle(_ a: Int, _ b: Int) -> String { "Sheets \(a) to \(b)" }
    static func groupProgress(_ i: Int, _ n: Int) -> String { "Group \(i) of \(n)" }
    static func runningCount(_ n: Int) -> String { "Count now: \(n)" }
    static func outsideAbove(_ n: Int) -> String { "+\(n) above the picture" }
    static func outsideBelow(_ n: Int) -> String { "+\(n) below the picture" }
    static func groupFixes(_ n: Int) -> String { "\(n > 0 ? "+" : "")\(n) fixed in groups" }
    static func checkFinished(_ n: Int) -> String { "Check finished: \(n) sheets" }

    // MARK: Review (extra checks)
    static let checkSheetBySheet = "Check Sheet by Sheet"

    static func moreAbove(_ n: Double) -> String {
        "The LiDAR sees about \(Int(n.rounded(.up))) more \(n > 1 ? "sheets" : "sheet") of stack above the counted ones. Check the top."
    }

    static func moreBelow(_ n: Double) -> String {
        "The LiDAR sees about \(Int(n.rounded(.up))) more \(n > 1 ? "sheets" : "sheet") of stack below the counted ones. Check the bottom."
    }

    // MARK: Self-test
    static let selfTestName = "Stock count"

    // MARK: Simulator test runs (launch argument -stockDemo YES only)
    static let demoStack = "Use the Demo Stack"
    static let demoReview = "Demo Review"
}
