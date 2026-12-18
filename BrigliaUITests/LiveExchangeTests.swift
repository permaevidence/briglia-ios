import XCTest

/// The real app in the simulator against the test peer on this Mac's
/// loopback interface (`tools/live-exchange.sh` starts the peer and passes
/// its pairing code in `BRIGLIA_PAIR_CODE`).
///
/// What it does: pairs through the real link layer (the code comes from a
/// debug launch argument; the scanner is not wired yet), types a text and
/// sends it, waits for the peer's answer, then ends the app, starts it
/// again without a code and looks for both messages.
final class LiveExchangeTests: XCTestCase {
    private func launch(_ app: XCUIApplication, pairCode: String?) {
        app.launchArguments = ["-link", "live", "-AppleLanguages", "(en)"]
        LiveLaunch.guarded(app)
        if let pairCode { app.launchArguments += ["-pairCode", pairCode] }
        app.launch()
    }

    /// The composer, whatever kind of text element the system makes of it.
    private func composer(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "composer.text").firstMatch
    }

    func testExchangeAndHistoryAcrossRestart() throws {
        let code = try XCTUnwrap(ProcessInfo.processInfo.environment["BRIGLIA_PAIR_CODE"], "run this through tools/live-exchange.sh")
        let text = ProcessInfo.processInfo.environment["BRIGLIA_TEXT"] ?? "Hello from the app"
        continueAfterFailure = false

        let app = XCUIApplication()
        launch(app, pairCode: code)

        let composer = self.composer(app)
        XCTAssertTrue(composer.waitForExistence(timeout: 60), "the chat did not open: the app did not pair")
        composer.tap()
        composer.typeText(text)
        app.buttons["Send"].tap()

        // The user's own text, and the tick under it: the computer has it.
        XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 30), "the sent text is not in the chat")
        XCTAssertTrue(app.images["Received by your computer"].waitForExistence(timeout: 30), "the text was not acknowledged")
        // The assistant's answer.
        let answer = app.staticTexts["Echo: " + text]
        XCTAssertTrue(answer.waitForExistence(timeout: 30), "the assistant's answer did not arrive")

        // The app ends and starts again, with no pairing code: the pairing
        // and the chat are on the phone.
        app.terminate()
        launch(app, pairCode: nil)
        XCTAssertTrue(self.composer(app).waitForExistence(timeout: 60), "after a restart the app is not paired")
        XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 30), "after a restart the sent text is gone")
        XCTAssertTrue(app.staticTexts["Echo: " + text].waitForExistence(timeout: 30), "after a restart the answer is gone")
        XCTAssertEqual(app.staticTexts.matching(identifier: "Echo: " + text).count, 1, "the answer is in the chat more than once")

        // A second exchange on the restarted app: the session resumes.
        let second = text + " again"
        let field = self.composer(app)
        field.tap()
        field.typeText(second)
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts["Echo: " + second].waitForExistence(timeout: 30), "no answer after the restart")

        // A text is typed and not sent, and the computer is wiped ("delete
        // my data"). The chat on the phone is erased, and so is what was
        // in the composer: the same screen stays up (the pairing stands),
        // with nothing typed in it. The script wipes when this file is
        // there, and checks that the text never reached the peer.
        guard let signal = ProcessInfo.processInfo.environment["BRIGLIA_WIPE_SIGNAL"] else { return }
        let unsent = "Typed and never sent"
        let draft = self.composer(app)
        draft.tap()
        draft.typeText(unsent)
        XCTAssertEqual(draft.value as? String, unsent, "the composer does not hold what was typed")
        XCTAssertTrue(FileManager.default.createFile(atPath: signal, contents: Data("wipe".utf8)), "the script could not be told to wipe")
        let lastAnswer = app.staticTexts["Echo: " + second]
        let erased = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: lastAnswer)
        wait(for: [erased], timeout: 90)
        XCTAssertFalse(app.staticTexts[text].exists, "after a wipe on the computer a text of the chat is still shown")
        let after = self.composer(app)
        XCTAssertTrue(after.waitForExistence(timeout: 15), "after a wipe the chat screen is gone")
        // The composer is empty: an empty field's value is nothing, or the
        // words it shows while it is empty.
        let left = (after.value as? String) ?? ""
        XCTAssertTrue(left.isEmpty || left == (after.placeholderValue ?? ""), "after the wipe the composer is not empty: \(left)")
        XCTAssertFalse(left.contains("never sent"), "a text typed before the wipe is still in the composer after it: \(left)")
    }
}
