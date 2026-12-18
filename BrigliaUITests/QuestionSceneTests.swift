import XCTest

/// A question that is open on the screen is about the assistant it was
/// opened for (Codex's R6), as the user sees it: the real app in the
/// simulator against the test peer (`tools/removal-scene.sh`, its second
/// part, on a phone that was never paired).
///
/// The phone keeps the chats of two assistants and is connected to
/// neither. A request to be paired with the second one was left over (the
/// app was ended while it said "connecting…"; the computer took the
/// request). The Settings of the second one's chat are open, with the
/// question "Delete this chat?". Then the computer removes the phone
/// **with erase**: the second assistant's chat is erased and the first
/// one's takes its place on the screen. The question was about the second
/// one. It must be gone, and "Delete" must not delete the first one's chat.
final class QuestionSceneTests: XCTestCase {
    private var steps: URL!
    private var shots: URL?
    private static var step = 100
    private let app = XCUIApplication()

    private func computer(_ word: String, timeout: TimeInterval = 60) throws -> String {
        QuestionSceneTests.step += 1
        let step = QuestionSceneTests.step
        try Data(word.utf8).write(to: steps.appendingPathComponent("\(step).request"), options: .atomic)
        let answer = steps.appendingPathComponent("\(step).answer")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = try? Data(contentsOf: answer), let text = String(data: data, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                XCTAssertFalse(trimmed.hasPrefix("ERROR"), "the computer could not do \"\(word)\": \(trimmed)")
                return trimmed
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        XCTFail("the computer did not answer \"\(word)\"")
        return ""
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func shot(_ name: String) {
        guard let shots else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: shots.appendingPathComponent(name + ".png"))
    }

    private func enterCode(_ code: String) {
        let field = element("pairing.code")
        XCTAssertTrue(field.waitForExistence(timeout: 30), "the pairing screen does not offer the code as text")
        field.tap()
        field.typeText(code)
        element("pairing.connect").tap()
    }

    private func send(_ text: String) {
        let field = element("composer.text")
        XCTAssertTrue(field.waitForExistence(timeout: 30), "there is no composer")
        field.tap()
        field.typeText(text)
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 30), "the text is not in the chat")
    }

    func testQuestionAboutAnAssistantThatIsErasedDoesNotActOnTheNextOne() throws {
        guard let folder = ProcessInfo.processInfo.environment["BRIGLIA_SCENE_STEPS"] else {
            throw XCTSkip("the peer is not running: run this through tools/removal-scene.sh")
        }
        steps = URL(fileURLWithPath: folder)
        shots = ProcessInfo.processInfo.environment["BRIGLIA_SCENE_SHOTS"].map { URL(fileURLWithPath: $0) }
        continueAfterFailure = false
        app.launchArguments = ["-link", "live", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        LiveLaunch.guarded(app)
        app.launch()

        // The first assistant: paired, a text, removed plainly. Its chat stays.
        XCTAssertTrue(element("welcome.scan").waitForExistence(timeout: 60), "a phone that was never paired does not show the welcome screen")
        element("welcome.scan").tap()
        _ = try computer("fresh")
        enterCode(try computer("code"))
        XCTAssertTrue(element("paired.start").waitForExistence(timeout: 90), "the phone was not paired with the first assistant")
        element("paired.start").tap()
        send("Kept of the first assistant")
        _ = try computer("remove")
        XCTAssertTrue(element("chat.scan").waitForExistence(timeout: 90), "the phone did not learn that it was removed")

        // The second assistant (another computer: another identity): the same.
        element("chat.scan").tap()
        _ = try computer("fresh")
        enterCode(try computer("code"))
        XCTAssertTrue(element("paired.start").waitForExistence(timeout: 90), "the phone was not paired with the second assistant")
        element("paired.start").tap()
        XCTAssertFalse(app.staticTexts["Kept of the first assistant"].exists, "the first assistant's chat is shown as the second one's")
        send("Kept of the second assistant")
        _ = try computer("remove")
        XCTAssertTrue(element("chat.scan").waitForExistence(timeout: 90), "the phone did not learn that it was removed")

        // A request to be paired with the second one again, which its
        // computer does not answer; the app is ended while it says
        // "connecting…"; then the computer takes the request.
        let before = Int(try computer("stored")) ?? -1
        let code = try computer("offer")
        element("chat.scan").tap()
        enterCode(code)
        XCTAssertTrue(element("pairing.waiting").waitForExistence(timeout: 30), "the app does not say that it is connecting")
        var stored = before
        for _ in 0..<50 where stored <= before {
            Thread.sleep(forTimeInterval: 0.3)
            stored = Int(try computer("stored")) ?? before
        }
        XCTAssertGreaterThan(stored, before, "the request to be paired did not reach the relay")
        app.terminate()
        _ = try computer("take")

        // The app again: the second assistant's chat, no longer connected.
        app.launch()
        XCTAssertTrue(app.staticTexts["Kept of the second assistant"].waitForExistence(timeout: 60), "the chat the phone keeps of the second assistant is not shown")
        XCTAssertTrue(element("chat.scan").exists)
        // Its Settings, and the question.
        element("chat.settings").tap()
        let delete = element("connection.delete")
        XCTAssertTrue(delete.waitForExistence(timeout: 15), "a kept chat's Settings do not offer to delete it")
        delete.tap()
        let answer = app.buttons["Delete"]
        XCTAssertTrue(answer.waitForExistence(timeout: 15), "the question was not asked")
        shot("59-live-delete-question-second-assistant")

        // The computer removes the phone with erase: the second
        // assistant's chat goes, the first one's is on the screen.
        _ = try computer("remove-erase")
        let second = app.staticTexts["Kept of the second assistant"]
        let erased = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: second)
        XCTAssertEqual(XCTWaiter().wait(for: [erased], timeout: 120), .completed, "\"remove and erase\" did not reach the chat of the second assistant")
        XCTAssertTrue(app.staticTexts["Kept of the first assistant"].waitForExistence(timeout: 30), "the first assistant's chat did not take the second one's place")

        // The question was about the second assistant. If it is still
        // open, it is answered, as a user would who looks back at it.
        Thread.sleep(forTimeInterval: 2)
        let stillOpen = answer.exists && answer.isHittable
        if stillOpen { answer.tap() }
        Thread.sleep(forTimeInterval: 4)
        shot("60-live-question-gone-first-assistant-kept")
        XCTAssertTrue(
            app.staticTexts["Kept of the first assistant"].exists,
            "the answer to a question about one assistant deleted another assistant's chat")
        XCTAssertFalse(element("welcome.scan").exists, "nothing is left on the phone")
        XCTAssertFalse(stillOpen, "a question about an assistant that is gone was still open (and was answered)")
        print("SCENE a question about an assistant that was erased is gone, and the next assistant's chat is untouched")
    }
}
