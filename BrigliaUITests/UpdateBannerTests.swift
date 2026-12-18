import XCTest

final class UpdateBannerTests: XCTestCase {
    private let app = XCUIApplication()
    private var banner: XCUIElement { app.buttons["chat.update.banner"] }
    private var action: XCUIElement { app.buttons["chat.update.action"] }
    private var close: XCUIElement { app.buttons["chat.update.close"] }
    private var headline: XCUIElement { app.staticTexts["status.update.headline"] }
    private var probe: XCUIElement { app.descendants(matching: .any)["chat.scrollProbe"] }

    private func launch(_ state: String, screen: String = "chat", italian: Bool = false, extra: [String] = []) {
        continueAfterFailure = false
        app.launchArguments = ["-link", "demo", "-screen", screen, "-state", "idle", "-demoUpdate", state,
                               "-AppleLanguages", italian ? "(it)" : "(en)", "-AppleLocale", italian ? "it_IT" : "en_US"] + extra
        app.launch()
        let ready = screen == "status" ? app.navigationBars["Status"] : app.buttons["chat.title"]
        XCTAssertTrue(ready.waitForExistence(timeout: 10))
    }

    private func wait(_ element: XCUIElement, label: String, timeout: TimeInterval = 10) {
        let expected = NSPredicate(format: "exists == true AND label == %@", label)
        let match = XCTNSPredicateExpectation(predicate: expected, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [match], timeout: timeout), .completed, "Expected \(label)")
    }

    func testManagedOfferAndConfirmedUpdate() {
        launch("offer-managed")
        wait(banner, label: "A new version of Briglia is ready.")
        XCTAssertEqual(action.label, "Update Briglia")
        XCTAssertTrue(close.exists)
        action.tap()
        let alert = app.alerts["Update Briglia?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 4))
        XCTAssertTrue(alert.staticTexts["Updates Briglia and Briglia for Mac on your computer."].exists)
        alert.buttons["Update"].tap()
        wait(banner, label: "Will finish when Bree is free.")
        XCTAssertFalse(close.exists)
        wait(banner, label: "Updating Briglia…")
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: action)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 7), .completed)
        XCTAssertFalse(close.exists)
        wait(banner, label: "Briglia was updated.")
        close.tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: banner)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 4), .completed)
    }

    func testCancelNamesTheDisplayedIntent() {
        launch("waiting")
        wait(action, label: "Cancel")
        action.tap()
        let alert = app.alerts["Cancel the update?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 4))
        alert.buttons["Keep"].tap()
        wait(banner, label: "Will finish when Bree is free.")
        action.tap()
        alert.buttons["Cancel update"].tap()
        wait(banner, label: "The update was cancelled.")
        XCTAssertTrue(close.exists)
    }

    func testInstallingAndStatusShareTheHeadlineAndCannotCancel() {
        launch("installing")
        wait(banner, label: "Updating Briglia…")
        XCTAssertFalse(action.exists)
        XCTAssertFalse(close.exists)
        let text = banner.label
        banner.tap()
        wait(headline, label: text)
        XCTAssertTrue(app.staticTexts["Installing. This can't be cancelled now."].exists)
        XCTAssertFalse(app.buttons["status.update.action"].exists)
    }

    func testItalianStatusConfirmation() {
        launch("offer-managed", italian: true)
        wait(banner, label: "È pronta una nuova versione di Briglia.")
        XCTAssertEqual(action.label, "Aggiorna Briglia")
        let text = banner.label
        banner.tap()
        wait(headline, label: text)
        let install = app.buttons["status.update.action"]
        if !install.isHittable { app.swipeUp() }
        install.tap()
        let alert = app.alerts["Aggiornare Briglia?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Aggiorna Briglia e Briglia per Mac sul computer."].exists)
        alert.buttons["Non ora"].tap()
        XCTAssertEqual(headline.label, text)
    }

    func testOtherAssistantAndNoBlock() {
        launch("other")
        XCTAssertFalse(banner.exists)
        app.terminate()
        launch("other", screen: "status")
        wait(headline, label: "Updates are installed from your default assistant.")
        XCTAssertFalse(app.buttons["status.update.action"].exists)
        XCTAssertFalse(app.buttons["status.update.check"].exists)
        app.terminate()
        launch("absent", screen: "status")
        XCTAssertFalse(banner.exists)
        wait(app.staticTexts["status.update.line"], label: "Version 0.2.85 is ready to install.")
        XCTAssertTrue(app.buttons["Look for an update"].exists)
        XCTAssertTrue(app.buttons["status.update.install"].exists)
        XCTAssertFalse(headline.exists)
    }

    func testChecksOffStillOffersAnExplicitCheck() {
        launch("checks-off", screen: "status")
        wait(headline, label: "Update checks are off.")
        let check = app.buttons["status.update.check"]
        if !check.isHittable { app.swipeUp() }
        check.tap()
        wait(headline, label: "A new version of Briglia is ready.")
    }

    func testBannerAppearsAndClosesWhilePinned() throws { try checkScroll(pinned: true) }
    func testBannerAppearsAndClosesWhileReading() throws { try checkScroll(pinned: false) }

    func testBannerAppearsAndDisappearsDuringDrags() throws {
        guard #available(iOS 18.0, *) else { throw XCTSkip("Scroll phases require iOS 18") }
        launch("scroll", extra: ["-demoLongHistory", "14", "-demoNumberedRows", "YES", "-scrollTo", "95"])
        XCTAssertTrue(app.staticTexts["History row 99"].waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertFalse(banner.exists)
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: 0.75))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: 0.32))
        for visible in [true, false] {
            let before = scrollFields(probe.label)
            let y = try XCTUnwrap(before["y"].flatMap(Double.init))
            let changes = try XCTUnwrap(before["movingHeaders"].flatMap(Int.init))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.35)
            let after = scrollFields(probe.label)
            XCTAssertEqual(banner.exists, visible)
            XCTAssertGreaterThan(try XCTUnwrap(after["movingHeaders"].flatMap(Int.init)), changes)
            XCTAssertEqual(after["headerRestores"], before["headerRestores"])
            XCTAssertGreaterThan(try XCTUnwrap(after["y"].flatMap(Double.init)), y + 100)
            XCTAssertEqual(after["atBottom"], "false")
        }
    }

    private func checkScroll(pinned: Bool) throws {
        var extra = ["-demoLongHistory", "14", "-demoNumberedRows", "YES", "-demoUpdateAfter", "6"]
        if !pinned { extra += ["-scrollTo", "95"] }
        launch("offer-managed", extra: extra)
        let row = app.staticTexts[pinned ? "History row 134" : "History row 99"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertFalse(banner.exists)
        let y = row.frame.minY
        XCTAssertTrue(row.isHittable)
        func verify() throws {
            Thread.sleep(forTimeInterval: 0.65)
            let fields = scrollFields(probe.label)
            XCTAssertEqual(fields["atBottom"], pinned ? "true" : "false")
            XCTAssertEqual(app.buttons["Jump to latest"].exists, !pinned)
            XCTAssertEqual(row.frame.minY, y, accuracy: 2)
            if pinned {
                let offset = try XCTUnwrap(fields["y"].flatMap(Double.init))
                let end = try XCTUnwrap(fields["maxY"].flatMap(Double.init))
                XCTAssertEqual(offset, end, accuracy: 2)
            }
        }
        try verify()
        XCTAssertTrue(banner.waitForExistence(timeout: 10))
        try verify()
        close.tap()
        try verify()
    }
}
