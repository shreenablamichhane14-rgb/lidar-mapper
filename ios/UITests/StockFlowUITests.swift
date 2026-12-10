import XCTest

/// Taps through Stock Count on the simulator with the demo stack (launch argument
/// `-stockDemo YES`: 14 sheets of 5 mm stand in for the camera) and photographs every screen.
/// Screenshots go into the test result, and as PNG files into SHOTS_DIR when it is set
/// (xcodebuild passes TEST_RUNNER_SHOTS_DIR on as SHOTS_DIR). The CI job then reads the files
/// the app saved with the Python tools.
///
/// Strings come from StockCopy (Core is compiled into this target), so a wording change does
/// not break the test.
final class StockFlowUITests: XCTestCase {
    private var app: XCUIApplication!
    private var shotIndex = 0
    private var prefix = "test"

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += ["-stockDemo", "YES"]
        app.launch()
    }

    // MARK: - Helpers

    private func shot(_ name: String) {
        shotIndex += 1
        let label = String(format: "%@-%02d-%@", prefix, shotIndex, name)
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = label
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = ProcessInfo.processInfo.environment["SHOTS_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try? screenshot.pngRepresentation.write(to: url.appendingPathComponent(label + ".png"))
        }
    }

    /// Waits for an element and taps it. When it never shows, photographs the screen and fails.
    private func tap(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 30,
                     file: StaticString = #filePath, line: UInt = #line) {
        guard element.waitForExistence(timeout: timeout) else {
            shot("MISSING-" + what.replacingOccurrences(of: " ", with: "-"))
            XCTFail("not found: \(what)", file: file, line: line)
            return
        }
        element.tap()
    }

    private func expect(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 30,
                        file: StaticString = #filePath, line: UInt = #line) {
        if !element.waitForExistence(timeout: timeout) {
            shot("MISSING-" + what.replacingOccurrences(of: " ", with: "-"))
            XCTFail("not shown: \(what)", file: file, line: line)
        }
    }

    private func button(_ title: String) -> XCUIElement { app.buttons[title].firstMatch }
    private func text(_ title: String) -> XCUIElement { app.staticTexts[title].firstMatch }
    private func textField(_ title: String) -> XCUIElement {
        app.textFields.matching(NSPredicate(format: "label == %@ OR placeholderValue == %@", title, title)).firstMatch
    }
    /// Any element whose label contains `part` (a Label, or a text inside a row).
    private func label(containing part: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch
    }

    /// Typing ends with the keyboard put away (the scroll view dismisses it on a drag), so the
    /// buttons under it can be tapped.
    private func type(_ text: String, into field: XCUIElement, _ what: String) {
        tap(field, what)
        field.typeText(text)
        app.swipeDown()
    }

    /// Any element with exactly this label or value, whatever its type (a menu picker is not
    /// always a plain button).
    private func element(_ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR value == %@", text, text)).firstMatch
    }

    /// Opens Stock Count from the Mapper home screen. Right after the simulator boots a tap can be
    /// lost (the first run once stayed on the home screen), so a lost tap is tried again.
    private func openStockCount(file: StaticString = #filePath, line: UInt = #line) {
        let bar = app.navigationBars[StockCopy.title]
        let home = text(StockCopy.homeButton)
        tap(home, "Stock Count on the home screen", timeout: 120, file: file, line: line)
        for _ in 0..<2 where !bar.waitForExistence(timeout: 20) {
            if home.exists && home.isHittable { home.tap() }
        }
        expect(bar, "Stock Count home", file: file, line: line)
    }

    /// The thickness menu on the first step: it shows the current choice ("Not sure").
    private func chooseThickness(_ t: Double, file: StaticString = #filePath, line: UInt = #line) {
        tap(element(StockCopy.notSure), "thickness menu", file: file, line: line)
        tap(element(StockCopy.mm(t)), "thickness \(StockCopy.mm(t)) in the menu", file: file, line: line)
        expect(element(StockCopy.mm(t)), "thickness \(StockCopy.mm(t)) chosen", file: file, line: line)
    }

    // MARK: - Tests

    /// The full Test a Stack flow: own count 15 typed first, the demo photo (14 sheets), no sweep
    /// on the simulator, the on-screen check (an answer taken back), a second own count of 14
    /// after the disagreement, the thickness question (6 mm chosen, 5 mm measured), save, the
    /// saved tests list and detail, the stocktake line it added.
    func testTestAStack() throws {
        prefix = "stack"
        shot("home")
        openStockCount()
        shot("stock-home")

        tap(text(StockCopy.testStack), "Test a Stack")
        expect(text(StockCopy.stepStack), "step 1")
        tap(button(StockCopy.materialName(.glass)), "Glass")
        chooseThickness(6)
        shot("step1-stack")
        tap(button(StockCopy.next), "Next on step 1")

        // Step 2: own count first.
        expect(text(StockCopy.stepHand), "step 2")
        type("15", into: app.textFields.firstMatch, "own count field")
        shot("step2-own-count")
        tap(button(StockCopy.next), "Next on step 2")

        // Step 3: the demo stack stands in for the photo.
        expect(text(StockCopy.stepPhoto), "step 3")
        shot("step3-photo-before")
        tap(button(StockCopy.demoStack), "the demo stack")
        expect(label(containing: StockCopy.photoDone), "photo done", timeout: 30)
        shot("step3-photo-done")
        tap(button(StockCopy.next), "Next on step 3")

        // Step 4: no LiDAR on the simulator.
        expect(text(StockCopy.stepSweep), "step 4")
        shot("step4-sweep")
        tap(button(StockCopy.next), "Next on step 4")

        // Step 5: the check.
        expect(text(StockCopy.stepCheck), "step 5")
        shot("step5-check-intro")
        tap(button(StockCopy.startCheck), "Start the Check")
        let checkBar = app.navigationBars[StockCopy.checkTitle]
        expect(checkBar, "check screen")
        shot("check-top")
        tap(button(StockCopy.checkCorrect), "top is correct")
        expect(text(StockCopy.checkBottom), "bottom step")
        tap(button(StockCopy.addBelowLast), "one more below")
        shot("check-bottom-one-added")
        tap(checkBar.buttons[StockCopy.back], "Back")
        shot("check-bottom-taken-back")
        tap(button(StockCopy.checkCorrect), "bottom is correct")
        var groups = 0
        while groups < 10, button(StockCopy.groupCorrect).waitForExistence(timeout: 4) {
            if groups == 0 { shot("check-group-1") }
            button(StockCopy.groupCorrect).tap()
            groups += 1
        }
        XCTAssertGreaterThanOrEqual(groups, 1, "no group step")
        shot("check-done")
        tap(button(StockCopy.useCheck), "Use This Count")
        expect(label(containing: StockCopy.checkResult(14, complete: true)), "checked 14")
        shot("step5-checked")
        tap(button(StockCopy.next), "Next on step 5")

        // Step 6: 15 by hand, 14 checked: count again.
        expect(text(StockCopy.stepFinal), "step 6")
        shot("step6-disagree")
        type("14", into: textField(StockCopy.recountField), "second count field")
        tap(button(StockCopy.next), "Next after the second count")
        expect(label(containing: StockCopy.confirmed(14)), "confirmed 14")
        // 6 mm chosen, 5 mm measured: the thickness question.
        tap(button(StockCopy.thicknessIsRight(5)), "5 mm is right")
        shot("step6-confirmed")
        tap(button(StockCopy.saveTest), "Save Test")
        expect(label(containing: StockCopy.savedTitle), "saved", timeout: 30)
        shot("saved")
        tap(button(StockCopy.done), "Done")

        // Saved tests, one test, the stocktake line.
        expect(app.navigationBars[StockCopy.title], "back on Stock Count home")
        tap(text(StockCopy.savedTests), "Saved Tests")
        expect(app.navigationBars[StockCopy.savedTests], "saved tests list")
        // Titled with the thickness settled on at the end (5 mm), not the one chosen first (6 mm).
        expect(label(containing: StockCopy.itemTitle(material: StockCopy.materialName(.glass), thickness: StockCopy.mm(5), size: "")),
               "saved test titled Glass 5 mm")
        shot("saved-tests")
        tap(app.cells.element(boundBy: 0), "the saved test")
        expect(label(containing: StockCopy.statusName(.confirmed)), "status confirmed")
        shot("saved-test-detail")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()
        expect(app.navigationBars[StockCopy.title], "Stock Count home again")
        shot("stock-home-after")
    }

    /// The review screen of a sweep whose LiDAR saw more face than the camera counted: the end
    /// warning, then the sheet-by-sheet check opened from there.
    func testReviewAndCheck() throws {
        prefix = "review"
        openStockCount()
        tap(button(StockCopy.demoReview), "Demo Review")
        expect(button(StockCopy.checkSheetBySheet), "review screen", timeout: 30)
        shot("review")
        // The demo sweep has LiDAR face rows above the stack and no thickness given: the counter
        // must still find 14 sheets of 5 mm (it once counted 4 of 17.5 mm here). The line under
        // the count says which thickness was used: Auto, with what it measured.
        expect(text(StockCopy.countedAuto(measured: 5)), "thickness Auto, measured 5.0 mm")
        expect(text("14"), "14 sheets")
        tap(button(StockCopy.checkSheetBySheet), "Check Sheet by Sheet")
        let checkBar = app.navigationBars[StockCopy.checkTitle]
        expect(checkBar, "check screen")
        shot("review-check-top")
        tap(button(StockCopy.checkCorrect), "top is correct")
        tap(button(StockCopy.checkCorrect), "bottom is correct")
        var groups = 0
        while groups < 10, button(StockCopy.groupCorrect).waitForExistence(timeout: 4) {
            button(StockCopy.groupCorrect).tap()
            groups += 1
        }
        tap(button(StockCopy.useCheck), "Use This Count")
        expect(button(StockCopy.checkSheetBySheet), "review screen after the check")
        shot("review-after-check")
        // Every mark was confirmed: still 14, and not marked as changed by hand.
        expect(text("14"), "still 14 sheets")
        XCTAssertFalse(label(containing: StockCopy.adjusted).exists, "a check that changed nothing was shown as adjusted")
        tap(button(StockCopy.retake), "close the review")
    }

    /// The Diagnostics screen runs every self-test inside the app itself.
    func testSelfTests() throws {
        prefix = "diagnostics"
        let diagnostics = app.buttons["Diagnostics"].firstMatch
        if !diagnostics.waitForExistence(timeout: 20) { app.swipeUp() }
        tap(diagnostics, "Diagnostics")
        expect(text("\(StockCopy.selfTestName) self-test passed"), "stock self-test passed", timeout: 180)
        shot("diagnostics")
    }
}
