import XCTest

/// Walks every screen with the replay source. No camera or sensor is used.
final class ReplayUITests: XCTestCase {
    @MainActor private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-replay", "-resetState"]
        app.launch()
        return app
    }

    @MainActor private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// Section headers are shown in capitals, so labels are matched without case.
    @MainActor private func text(_ app: XCUIApplication, _ label: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", label)).firstMatch
    }

    /// Lists build their rows lazily, so an element further down is found by scrolling to it.
    @MainActor private func reach(_ app: XCUIApplication, _ element: XCUIElement, _ name: String,
                                  file: StaticString = #filePath, line: UInt = #line) {
        if element.waitForExistence(timeout: 8) { return }
        for _ in 0..<5 {
            app.swipeUp()
            if element.waitForExistence(timeout: 1) { return }
        }
        for _ in 0..<8 {
            app.swipeDown()
            if element.waitForExistence(timeout: 1) { return }
        }
        XCTFail("\(name) is not on screen", file: file, line: line)
    }

    @MainActor private func see(_ app: XCUIApplication, id: String, file: StaticString = #filePath, line: UInt = #line) {
        reach(app, element(app, id), id, file: file, line: line)
    }

    @MainActor private func see(_ app: XCUIApplication, text label: String, file: StaticString = #filePath, line: UInt = #line) {
        reach(app, text(app, label), label, file: file, line: line)
    }

    @MainActor private func tap(_ app: XCUIApplication, id: String, file: StaticString = #filePath, line: UInt = #line) {
        see(app, id: id, file: file, line: line)
        let target = element(app, id)
        for _ in 0..<4 where !target.isHittable { app.swipeUp() }
        target.tap()
    }

    @MainActor func testReplaySourceShowsTheFixtureInEveryScreen() {
        continueAfterFailure = false
        let app = launch()

        // First run: what is recorded, the privacy note and the capability list.
        see(app, text: "What it records")
        see(app, text: "Privacy")
        see(app, id: "capability-LiDAR")
        tap(app, id: "continue")

        // Setup.
        see(app, id: "bracket-count")
        see(app, id: "preview")
        see(app, id: "lock-state")
        see(app, id: "steady")
        see(app, id: "source-status")

        // Shoot: the fixture's lamps, a shot, and saving.
        app.tabBars.buttons["Shoot"].tap()
        see(app, id: "clipped-fraction")
        see(app, id: "lamp-Warm lamp")
        see(app, id: "lamp-Cool lamp")
        tap(app, id: "shoot")
        see(app, id: "shot-01")

        // Room: the replayed mesh by surface class, and the lamps.
        app.tabBars.buttons["Room"].tap()
        tap(app, id: "scan-room")
        see(app, id: "plan")
        see(app, id: "surface-wall")
        see(app, id: "surface-table")
        see(app, id: "room-lamp-Warm lamp")

        // Review: the merged shot, its exposure slider and its pose.
        app.tabBars.buttons["Review"].tap()
        see(app, id: "review-image")
        see(app, id: "exposure")
        let slider = app.sliders["exposure"]
        let preview = element(app, "review-image")
        // The image announces the exposure of the completed render. Wait for
        // that value, not the immediately updated slider label.
        for (position, sign) in [(0.18, "-"), (0.82, "+")] {
            slider.adjust(toNormalizedSliderPosition: CGFloat(position))
            let expected = NSPredicate(format: "value BEGINSWITH %@", "Exposure " + sign)
            let updated = XCTNSPredicateExpectation(predicate: expected, object: preview)
            XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 8), .completed)
        }
        see(app, id: "review-pose")
        see(app, id: "gray-card")

        // Save from Shoot, then Library, Macs and Settings.
        app.tabBars.buttons["Shoot"].tap()
        tap(app, id: "save-capture")
        app.tabBars.buttons["Library"].tap()
        see(app, id: "capture-row")
        // Open a saved bundle through its row, not the Review tab for the draft.
        let review = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ OR (identifier == %@ AND label == %@)", "review-", "capture-row", "Review"
        )).firstMatch
        XCTAssertTrue(review.waitForExistence(timeout: 8))
        review.tap()
        see(app, id: "review-image")
        XCTAssertTrue(app.buttons["Back to the Capture in Progress"].waitForExistence(timeout: 8))
        app.tabBars.buttons["Library"].tap()
        tap(app, id: "macs")
        see(app, id: "no-macs")
        see(app, id: "scan-pairing-code")
        app.navigationBars.buttons.firstMatch.tap()
        tap(app, id: "settings")
        see(app, id: "storage-used")
        see(app, id: "delete-all")
    }
}
