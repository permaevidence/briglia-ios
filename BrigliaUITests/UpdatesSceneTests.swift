import XCTest

/// Opt in with BRIGLIA_LAB_SCENES=updates. Only the simulator drives S8.
/// The lab answers after independently observing each transition on disk.
final class UpdatesSceneTests: XCTestCase {
    private let app = XCUIApplication()
    private var steps: URL!
    private var step = 0
    private var managed = false
    private let offer = "A new version of Briglia is ready."
    private let waiting = "The update will finish when Bree is free."
    private let failure = "Couldn't update Briglia. Your current version keeps working."
    private var banner: XCUIElement { app.buttons["chat.update.banner"] }
    private var action: XCUIElement { app.buttons["chat.update.action"] }
    private var headline: XCUIElement { app.staticTexts["status.update.headline"] }

    private func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func wait(_ item: XCUIElement, _ label: String, timeout: TimeInterval = 35) {
        let condition = NSPredicate(format: "exists == true AND label == %@", label)
        let match = XCTNSPredicateExpectation(predicate: condition, object: item)
        XCTAssertEqual(XCTWaiter.wait(for: [match], timeout: timeout), .completed, "Expected \(label)")
    }

    private func tap(_ item: XCUIElement) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { object, _ in
            guard let element = object as? XCUIElement else { return false }
            return element.exists && element.isHittable && element.isEnabled
        }, object: item)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed)
        item.tap()
    }

    private func reveal(_ item: XCUIElement) {
        XCTAssertTrue(item.waitForExistence(timeout: 20))
        for _ in 0..<4 {
            if item.isHittable { return }
            app.swipeUp()
        }
        XCTAssertTrue(item.isHittable)
    }

    private func computer(_ word: String, timeout: TimeInterval = 45) throws -> String {
        step += 1
        let request = steps.appendingPathComponent("\(step).request")
        let answer = steps.appendingPathComponent("\(step).answer")
        try Data(word.utf8).write(to: request, options: .atomic)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let data = try? Data(contentsOf: answer) {
                let text = String(decoding: data, as: UTF8.self)
                try FileManager.default.removeItem(at: answer)
                XCTAssertTrue(word == "pair" ? text.hasPrefix("briglia://pair?") : text == "OK", word)
                print("SCENE updates \(step) \(word)")
                return text
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
        XCTFail("No answer for \(word)")
        return ""
    }

    private func checkpoint(_ word: String) throws { _ = try computer(word) }

    private func send(_ line: String) {
        let composer = element("composer.text")
        tap(composer)
        composer.typeText(line)
        tap(app.buttons["Send"])
        XCTAssertTrue(app.staticTexts[line].waitForExistence(timeout: 20))
    }

    private func cleanChat() {
        // Check the visible messages separately from the allowed header.
        // The driver also matches every stored row, including offscreen rows.
        let prose = NSPredicate(format: "label MATCHES[c] %@",
            ".*(/upgrade|updat(e|ing)|upgrade|installing|cancelled|will finish|back online|9[.]9[.]9).*")
        for text in app.staticTexts.matching(prose).allElementsBoundByIndex {
            let header = [banner, action].contains {
                $0.exists && $0.frame.intersects(text.frame) && $0.label == text.label
            }
            XCTAssertTrue(header, "Unexpected update text in the chat")
        }
    }

    private func confirm(_ attempt: String) throws {
        wait(banner, offer)
        wait(action, "Update Briglia")
        XCTAssertTrue(app.buttons["chat.update.close"].exists)
        cleanChat()
        tap(action)
        let alert = app.alerts["Update Briglia?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        let detail = managed ? "Updates Briglia and Briglia for Mac on your computer."
                             : "Updates Briglia on your computer."
        XCTAssertTrue(alert.staticTexts[detail].exists)
        XCTAssertTrue(alert.buttons["Not now"].exists)
        try checkpoint("arm-" + attempt)
        tap(alert.buttons["Update"])
        try checkpoint("admit-" + attempt)
        wait(banner, waiting)
        wait(action, "Cancel")
        XCTAssertFalse(app.buttons["chat.update.close"].exists)
        cleanChat()
    }

    func testLiveOfferWaitCancelAndFailure() throws {
        let env = ProcessInfo.processInfo.environment
        guard let mode = env["BRIGLIA_LAB_UPDATES"] else {
            throw XCTSkip("Only run through the updates laboratory")
        }
        continueAfterFailure = false
        XCTAssertTrue(["managed", "cli"].contains(mode))
        managed = mode == "managed"
        steps = URL(fileURLWithPath: try XCTUnwrap(env["BRIGLIA_LAB_STEPS"]))
        let control = try XCTUnwrap(env["BRIGLIA_LAB_LOG_CONTROL"])
        XCTAssertTrue(control.hasPrefix("CANARYCTL"))
        app.launchArguments = ["-link", "live", "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-labLogControl", control]
        LiveLaunch.guarded(app)
        app.launch()
        tap(element("welcome.scan"))
        let code = try computer("pair")
        let field = element("pairing.code")
        tap(field)
        field.typeText(code)
        tap(element("pairing.connect"))
        XCTAssertTrue(element("paired.start").waitForExistence(timeout: 90))
        try checkpoint("schema")
        tap(element("paired.start"))
        tap(element("chat.settings"))
        tap(app.staticTexts["Status"].firstMatch)
        wait(headline, "Update checks are off.")
        XCTAssertTrue(app.staticTexts["Briglia 0.1.0-dev"].exists)
        try checkpoint("caps")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap(app.buttons["Done"].firstMatch)
        send("Lab ordinary turn")
        XCTAssertTrue(app.staticTexts["Ordinary lab reply."].waitForExistence(timeout: 45))
        XCTAssertFalse(banner.exists)
        cleanChat()
        _ = try computer("ordinary", timeout: 100)

        tap(element("chat.settings"))
        tap(app.staticTexts["Status"].firstMatch)
        wait(headline, "Update checks are off.")
        let check = app.buttons["status.update.check"]
        reveal(check)
        wait(check, "Look for an update")
        try checkpoint("arm-check")
        tap(check)
        try checkpoint("checked")
        wait(headline, offer)
        if managed { XCTAssertTrue(app.staticTexts["Briglia for Mac 1"].waitForExistence(timeout: 25)) }
        app.navigationBars.buttons.element(boundBy: 0).tap()
        tap(app.buttons["Done"].firstMatch)
        wait(banner, offer)
        send("Lab held turn")
        try checkpoint("held")
        try confirm("first")

        tap(action)
        let cancel = app.alerts["Cancel the update?"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        XCTAssertTrue(cancel.buttons["Keep"].exists)
        try checkpoint("arm-cancel")
        tap(cancel.buttons["Cancel update"])
        try checkpoint("cancelled")
        wait(banner, offer)
        wait(action, "Update Briglia")
        try confirm("second")
        try checkpoint("release")
        XCTAssertTrue(app.staticTexts["Released lab reply."].waitForExistence(timeout: 40))
        try checkpoint("delivered")
        cleanChat()

        // The real worker requires 120 uninterrupted idle seconds.
        wait(banner, failure, timeout: 210)
        wait(action, "Try again")
        cleanChat()
        try checkpoint("failed")
        tap(banner)
        wait(headline, failure)
        let retry = app.buttons["status.update.action"]
        reveal(retry)
        wait(retry, "Try again")
        XCTAssertTrue(app.staticTexts["The update didn't pass Briglia's checks, so nothing was installed."].exists)
        tap(app.buttons["Done"].firstMatch)
        // Reopen the real link and SQLite. A new process must read the
        // settlement from the computer before it can show this banner.
        app.terminate()
        app.launch()
        wait(banner, failure, timeout: 60)
        wait(action, "Try again")
        XCTAssertTrue(app.staticTexts["Released lab reply."].waitForExistence(timeout: 20))
        cleanChat()
        try checkpoint("refreshed")
    }
}
