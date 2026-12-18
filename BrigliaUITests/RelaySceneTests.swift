import XCTest

/// (Engine-sync slice, the CLI's S11 at `9ed790d5`) the real app in the
/// simulator against the real Briglia CLI in the private laboratory, the
/// relays scene (`BRIGLIA_LAB_SCENES=relays tools/lab-scenes.sh`): the
/// laboratory runs two relays of its own on the loopback interface, and the
/// computer changes the phone's relay set with its own commands.
///
/// 1. Paired with the laboratory's default set, both relays.
/// 2. A text is taken. The app was started with a made-up push token
///    (`-labPush`): the computer's `phone-push.json` holds it.
/// 3. `relays remove <first>`: the change is announced to the phone on the
///    old set and adopted by it; the computer keeps the old relay until the
///    phone has the change, then drops it.
/// 4. The first relay's process is stopped: a text still reaches the
///    computer (over the second relay alone) and is answered.
final class RelaySceneTests: XCTestCase {
    private var steps: URL!
    private var shots: URL?
    private var step = 0
    private let app = XCUIApplication()
    private static let token = "00ff00ff00ff00ff00ff00ff00ff00ff"

    private func computer(_ word: String, timeout: TimeInterval = 90) throws -> String {
        step += 1
        let request = steps.appendingPathComponent("\(step).request")
        let answer = steps.appendingPathComponent("\(step).answer")
        try Data(word.utf8).write(to: request, options: .atomic)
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

    /// Asks the computer the same thing until its answer holds (or the time is up).
    private func computer(_ word: String, until condition: (String) -> Bool, timeout: TimeInterval = 120) throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        var last = ""
        while Date() < deadline {
            last = try computer(word)
            if condition(last) { return last }
            Thread.sleep(forTimeInterval: 2)
        }
        return last
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func shot(_ name: String) {
        guard let shots else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: shots.appendingPathComponent(name + ".png"))
    }

    private func scene(_ text: String) { print("SCENE \(text)") }

