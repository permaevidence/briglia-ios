import XCTest

/// QA-fix round (2026-11-28), QF5: every destructive question the sample
/// data can reach has a "Cancel", and Cancel changes nothing. Sample data
/// only (no peer, no relay): run through tools/dialog-scene.sh. The
/// questions only the real link layer asks (restart, remove another phone,
/// a provider change) are covered by tools/dialog-check.py.
final class DialogCancelTests: XCTestCase {
    private var app: XCUIApplication!

    private func launch(_ page: String, language: String = "en") {
        app = XCUIApplication()
        app.launchArguments = ["-link", "demo", "-screen", "settings", "-state", "idle", "-page", page,
                               "-AppleLanguages", "(\(language))", "-AppleLocale", language == "it" ? "it_IT" : "en_US"]
        app.launch()
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func cancel(_ label: String = "Cancel") {
        let cancel = app.buttons[label]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10), "the question has no \(label)")
        cancel.tap()
    }

    func testForgetCanBeCancelled() {
        launch("assistants")
        let forget = element("connection.forget")
        XCTAssertTrue(forget.waitForExistence(timeout: 20), "no Forget on Assistants")
        forget.tap()
        XCTAssertTrue(app.buttons["Forget"].waitForExistence(timeout: 10), "the question did not open")
        cancel()
        XCTAssertFalse(app.buttons["Forget"].waitForExistence(timeout: 2), "the question stayed open")
        XCTAssertTrue(forget.exists, "Cancel forgot the assistant")
        XCTAssertFalse(app.staticTexts["No longer connected"].exists, "Cancel forgot the assistant")
    }

    func testForgetCanBeCancelledInItalian() {
        launch("assistants", language: "it")
        let forget = element("connection.forget")
        XCTAssertTrue(forget.waitForExistence(timeout: 20))
        forget.tap()
        XCTAssertTrue(app.buttons["Dimentica"].waitForExistence(timeout: 10), "the question did not open")
        cancel("Annulla")
        XCTAssertTrue(forget.exists, "Annulla forgot the assistant")
    }

    func testDeletingAKeptChatCanBeCancelled() {
        launch("assistants")
        let forget = element("connection.forget")
        XCTAssertTrue(forget.waitForExistence(timeout: 20))
        forget.tap()
        XCTAssertTrue(app.buttons["Forget"].waitForExistence(timeout: 10))
        app.buttons["Forget"].tap()
        // The sample data keeps the chat, as the real link layer does: Settings
        // shows the kept chat's own page, with "Delete this chat".
        // Forget moves to the next assistant; the forgotten one is still in
        // the list, its chat kept.
        let title = element("chat.title")
        XCTAssertTrue(title.waitForExistence(timeout: 20), "no assistant list after Forget")
        title.tap()
        let bree = app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", "Bree")).firstMatch
        XCTAssertTrue(bree.waitForExistence(timeout: 10), "the forgotten assistant is not in the list: its chat was not kept")
        bree.tap()
        let settings = element("chat.settings")
        XCTAssertTrue(settings.waitForExistence(timeout: 20), "the chat has no Settings after Forget")
        settings.tap()
        let delete = app.buttons["Delete this chat"]
        XCTAssertTrue(delete.waitForExistence(timeout: 20), "no kept chat to delete after Forget")
        delete.tap()
        XCTAssertTrue(app.buttons["Delete"].waitForExistence(timeout: 10), "the question did not open")
        cancel()
        XCTAssertTrue(app.staticTexts["No longer connected"].waitForExistence(timeout: 5), "Cancel deleted the kept chat")
    }

    func testRemovingAProviderCanBeCancelled() {
        launch("providerdetail")
        let remove = app.buttons["Remove this provider"]
        XCTAssertTrue(remove.waitForExistence(timeout: 20), "no Remove this provider")
        remove.tap()
        XCTAssertTrue(app.buttons["Remove"].waitForExistence(timeout: 10), "the question did not open")
        cancel()
        XCTAssertTrue(remove.waitForExistence(timeout: 5), "Cancel removed the provider")
    }
}