    private func send(_ text: String) {
        let composer = element("composer.text")
        XCTAssertTrue(composer.waitForExistence(timeout: 60), "there is no composer")
        composer.tap()
        composer.typeText(text)
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 30), "the sent text is not in the chat")
    }

    func testRelayChangeMadeOnTheComputer() throws {
        guard let folder = ProcessInfo.processInfo.environment["BRIGLIA_LAB_STEPS"] else {
            throw XCTSkip("the laboratory is not running: run this through BRIGLIA_LAB_SCENES=relays tools/lab-scenes.sh")
        }
        steps = URL(fileURLWithPath: folder)
        shots = ProcessInfo.processInfo.environment["BRIGLIA_LAB_SHOTS"].map { URL(fileURLWithPath: $0) }
        continueAfterFailure = false
        app.launchArguments = ["-link", "live", "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-labPush", Self.token]
        LiveLaunch.guarded(app)
        if let control = ProcessInfo.processInfo.environment["BRIGLIA_LAB_LOG_CONTROL"] {
            app.launchArguments += ["-labLogControl", control]
        }
        app.launch()

        // 1. Paired with the laboratory's default set (both relays). (The
        // computer has no phone key before its first pairing code, and then
        // refuses any relay change: "The relay list cannot be read right
        // now", a wording reported to the CLI.)
        XCTAssertTrue(element("welcome.scan").waitForExistence(timeout: 60), "a phone that was never paired does not show the welcome screen")
        element("welcome.scan").tap()
        let code = try computer("pair")
        XCTAssertTrue(code.hasPrefix("briglia://pair?"), "the computer gave no pairing code: \(code)")
        let field = element("pairing.code")
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        field.tap()
        field.typeText(code)
        element("pairing.connect").tap()
        XCTAssertTrue(element("paired.start").waitForExistence(timeout: 90), "the phone was not paired")
        element("paired.start").tap()
        let before = try computer("relays-list")
        XCTAssertTrue(before.contains("17447") && before.contains("17448"), "the computer's list is not both relays: \(before)")
        scene("R1 paired with the laboratory's two relays: \(before.replacingOccurrences(of: "\n", with: " | "))")

        // 2. A text; the push registration.
        send("Before the relay change")
        XCTAssertTrue(app.images["Received by your computer"].waitForExistence(timeout: 60), "the computer did not take the text")
        // (Codex round 2, note) the first text's answer is in before anything
        // is counted: a late first answer cannot pass for the second one.
        let replies = app.staticTexts.matching(NSPredicate(format: "label == %@", "Lab reply."))
        let first = expectation(for: NSPredicate(format: "count >= 1"), evaluatedWith: replies)
        XCTAssertEqual(XCTWaiter().wait(for: [first], timeout: 90), .completed, "the first text got no answer")
        let registered = try computer("registrations", until: { $0.contains("registrations: 1") })
        XCTAssertTrue(registered.contains("registrations: 1"), "the computer does not have the phone's push registration: \(registered)")
        XCTAssertTrue(registered.contains("environment=sandbox capability=lab-capability token=lab"),
                      "the computer's registration is not the laboratory's made-up one: \(registered)")
        scene("R2 a text taken; the made-up push token registered on the computer (phone-push.json: 1, sandbox, lab capability, the lab token)")
        shot("60-relays-paired")

        // 3. A change made on the computer, adopted by the phone: the first relay goes.
        let removed = try computer("relays-remove-first")
        XCTAssertTrue(removed.contains("17448"), "the first relay was not removed: \(removed)")
        let moved = try computer("relays-list", until: { !$0.contains("are being told the new list") && !$0.contains("kept for phones") })
        XCTAssertFalse(moved.contains("are being told the new list"), "the phone never took the change: \(moved)")
        XCTAssertFalse(moved.contains("kept for phones"), "the computer still keeps the old relay for the phone: \(moved)")
        scene("R3 a relay change made on the computer was taken by the phone: \(moved.replacingOccurrences(of: "\n", with: " | "))")

        // 4. The first relay is gone: the chat goes on over the second.
        _ = try computer("stop-first-relay")
        // (Codex round 1, note) the answer to THIS text: one more "Lab reply." than before it;
        // (round 2, note) before it there is exactly the first text's answer.
        let repliesBefore = replies.count
        XCTAssertEqual(repliesBefore, 1, "before the second text the chat has \(repliesBefore) answers, not the first text's one")
        send("After the relay change")
        let texts = try computer("texts", until: { $0.contains("After the relay change") })
        XCTAssertTrue(texts.contains("After the relay change"), "the text sent after the change did not reach the computer: \(texts)")
        let more = expectation(for: NSPredicate(format: "count > %d", repliesBefore), evaluatedWith: replies)
        XCTAssertEqual(XCTWaiter().wait(for: [more], timeout: 90), .completed, "the text sent after the change got no new answer")
        scene("R4 with the first relay stopped, a text reached the computer over the second relay and a new answer came back")
        shot("61-relays-after-change")
        // Settings, Connection: the relays the phone is on now.
        element("chat.settings").tap()
        // (Settings layout, 2026-11-30) Connection is on Advanced.
        let advanced = app.descendants(matching: .any).matching(identifier: "settings.row.advanced").firstMatch
        XCTAssertTrue(advanced.waitForExistence(timeout: 15), "Settings have no Advanced row")
        advanced.tap()
        let connection = app.descendants(matching: .any).matching(identifier: "settings.row.connection").firstMatch
        for _ in 0..<6 where !(connection.exists && connection.isHittable) { app.swipeUp() }
        XCTAssertTrue(connection.waitForExistence(timeout: 10), "Advanced has no Connection row")
        connection.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '17448'")).firstMatch.waitForExistence(timeout: 20),
                      "Connection does not show the second relay")
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '17447'")).firstMatch.exists,
                       "Connection still shows the first relay")
        shot("62-relays-connection")
        scene("R5 Settings, Connection shows the second relay only")
    }
}
